import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/domain/models/account.model.dart';
import 'package:immich_mobile/domain/services/account.service.dart';
import 'package:immich_mobile/repositories/secure_storage.repository.dart';
import 'package:mocktail/mocktail.dart';

class _MockSecureStorage extends Mock implements SecureStorageRepository {}

Account _account({
  String userId = 'user-1',
  String endpoint = 'https://photos.example.com/api',
  String token = 'token-1',
  String databaseName = Account.legacyDatabaseName,
}) {
  return Account(
    id: Account.idFor(serverEndpoint: endpoint, userId: userId),
    serverUrl: 'https://photos.example.com',
    serverEndpoint: endpoint,
    userId: userId,
    email: '$userId@example.com',
    name: userId,
    accessToken: token,
    databaseName: databaseName,
  );
}

void main() {
  late Map<String, String> values;
  late AccountService sut;

  setUp(() {
    values = {};
    final storage = _MockSecureStorage();
    when(() => storage.read(any())).thenAnswer((invocation) async {
      return values[invocation.positionalArguments[0] as String];
    });
    when(() => storage.write(any(), any())).thenAnswer((invocation) async {
      values[invocation.positionalArguments[0] as String] = invocation.positionalArguments[1] as String;
    });
    when(() => storage.delete(any())).thenAnswer((invocation) async {
      values.remove(invocation.positionalArguments[0] as String);
    });
    sut = AccountService(storage);
  });

  group('load', () {
    test('returns an empty registry when nothing is stored', () async {
      final registry = await sut.load();

      expect(registry.accounts, isEmpty);
      expect(registry.activeAccountId, isNull);
      expect(registry.active, isNull);
    });

    test('returns an empty registry when the stored value is corrupt', () async {
      values[AccountService.registryKey] = 'not json';

      final registry = await sut.load();

      expect(registry.accounts, isEmpty);
    });
  });

  group('addAccount', () {
    test('adds the account and makes it active', () async {
      final account = _account();

      final registry = await sut.addAccount(account);

      expect(registry.accounts, [account]);
      expect(registry.activeAccountId, account.id);
      expect(registry.active, account);
    });

    test('persists across a reload', () async {
      final account = _account();
      await sut.addAccount(account);

      final reloaded = await sut.load();

      expect(reloaded.accounts, [account]);
      expect(reloaded.activeAccountId, account.id);
    });

    test('replaces an existing account with the same id instead of duplicating', () async {
      await sut.addAccount(_account(token: 'old'));

      final registry = await sut.addAccount(_account(token: 'new'));

      expect(registry.accounts.length, 1);
      expect(registry.accounts.single.accessToken, 'new');
    });

    test('gives the first account the legacy database and later accounts their own', () async {
      final first = _account(userId: 'a');
      final second = _account(userId: 'b');

      await sut.addAccount(first);
      final registry = await sut.addAccount(second);

      expect(registry.accounts.firstWhere((account) => account.id == first.id).databaseName, Account.legacyDatabaseName);
      expect(
        registry.accounts.firstWhere((account) => account.id == second.id).databaseName,
        Account.databaseNameFor(second.id),
      );
    });

    test('keeps the database an existing account was first given', () async {
      final account = _account(userId: 'a');
      await sut.addAccount(account);

      final registry = await sut.addAccount(account.copyWith(databaseName: 'something-else'));

      expect(registry.accounts.single.databaseName, Account.legacyDatabaseName);
    });

    test('throws when the cap is reached', () async {
      for (var i = 0; i < AccountService.maxAccounts; i++) {
        await sut.addAccount(_account(userId: 'user-$i'));
      }

      await expectLater(
        sut.addAccount(_account(userId: 'one-too-many')),
        throwsA(isA<TooManyAccountsException>()),
      );
    });
  });

  group('switchTo', () {
    test('changes the active account', () async {
      final first = _account(userId: 'a');
      final second = _account(userId: 'b');
      await sut.addAccount(first);
      await sut.addAccount(second);

      final registry = await sut.switchTo(first.id);

      expect(registry.activeAccountId, first.id);
      expect(registry.active, first);
    });

    test('throws for an unknown account', () async {
      await expectLater(sut.switchTo('missing'), throwsA(isA<AccountNotFoundException>()));
    });
  });

  group('removeAccount', () {
    test('removes the account and activates the first remaining', () async {
      final first = _account(userId: 'a');
      final second = _account(userId: 'b');
      await sut.addAccount(first);
      await sut.addAccount(second);

      final registry = await sut.removeAccount(second.id);

      expect(registry.accounts, [first]);
      expect(registry.activeAccountId, first.id);
    });

    test('clears the active account when the last one is removed', () async {
      final account = _account();
      await sut.addAccount(account);

      final registry = await sut.removeAccount(account.id);

      expect(registry.accounts, isEmpty);
      expect(registry.activeAccountId, isNull);
    });
  });

  group('updateToken', () {
    test('replaces the token for the matching account only', () async {
      final first = _account(userId: 'a', token: 'a-old');
      final second = _account(userId: 'b', token: 'b-old');
      await sut.addAccount(first);
      await sut.addAccount(second);

      final registry = await sut.updateToken(first.id, 'a-new');

      expect(registry.accounts.firstWhere((account) => account.id == first.id).accessToken, 'a-new');
      expect(registry.accounts.firstWhere((account) => account.id == second.id).accessToken, 'b-old');
    });
  });

  group('idFor', () {
    test('is stable for the same endpoint and user', () {
      expect(
        Account.idFor(serverEndpoint: 'https://x/api', userId: 'u'),
        Account.idFor(serverEndpoint: 'https://x/api', userId: 'u'),
      );
    });

    test('differs across users and endpoints', () {
      expect(
        Account.idFor(serverEndpoint: 'https://x/api', userId: 'u1'),
        isNot(Account.idFor(serverEndpoint: 'https://x/api', userId: 'u2')),
      );
      expect(
        Account.idFor(serverEndpoint: 'https://x/api', userId: 'u'),
        isNot(Account.idFor(serverEndpoint: 'https://y/api', userId: 'u')),
      );
    });
  });

  group('fromLegacy', () {
    test('derives the same id as idFor and keeps the given values', () {
      final account = Account.fromLegacy(
        serverUrl: 'https://photos.example.com',
        serverEndpoint: 'https://photos.example.com/api',
        accessToken: 'token',
        userId: 'user-1',
        email: 'user-1@example.com',
        name: 'User One',
      );

      expect(account.id, Account.idFor(serverEndpoint: 'https://photos.example.com/api', userId: 'user-1'));
      expect(account.accessToken, 'token');
      expect(account.email, 'user-1@example.com');
      expect(account.databaseName, Account.legacyDatabaseName);
    });
  });

  group('databaseName', () {
    test('the legacy database name is immich', () {
      expect(Account.legacyDatabaseName, 'immich');
    });

    test('namespaces a later account by its id', () {
      expect(Account.databaseNameFor('abc123'), 'immich_abc123');
    });
  });

  group('AccountRegistry.inBackgroundRunOrder', () {
    test('puts the active account last and keeps the rest in order', () {
      final first = _account(userId: 'user-1');
      final second = _account(userId: 'user-2');
      final third = _account(userId: 'user-3');
      final registry = AccountRegistry(accounts: [first, second, third], activeAccountId: second.id);

      expect(registry.inBackgroundRunOrder().map((account) => account.id), [first.id, third.id, second.id]);
    });

    test('keeps every account when none is active', () {
      final first = _account(userId: 'user-1');
      final second = _account(userId: 'user-2');
      final registry = AccountRegistry(accounts: [first, second]);

      expect(registry.inBackgroundRunOrder().map((account) => account.id), [first.id, second.id]);
    });

    test('is empty for an empty registry', () {
      expect(const AccountRegistry().inBackgroundRunOrder(), isEmpty);
    });
  });
}
