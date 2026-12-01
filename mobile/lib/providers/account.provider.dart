// ignore_for_file: use-ref-and-state-synchronously

import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/domain/models/account.model.dart';
import 'package:immich_mobile/domain/services/account.service.dart';
import 'package:immich_mobile/repositories/secure_storage.repository.dart';

final accountServiceProvider = Provider<AccountService>(
  (ref) => AccountService(ref.watch(secureStorageRepositoryProvider)),
);

/// The account registry, loaded once and mutated through this notifier.
class AccountRegistryNotifier extends AsyncNotifier<AccountRegistry> {
  @override
  Future<AccountRegistry> build() => ref.watch(accountServiceProvider).load();

  AccountService get _service => ref.read(accountServiceProvider);

  Future<void> addAccount(Account account) async {
    state = AsyncValue.data(await _service.addAccount(account));
  }

  Future<void> switchTo(String accountId) async {
    state = AsyncValue.data(await _service.switchTo(accountId));
  }

  Future<void> removeAccount(String accountId) async {
    state = AsyncValue.data(await _service.removeAccount(accountId));
  }

  Future<void> updateToken(String accountId, String accessToken) async {
    state = AsyncValue.data(await _service.updateToken(accountId, accessToken));
  }
}

final accountRegistryProvider = AsyncNotifierProvider<AccountRegistryNotifier, AccountRegistry>(
  AccountRegistryNotifier.new,
);

/// Every signed-in account, or an empty list before the registry has loaded.
final accountsProvider = Provider<List<Account>>((ref) {
  return ref.watch(accountRegistryProvider).valueOrNull?.accounts ?? const [];
});

/// The active account, or null before the registry has loaded or when none is
/// selected.
final activeAccountProvider = Provider<Account?>((ref) {
  return ref.watch(accountRegistryProvider).valueOrNull?.active;
});

/// Rebuilds the app against the database named by the argument (null means the
/// legacy single-account database). Overridden by the root [AccountScope];
/// there is no default. Callers persist the new active account through
/// [AccountRegistryNotifier.switchTo] first, then pass its `databaseName` here.
final accountSwitchProvider = Provider<Future<void> Function(String?)>(
  (ref) => throw UnimplementedError('accountSwitchProvider must be overridden by AccountScope'),
);
