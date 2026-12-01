import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/domain/models/account.model.dart';
import 'package:immich_mobile/providers/account.provider.dart';
import 'package:immich_mobile/widgets/common/app_bar_dialog/app_bar_account_switcher.dart';

import '../../../widget_tester_extensions.dart';

class _FakeRegistryNotifier extends AccountRegistryNotifier {
  _FakeRegistryNotifier(this.registry);

  final AccountRegistry registry;
  final List<String> switchedTo = [];

  @override
  Future<AccountRegistry> build() async => registry;

  @override
  Future<void> switchTo(String accountId) async {
    switchedTo.add(accountId);
  }
}

Account _account(String userId) {
  const endpoint = 'https://photos.example.com/api';
  final id = Account.idFor(serverEndpoint: endpoint, userId: userId);
  return Account(
    id: id,
    serverUrl: 'https://photos.example.com',
    serverEndpoint: endpoint,
    userId: userId,
    email: '$userId@example.com',
    name: userId,
    accessToken: 'token-$userId',
    databaseName: Account.databaseNameFor(id),
  );
}

void main() {
  testWidgets('lists every account and marks the active one', (tester) async {
    final first = _account('alice');
    final second = _account('bob');
    final notifier = _FakeRegistryNotifier(AccountRegistry(accounts: [first, second], activeAccountId: first.id));

    await tester.pumpConsumerWidget(
      const Scaffold(body: AppBarAccountSwitcher()),
      overrides: [accountRegistryProvider.overrideWith(() => notifier)],
    );

    expect(find.text('alice'), findsOneWidget);
    expect(find.text('bob'), findsOneWidget);
    expect(find.byIcon(Icons.check_circle), findsOneWidget);
  });

  testWidgets('switching to another account persists it and swaps the database', (tester) async {
    final first = _account('alice');
    final second = _account('bob');
    final notifier = _FakeRegistryNotifier(AccountRegistry(accounts: [first, second], activeAccountId: first.id));
    final switchedDatabases = <String?>[];

    await tester.pumpConsumerWidget(
      const Scaffold(body: AppBarAccountSwitcher()),
      overrides: [
        accountRegistryProvider.overrideWith(() => notifier),
        accountSwitchProvider.overrideWithValue((databaseName) async => switchedDatabases.add(databaseName)),
      ],
    );

    await tester.tap(find.text('bob'));
    await tester.pumpAndSettle();

    expect(notifier.switchedTo, [second.id]);
    expect(switchedDatabases, [second.databaseName]);
  });

  testWidgets('renders nothing when there are no accounts', (tester) async {
    final notifier = _FakeRegistryNotifier(const AccountRegistry());

    await tester.pumpConsumerWidget(
      const Scaffold(body: AppBarAccountSwitcher()),
      overrides: [accountRegistryProvider.overrideWith(() => notifier)],
    );

    expect(find.byType(ListTile), findsNothing);
  });
}
