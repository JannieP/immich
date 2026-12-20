import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/domain/services/background_sync_retry.dart';
import 'package:openapi/api.dart';

void main() {
  group('isTransientSyncError', () {
    test('accepts the statuses a waking server uses to say "not now"', () {
      for (final code in const [429, 502, 503, 504]) {
        expect(isTransientSyncError(ApiException(code, 'later')), isTrue);
      }
    });

    test('accepts a transport failure wrapped as a 400', () {
      final error = ApiException.withInner(
        400,
        'Socket operation failed: GET /server/version',
        const SocketException('Connection refused'),
        StackTrace.empty,
      );

      expect(isTransientSyncError(error), isTrue);
    });

    test('rejects a real 400 response', () {
      expect(isTransientSyncError(ApiException(400, 'Bad request')), isFalse);
    });

    test('rejects authentication and authorisation failures', () {
      expect(isTransientSyncError(ApiException(401, 'Unauthorized')), isFalse);
      expect(isTransientSyncError(ApiException(403, 'Forbidden')), isFalse);
    });
  });

  group('retryRemoteSync', () {
    test('retries an unreachable server and succeeds when it wakes', () async {
      var calls = 0;
      final delays = <Duration>[];

      final result = await retryRemoteSync(
        sync: () async {
          calls++;
          if (calls < 3) {
            throw ApiException.withInner(
              400,
              'Socket operation failed',
              const SocketException('Connection refused'),
              StackTrace.empty,
            );
          }
          return true;
        },
        isCancelled: () => false,
        onRetry: (_) {},
        sleep: (delay) async => delays.add(delay),
      );

      expect(result, isTrue);
      expect(calls, 3);
      expect(delays, [defaultSyncRetryDelay, defaultSyncRetryDelay]);
    });

    test('does not retry a real client error', () async {
      var calls = 0;

      await expectLater(
        retryRemoteSync(
          sync: () async {
            calls++;
            throw ApiException(400, 'Bad request');
          },
          isCancelled: () => false,
        ),
        throwsA(isA<ApiException>()),
      );
      expect(calls, 1);
    });

    test('stops retrying when the run has been cancelled', () async {
      var calls = 0;

      await expectLater(
        retryRemoteSync(
          sync: () async {
            calls++;
            throw ApiException(503, 'later');
          },
          isCancelled: () => calls == 1,
        ),
        throwsA(isA<ApiException>()),
      );
      expect(calls, 1);
    });

    test('waits as long as the server retry hint asks', () async {
      var calls = 0;
      final delays = <Duration>[];

      await expectLater(
        retryRemoteSync(
          sync: () async {
            calls++;
            throw ApiException(503, '{"retry_after_seconds": 42}');
          },
          isCancelled: () => false,
          sleep: (delay) async => delays.add(delay),
          attempts: 2,
        ),
        throwsA(isA<ApiException>()),
      );

      expect(calls, 2);
      expect(delays, [const Duration(seconds: 42)]);
    });

    test('rethrows after the last transient attempt', () async {
      var calls = 0;

      await expectLater(
        retryRemoteSync(
          sync: () async {
            calls++;
            throw ApiException(503, 'later');
          },
          isCancelled: () => false,
          sleep: (_) async {},
          attempts: 3,
        ),
        throwsA(isA<ApiException>()),
      );
      expect(calls, 3);
    });
  });
}
