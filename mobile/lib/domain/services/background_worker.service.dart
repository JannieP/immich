import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/constants/constants.dart';
import 'package:immich_mobile/data/db/logger/database.dart';
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/domain/models/account.model.dart';
import 'package:immich_mobile/domain/services/account.service.dart';
import 'package:immich_mobile/domain/services/background_backup_steps.dart';
import 'package:immich_mobile/domain/services/hash.service.dart';
import 'package:immich_mobile/domain/services/local_sync.service.dart';
import 'package:immich_mobile/domain/services/log.service.dart';
import 'package:immich_mobile/domain/services/sync_stream.service.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/extensions/platform_extensions.dart';
import 'package:immich_mobile/infrastructure/repositories/network.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';
import 'package:immich_mobile/platform/background_worker_api.g.dart';
import 'package:immich_mobile/platform/background_worker_lock_api.g.dart';
import 'package:immich_mobile/providers/api.provider.dart';
import 'package:immich_mobile/providers/backup/backup.provider.dart';
import 'package:immich_mobile/providers/infrastructure/db.provider.dart';
import 'package:immich_mobile/providers/infrastructure/platform.provider.dart';
import 'package:immich_mobile/providers/infrastructure/sync.provider.dart';
import 'package:immich_mobile/providers/user.provider.dart';
import 'package:immich_mobile/repositories/asset_media.repository.dart';
import 'package:immich_mobile/repositories/permission.repository.dart';
import 'package:immich_mobile/services/api.service.dart';
import 'package:immich_mobile/services/auth.service.dart';
import 'package:immich_mobile/services/foreground_upload.service.dart';
import 'package:immich_mobile/services/localization.service.dart';
import 'package:immich_mobile/utils/bootstrap.dart';
import 'package:immich_mobile/utils/debug_print.dart';
import 'package:immich_mobile/wm_executor.dart';
import 'package:logging/logging.dart';
import 'package:openapi/api.dart';

class BackgroundWorkerFgService {
  final BackgroundWorkerFgHostApi _foregroundHostApi;

  const BackgroundWorkerFgService(this._foregroundHostApi);

  // TODO: Move this call to native side once old timeline is removed
  Future<void> enable() => _foregroundHostApi.enable();

  Future<void> saveNotificationMessage(String title, String body) =>
      _foregroundHostApi.saveNotificationMessage(title, body);

  Future<void> configure({int? minimumDelaySeconds, bool? requireCharging}) {
    final backup = SettingsRepository.instance.appConfig.backup;
    return _foregroundHostApi.configure(
      BackgroundWorkerSettings(
        minimumDelaySeconds: minimumDelaySeconds ?? backup.triggerDelay,
        requiresCharging: requireCharging ?? backup.requireCharging,
      ),
    );
  }

  Future<void> disable() => _foregroundHostApi.disable();
}

/// One account's background backup.
///
/// Owns the account's provider container, sync/hash/upload services and its own
/// cancellation token. The account's domain -- database, store, settings and log
/// sink -- must already be open before this is created; [cancel] tears it down,
/// leaving the process-wide singletons ready to be re-bound to the next account.
class AccountBackupRunner {
  ProviderContainer? _ref;
  final Drift _drift;
  final DriftLogger _driftLogger;
  final _cancellationToken = Completer<void>();
  final Logger _logger = Logger('AccountBackupRunner');
  late LocalSyncService _localSyncService;
  late SyncStreamService _remoteSyncService;
  late HashService _hashService;

  bool _isCleanedUp = false;

  AccountBackupRunner({required this._drift, required this._driftLogger}) {
    final ref = ProviderContainer(overrides: [driftProvider.overrideWith(driftOverride(_drift))]);
    _ref = ref;
    final db = ref.read(driftProvider);
    _localSyncService = LocalSyncService(
      localAlbumRepository: db.localAlbumRepository,
      localAssetRepository: db.localAssetRepository,
      nativeSyncApi: ref.read(nativeSyncApiProvider),
      trashedLocalAssetRepository: db.trashedLocalAssetRepository,
      assetMediaRepository: ref.read(assetMediaRepositoryProvider),
      permissionRepository: ref.read(permissionRepositoryProvider),
      cancellation: _cancellationToken,
    );
    _remoteSyncService = SyncStreamService(
      syncApiRepository: ref.read(syncApiRepositoryProvider),
      syncStreamRepository: db.syncStreamRepository,
      localAssetRepository: db.localAssetRepository,
      trashedLocalAssetRepository: db.trashedLocalAssetRepository,
      assetMediaRepository: ref.read(assetMediaRepositoryProvider),
      permissionRepository: ref.read(permissionRepositoryProvider),
      syncMigrationRepository: db.syncMigrationRepository,
      api: ref.read(apiServiceProvider),
      cancellation: _cancellationToken,
    );
    _hashService = HashService(
      localAlbumRepository: db.localAlbumRepository,
      localAssetRepository: db.localAssetRepository,
      nativeSyncApi: ref.read(nativeSyncApiProvider),
      trashedLocalAssetRepository: db.trashedLocalAssetRepository,
      cancellation: _cancellationToken,
    );
  }

  bool get _isBackupEnabled => SettingsRepository.instance.appConfig.backup.enabled;

  /// Resolves the account's local or remote endpoint before any request is
  /// made, exactly as the foreground app does on startup.
  Future<void> prepare() async {
    await _ref?.read(authServiceProvider).setOpenApiServiceEndpoint();
  }

  Future<void> runAndroid(int? maxMinutes) async {
    final hashTimeout = Duration(minutes: _isBackupEnabled ? 3 : 6);
    final backupTimeout = maxMinutes != null ? Duration(minutes: maxMinutes - 1) : null;
    await _optimizeDB();
    return _backgroundLoop(
      hashTimeout: hashTimeout,
      backupTimeout: backupTimeout,
      debugLabel: 'Android background upload',
    );
  }

  Future<void> runIos(bool isRefresh, int? maxSeconds) async {
    _logger.info('iOS background upload started with maxSeconds: ${maxSeconds}s');
    final sw = Stopwatch()..start();
    try {
      final budget = maxSeconds != null ? Duration(seconds: maxSeconds - 1) : null;

      // Only for Background Processing tasks
      if (maxSeconds == null) {
        await _optimizeDB();
      }

      // Run sync local, sync remote, hash and backup concurrently so the bg
      // refresh task (20s budget) can make progress on all four instead of
      // racing them sequentially. Phases are independent at the data layer:
      // hash and handle_backup read drift state and tolerate stale reads
      // (server-side dedup catches the rare race). The single budget caps the
      // whole batch; no phase needs its own timeout.
      final all = Future.wait<dynamic>([
        _localSyncService.sync(),
        _remoteSyncService.sync(),
        _hashService.hashAssets(),
        _handleBackup(),
      ]);
      if (budget != null) {
        await all.timeout(
          budget,
          onTimeout: () {
            if (!_cancellationToken.isCompleted) {
              _logger.warning("iOS background upload timed out after ${budget.inSeconds}s, cancelling tasks");
              _cancellationToken.complete();
            }
            return <dynamic>[];
          },
        );
      } else {
        await all;
      }
    } catch (error, stack) {
      _logger.severe("Failed to complete iOS background upload", error, stack);
    } finally {
      sw.stop();
      _logger.info("iOS background upload completed in ${sw.elapsed.inSeconds}s");
      await _cleanup();
    }
  }

  Future<void> _backgroundLoop({
    required Duration hashTimeout,
    required Duration? backupTimeout,
    required String debugLabel,
  }) async {
    _logger.info(
      '$debugLabel started hashTimeout: ${hashTimeout.inSeconds}s, backupTimeout: ${backupTimeout?.inMinutes ?? '~'}m',
    );
    final sw = Stopwatch()..start();
    try {
      final outcome = await runBackgroundBackup(
        syncLocal: () => _localSyncService.sync(),
        hash: () => _hashAssets(timeout: hashTimeout),
        hasSomethingToUpload: _hasSomethingToUpload,
        syncRemote: _remoteSyncWithRetry,
        // The token as well as the flag: a backup that ran out of time has
        // completed the token, and there is nothing left to do after it.
        isCancelled: () => _isCleanedUp || _cancellationToken.isCompleted,
        onFollowUpSyncFailed: (error, stack) {
          _logger.warning("Could not sync after the backup, the next run will", error, stack);
        },
        backup: () async {
          final backupFuture = _handleBackup();
          Timer? cancelTimer;
          if (backupTimeout != null) {
            cancelTimer = Timer(backupTimeout, () {
              if (!_cancellationToken.isCompleted) {
                _logger.warning("$debugLabel timed out after ${backupTimeout.inMinutes}m, cancelling backup");
                _cancellationToken.complete();
              }
            });
          }
          try {
            await backupFuture;
          } finally {
            cancelTimer?.cancel();
          }
        },
      );

      if (outcome == BackgroundBackupOutcome.nothingToUpload) {
        _logger.info("Nothing to upload, so the server was not contacted");
      } else if (outcome == BackgroundBackupOutcome.remoteSyncFailed) {
        _logger.warning("Remote sync did not complete successfully, skipping backup");
      }
    } catch (error, stack) {
      _logger.severe("Failed to complete $debugLabel", error, stack);
    } finally {
      sw.stop();
      _logger.info("$debugLabel completed in ${sw.elapsed.inSeconds}s");
      await _cleanup();
    }
  }

  Future<void> cancel() async {
    _logger.warning("Background worker cancelled");
    try {
      await _cleanup();
    } catch (error, stack) {
      dPrint(() => 'Failed to cleanup background worker: $error with stack: $stack');
    }
  }

  Future<void> _optimizeDB() async {
    try {
      await (_drift.optimize(allTables: true), _driftLogger.optimize()).wait;
    } catch (error, stack) {
      dPrint(() => "Error during background worker optimize: $error, $stack");
    }
  }

  Future<void> _cleanup() async {
    await runZonedGuarded(_handleCleanup, (error, stack) {
      dPrint(() => "Error during background worker cleanup: $error, $stack");
    });
  }

  Future<void> _handleCleanup() async {
    // If ref is null, it means the service was never initialized properly
    if (_isCleanedUp || _ref == null) {
      return;
    }

    try {
      _isCleanedUp = true;
      final nativeSyncApi = _ref?.read(nativeSyncApiProvider);

      _logger.info("Cleaning up background worker");
      if (!_cancellationToken.isCompleted) {
        _cancellationToken.complete();
      }

      // Workers share one sqlite connection, so DB teardown must wait until every worker has stopped using it.
      await Future.wait([if (nativeSyncApi != null) nativeSyncApi.cancelHashing()]);
      await Future.wait([LogService.I.dispose(), Store.dispose()]);
      await _drift.close();
      await _driftLogger.close();

      _ref?.dispose();
      _ref = null;
    } catch (error, stack) {
      dPrint(() => 'Failed to cleanup background worker: $error with stack: $stack');
    }
  }

  Future<void> _handleBackup() async {
    await runZonedGuarded(
      () async {
        if (_isCleanedUp) {
          return;
        }

        if (!_isBackupEnabled) {
          _logger.info("Backup is disabled. Skipping backup routine");
          return;
        }

        final currentUser = _ref?.read(currentUserProvider);
        if (currentUser == null) {
          _logger.warning("No current user found. Skipping backup from background");
          return;
        }

        if (Platform.isIOS) {
          return _ref?.read(backupProvider.notifier).startBackupWithURLSession(currentUser.id);
        }

        return _ref
            ?.read(foregroundUploadServiceProvider)
            .uploadCandidates(currentUser.id, _cancellationToken, useSequentialUpload: true);
      },
      (error, stack) {
        dPrint(() => "Error in backup zone $error, $stack");
      },
    );
  }

  /// Status codes that mean "not now" rather than "no".
  static const _transientSyncStatus = {429, 502, 503, 504};

  /// How long to wait when the server does not say.
  static const _defaultSyncRetryDelay = Duration(seconds: 15);

  /// How many times to ask before giving up on this run.
  static const _remoteSyncAttempts = 4;

  /// The server's own answer to "when should I come back", if it gave one.
  Duration? _retryHint(ApiException error) {
    final body = error.message;
    if (body == null) {
      return null;
    }
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        final seconds = decoded['retry_after_seconds'];
        if (seconds is num && seconds > 0) {
          return Duration(seconds: seconds.round());
        }
      }
    } catch (_) {
      // Not JSON, or not a shape we know about. The default applies.
    }
    return null;
  }

  /// Remote sync, retried while the server is merely unavailable.
  ///
  /// A server that is restarting, or being woken on demand behind a proxy,
  /// answers 503 for the first half minute and often says when it expects to be
  /// ready. Treating that as permanent costs an entire backup cycle, because
  /// the periodic worker only runs once an hour -- and by the time it runs
  /// again the server has usually gone back to sleep, so the backup never
  /// happens at all rather than merely happening late.
  Future<bool> _remoteSyncWithRetry() async {
    for (var attempt = 1; attempt <= _remoteSyncAttempts; attempt++) {
      try {
        return await _remoteSyncService.sync();
      } on ApiException catch (error) {
        final isLastAttempt = attempt == _remoteSyncAttempts;
        if (isLastAttempt || _isCleanedUp || !_transientSyncStatus.contains(error.code)) {
          rethrow;
        }
        final delay = _retryHint(error) ?? _defaultSyncRetryDelay;
        _logger.info(
          "Remote sync got ${error.code} on attempt $attempt of $_remoteSyncAttempts, "
          "retrying in ${delay.inSeconds}s",
        );
        await Future.delayed(delay);
      }
    }
    return false;
  }

  Future<void> _hashAssets({Duration? timeout}) async {
    var hashFuture = _hashService.hashAssets();
    if (timeout != null) {
      hashFuture = hashFuture.timeout(
        timeout,
        onTimeout: () {
          // Consume cancellation errors as we want to continue processing
        },
      );
    }

    await hashFuture;
  }

  /// Whether this run has anything to send, answered without the network.
  ///
  /// See [runBackgroundBackup] for why this is asked before the server is.
  Future<bool> _hasSomethingToUpload() {
    final uploadService = _ref?.read(foregroundUploadServiceProvider);
    return somethingToUpload(
      backupEnabled: _isBackupEnabled,
      userId: uploadService == null ? null : _ref?.read(currentUserProvider)?.id,
      countUploadable: (userId) async {
        final count = await uploadService!.countUploadableCandidates(userId);
        if (count > 0) {
          _logger.info("$count asset(s) waiting to be uploaded");
        }
        return count;
      },
      onCountFailed: (error, stack) {
        _logger.warning("Could not tell whether anything needs uploading, syncing anyway", error, stack);
      },
    );
  }
}

/// Drives one background backup run across every signed-in account.
///
/// The native worker starts a single Flutter engine and calls
/// [onAndroidUpload] / [onIosUpload] exactly once. This class answers that one
/// call by running each account in turn and only then completes, so a single
/// scheduled run backs up every account rather than just the active one.
///
/// Accounts run one at a time because the store, settings, log sink and the
/// native HTTP cookie jar are process-wide singletons that belong to a single
/// account. The active account runs last so that, when the run ends, the cookie
/// jar is left holding the token the foreground app expects to find there.
class BackgroundWorkerBgService extends BackgroundWorkerFlutterApi {
  final BackgroundWorkerBgHostApi _backgroundHostApi;
  final Logger _logger = Logger('BackgroundWorkerBgService');
  final _cancelled = Completer<void>();
  AccountBackupRunner? _activeRunner;

  BackgroundWorkerBgService() : _backgroundHostApi = BackgroundWorkerBgHostApi() {
    BackgroundWorkerFlutterApi.setUp(this);
  }

  Future<void> init() async {
    try {
      await Future.wait(
        [
          loadTranslations(),
          workerManagerPatch.init(dynamicSpawning: true),
          // Initialize the file downloader
          FileDownloader().configure(
            globalConfig: [
              // maxConcurrent: 6, maxConcurrentByHost(server):6, maxConcurrentByGroup: 3
              (Config.holdingQueue, (6, 6, 3)),
              // On Android, if files are larger than 256MB, run in foreground service
              (Config.runInForegroundIfFileLargerThan, 256),
            ],
          ),
          FileDownloader().trackTasksInGroup(kDownloadGroupLivePhoto, markDownloadedComplete: false),
          FileDownloader().trackTasks(),
        ].nonNulls,
      );

      configureFileDownloaderNotifications();

      // Notify the host that the background worker service has been initialized and is ready to use
      unawaited(_backgroundHostApi.onInitialized());
    } catch (error, stack) {
      _logger.severe("Failed to initialize background worker", error, stack);
      unawaited(_backgroundHostApi.close());
    }
  }

  @override
  Future<void> onAndroidUpload(int? maxMinutes) async {
    final deadline = maxMinutes == null ? null : DateTime.now().add(Duration(minutes: maxMinutes));
    await _runAll(
      debugLabel: 'Android background upload',
      run: (runner) => runner.runAndroid(_minutesUntil(deadline)),
    );
  }

  @override
  Future<void> onIosUpload(bool isRefresh, int? maxSeconds) async {
    final deadline = maxSeconds == null ? null : DateTime.now().add(Duration(seconds: maxSeconds));
    await _runAll(
      debugLabel: 'iOS background upload',
      run: (runner) => runner.runIos(isRefresh, _secondsUntil(deadline)),
    );
  }

  @override
  Future<void> cancel() async {
    _logger.warning("Background worker cancelled");
    if (!_cancelled.isCompleted) {
      _cancelled.complete();
    }
    await _activeRunner?.cancel();
  }

  /// Whole minutes left before [deadline], or null when there is no deadline.
  /// Accounts share one budget, so a slow account cannot push the run past what
  /// the native worker allows.
  int? _minutesUntil(DateTime? deadline) {
    if (deadline == null) {
      return null;
    }
    final remaining = deadline.difference(DateTime.now()).inMinutes;
    return remaining < 0 ? 0 : remaining;
  }

  /// Whole seconds left before [deadline], or null when there is no deadline.
  int? _secondsUntil(DateTime? deadline) {
    if (deadline == null) {
      return null;
    }
    final remaining = deadline.difference(DateTime.now()).inSeconds;
    return remaining < 0 ? 0 : remaining;
  }

  Future<void> _runAll({
    required String debugLabel,
    required Future<void> Function(AccountBackupRunner runner) run,
  }) async {
    final sw = Stopwatch()..start();
    try {
      final accounts = await backgroundAccountsInRunOrder();
      if (accounts.isEmpty) {
        _logger.info('$debugLabel: no signed-in accounts, nothing to back up');
        return;
      }

      _logger.info('$debugLabel: backing up ${accounts.length} account(s)');
      for (final account in accounts) {
        if (_cancelled.isCompleted) {
          _logger.info('$debugLabel: cancelled before ${account.email}');
          break;
        }
        await _runOne(account, run);
      }
    } finally {
      sw.stop();
      _logger.info('$debugLabel completed in ${sw.elapsed.inSeconds}s');
      await workerManagerPatch.dispose().catchError((_) async {});
    }
  }

  Future<void> _runOne(Account account, Future<void> Function(AccountBackupRunner runner) run) async {
    _logger.info('Preparing background backup for ${account.email}');
    // Bind the process-wide singletons to this account. The previous account's
    // runner has already disposed the store and log sink and closed its
    // database; the settings repository is not part of that teardown, so it is
    // dropped here to force a fresh binding to this account's database.
    SettingsRepository.resetInstance();

    AccountBackupRunner? runner;
    try {
      final (drift, logDb) = await Bootstrap.initDomain(
        shouldBufferLogs: false,
        listenStoreUpdates: false,
        databaseName: account.databaseName,
      );
      runner = AccountBackupRunner(drift: drift, driftLogger: logDb);
      _activeRunner = runner;

      await runner.prepare();
      // The native HTTP client keeps one cookie jar for the whole process, so
      // this account's token has to be written before its requests go out.
      await NetworkRepository.setHeaders(
        ApiService.getRequestHeaders(),
        ApiService.getServerUrls(),
        token: account.accessToken,
      );
      await run(runner);
    } catch (error, stack) {
      _logger.severe('Failed to back up ${account.email}', error, stack);
    } finally {
      _activeRunner = null;
      await runner?.cancel();
    }
  }
}

class BackgroundWorkerLockService {
  final BackgroundWorkerLockApi _hostApi;
  const BackgroundWorkerLockService(this._hostApi);

  Future<void> lock() async {
    if (CurrentPlatform.isAndroid) {
      return _hostApi.lock();
    }
  }

  Future<void> unlock() async {
    if (CurrentPlatform.isAndroid) {
      return _hostApi.unlock();
    }
  }
}

/// Native entry invoked from the background worker. If renaming or moving this to a different
/// library, make sure to update the entry points and URI in native workers as well
@pragma('vm:entry-point')
Future<void> backgroundSyncNativeEntrypoint() async {
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();

  // The service opens each account's domain itself, one at a time, because the
  // store, settings and log sink are process-wide singletons that can only
  // belong to one account at a time.
  await BackgroundWorkerBgService().init();
}
