import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/data/db/logger/database.dart';
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/domain/models/account.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/services/account.service.dart';
import 'package:immich_mobile/domain/services/log.service.dart';
import 'package:immich_mobile/domain/services/store.service.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/network.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';
import 'package:immich_mobile/providers/account.provider.dart';
import 'package:immich_mobile/providers/infrastructure/db.provider.dart';
import 'package:immich_mobile/services/api.service.dart';
import 'package:immich_mobile/utils/bootstrap.dart';

/// Owns the active account's database and rebuilds the provider scope when the
/// account changes, so every provider is recreated against the new database.
///
/// Switching accounts is a whole-app context change: the database, the store,
/// the settings and the log sink all belong to one account. Rather than mutate
/// those singletons in place, the scope is keyed by the active account's
/// database name, so changing it disposes the old providers (and closes the old
/// database) and builds a fresh tree against the new one.
class AccountScope extends StatefulWidget {
  const AccountScope({
    super.key,
    required this.accountService,
    required this.initialDatabaseName,
    required this.initialDrift,
    required this.initialLogDb,
    required this.child,
  });

  final AccountService accountService;
  final String? initialDatabaseName;
  final Drift initialDrift;
  final DriftLogger initialLogDb;
  final Widget child;

  @override
  State<AccountScope> createState() => _AccountScopeState();
}

class _AccountScopeState extends State<AccountScope> {
  late Drift _drift;
  late DriftLogger _logDb;
  String? _databaseName;

  @override
  void initState() {
    super.initState();
    _drift = widget.initialDrift;
    _logDb = widget.initialLogDb;
    _databaseName = widget.initialDatabaseName;
  }

  /// Rebuilds the app against the database named [databaseName]. The key change
  /// disposes the old scope, which closes the old database.
  Future<void> switchAccount(String? databaseName) async {
    if (databaseName == _databaseName) {
      return;
    }

    await StoreService.I.dispose();
    await LogService.I.dispose();
    await _logDb.close();
    SettingsRepository.resetInstance();

    final (drift, logDb) = await Bootstrap.initDomain(databaseName: databaseName);
    if (!mounted) {
      await drift.close();
      await logDb.close();
      return;
    }

    await _restoreSession(databaseName);

    setState(() {
      _drift = drift;
      _logDb = logDb;
      _databaseName = databaseName;
    });
  }

  /// Points the store and the native HTTP client at the account that owns
  /// [databaseName], using the registry as the source of truth.
  ///
  /// A freshly added account has an empty database, so its session (server,
  /// token) has to be written here; an account that was switched away from
  /// already holds it, and the writes are no-ops. The user profile is left to
  /// the splash screen, which resumes the session right after the rebuild.
  Future<void> _restoreSession(String? databaseName) async {
    if (databaseName == null) {
      return;
    }

    final registry = await widget.accountService.load();
    Account? account;
    for (final candidate in registry.accounts) {
      if (candidate.databaseName == databaseName) {
        account = candidate;
        break;
      }
    }
    if (account == null) {
      return;
    }

    await Store.put(StoreKey.serverUrl, account.serverUrl);
    await Store.put(StoreKey.serverEndpoint, account.serverEndpoint);
    await Store.put(StoreKey.accessToken, account.accessToken);
    await NetworkRepository.setHeaders(
      ApiService.getRequestHeaders(),
      ApiService.getServerUrls(),
      token: account.accessToken,
    );
  }

  @override
  Widget build(BuildContext context) {
    return ProviderScope(
      key: ValueKey(_databaseName),
      overrides: [
        driftProvider.overrideWith(driftOverride(_drift)),
        accountServiceProvider.overrideWithValue(widget.accountService),
        accountSwitchProvider.overrideWithValue(switchAccount),
      ],
      child: widget.child,
    );
  }
}
