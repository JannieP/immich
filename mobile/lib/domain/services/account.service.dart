import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:immich_mobile/domain/models/account.model.dart';
import 'package:immich_mobile/repositories/secure_storage.repository.dart';

/// Thrown when adding an account would exceed [AccountService.maxAccounts].
class TooManyAccountsException implements Exception {
  const TooManyAccountsException(this.max);

  final int max;

  @override
  String toString() => 'TooManyAccountsException: at most $max accounts are supported';
}

/// Thrown when switching to or removing an account that is not registered.
class AccountNotFoundException implements Exception {
  const AccountNotFoundException(this.id);

  final String id;

  @override
  String toString() => 'AccountNotFoundException: no account with id $id';
}

/// Persists the set of signed-in accounts and which one is active.
///
/// The registry is a single JSON document in secure storage, so it is available
/// before any account's database is opened and does not itself belong to an
/// account. Access tokens live here, one per account.
class AccountService {
  AccountService(this._storage);

  final SecureStorageRepository _storage;

  /// The most accounts a single device may hold at once.
  static const int maxAccounts = 5;

  /// Secure-storage key for the whole registry document.
  static const String registryKey = 'accounts_registry';

  /// Reads the registry. A missing or unreadable document is treated as an
  /// empty registry rather than an error, so a corrupt blob never bricks login.
  Future<AccountRegistry> load() async {
    final raw = await _storage.read(registryKey);
    if (raw == null || raw.isEmpty) {
      return const AccountRegistry();
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        return const AccountRegistry();
      }
      return AccountRegistry.fromJson(Map<String, dynamic>.from(decoded));
    } catch (_) {
      return const AccountRegistry();
    }
  }

  Future<void> _save(AccountRegistry registry) {
    return _storage.write(registryKey, jsonEncode(registry.toJson()));
  }

  /// Adds [account] (or replaces an existing one with the same id) and makes it
  /// active. Throws [TooManyAccountsException] when the cap is reached.
  Future<AccountRegistry> addAccount(Account account) async {
    final current = await load();
    final accounts = [...current.accounts];
    final index = accounts.indexWhere((existing) => existing.id == account.id);
    if (index >= 0) {
      // Keep the database the account was first given.
      accounts[index] = account.copyWith(databaseName: accounts[index].databaseName);
    } else {
      if (accounts.length >= maxAccounts) {
        throw const TooManyAccountsException(maxAccounts);
      }
      // The first account adopts the legacy single-account database; every
      // later account gets its own.
      final databaseName = accounts.isEmpty ? Account.legacyDatabaseName : Account.databaseNameFor(account.id);
      accounts.add(account.copyWith(databaseName: databaseName));
    }
    final next = AccountRegistry(accounts: accounts, activeAccountId: account.id);
    await _save(next);
    return next;
  }

  /// Makes [accountId] active. Throws [AccountNotFoundException] if unknown.
  Future<AccountRegistry> switchTo(String accountId) async {
    final current = await load();
    if (!current.accounts.any((account) => account.id == accountId)) {
      throw AccountNotFoundException(accountId);
    }
    final next = current.copyWith(activeAccountId: accountId);
    await _save(next);
    return next;
  }

  /// Removes [accountId]. If it was active, the first remaining account becomes
  /// active, or none if the list is now empty.
  Future<AccountRegistry> removeAccount(String accountId) async {
    final current = await load();
    final accounts = current.accounts.where((account) => account.id != accountId).toList();
    String? active = current.activeAccountId;
    if (active == accountId) {
      active = accounts.isEmpty ? null : accounts.first.id;
    }
    final next = AccountRegistry(accounts: accounts, activeAccountId: active);
    await _save(next);
    return next;
  }

  /// Replaces the stored token for an account, e.g. after a refresh.
  Future<AccountRegistry> updateToken(String accountId, String accessToken) async {
    final current = await load();
    final accounts = [
      for (final account in current.accounts)
        if (account.id == accountId) account.copyWith(accessToken: accessToken) else account,
    ];
    final next = current.copyWith(accounts: accounts);
    await _save(next);
    return next;
  }

  /// Forgets every account. Used by tests and by a full sign-out.
  Future<void> clear() => _storage.delete(registryKey);
}

/// Reads the active account's database name straight from secure storage.
///
/// Background isolates run before any provider scope exists, so they cannot use
/// the account providers; this is the same lookup without them. Returns null
/// (the legacy database) when there is no active account or storage is
/// unavailable.
Future<String?> activeAccountDatabaseName() async {
  try {
    final service = AccountService(const SecureStorageRepository(FlutterSecureStorage()));
    return (await service.load()).active?.databaseName;
  } catch (_) {
    return null;
  }
}

/// Every signed-in account, ordered so the active account comes last.
///
/// The background worker runs one account at a time, and the native HTTP client
/// keeps a single cookie jar for the whole process. Running the active account
/// last leaves its token in that jar, which is the token the foreground app
/// expects to find there when it next makes a request.
Future<List<Account>> backgroundAccountsInRunOrder() async {
  try {
    final service = AccountService(const SecureStorageRepository(FlutterSecureStorage()));
    return (await service.load()).inBackgroundRunOrder();
  } catch (_) {
    return const [];
  }
}
