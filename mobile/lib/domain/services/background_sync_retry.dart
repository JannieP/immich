import 'dart:convert';
import 'dart:io';

import 'package:openapi/api.dart';

/// Status codes that mean "not now" rather than "no".
const transientSyncStatus = {429, 502, 503, 504};

/// How many times one background run asks before giving up.
const remoteSyncAttempts = 4;

/// How long to wait when the server does not say.
const defaultSyncRetryDelay = Duration(seconds: 15);

/// Whether [error] means the server was not reachable, rather than "no".
///
/// The generated API client wraps socket, TLS, I/O and HTTP-client failures as
/// a 400 with the original exception attached. A real HTTP 400 from Immich has
/// no inner exception, so this separates "the server is off" from "the request
/// was bad" without retrying genuine client errors.
bool isTransientSyncError(ApiException error) {
  return transientSyncStatus.contains(error.code) ||
      (error.code == HttpStatus.badRequest && error.innerException != null);
}

/// The server's own answer to "when should I come back", if it gave one.
Duration? syncRetryHint(ApiException error) {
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

typedef SyncRetrySleep = Future<void> Function(Duration duration);

Future<void> _defaultSleep(Duration duration) => Future<void>.delayed(duration);

/// Remote sync, retried while the server is merely unavailable.
///
/// A server that is restarting, being woken on demand, or briefly overloaded
/// answers "not now" for a while, and treating that as permanent costs an
/// entire backup cycle because the periodic worker only runs once an hour.
/// Attempts are bounded so a genuinely broken server still fails as before.
///
/// Returns the final answer from [sync], or rethrows the last error when every
/// attempt was transient. A non-transient error is rethrown immediately.
Future<bool> retryRemoteSync({
  required Future<bool> Function() sync,
  required bool Function() isCancelled,
  void Function(String message)? onRetry,
  SyncRetrySleep sleep = _defaultSleep,
  int attempts = remoteSyncAttempts,
}) async {
  for (var attempt = 1; attempt <= attempts; attempt++) {
    try {
      return await sync();
    } on ApiException catch (error) {
      final isLastAttempt = attempt == attempts;
      if (isLastAttempt || isCancelled() || !isTransientSyncError(error)) {
        rethrow;
      }

      final delay = syncRetryHint(error) ?? defaultSyncRetryDelay;
      onRetry?.call("Remote sync got ${error.code} on attempt $attempt of $attempts, retrying in ${delay.inSeconds}s");
      await sleep(delay);
    }
  }

  return false;
}
