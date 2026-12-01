import 'dart:async';

import 'package:auto_route/auto_route.dart';
import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/domain/models/account.model.dart';
import 'package:immich_mobile/extensions/build_context_extensions.dart';
import 'package:immich_mobile/generated/translations.g.dart';
import 'package:immich_mobile/providers/account.provider.dart';
import 'package:immich_mobile/routing/router.dart';

/// Lists the signed-in accounts and lets the user switch between them or add
/// another one. Rendered inside the profile drawer.
class AppBarAccountSwitcher extends ConsumerWidget {
  const AppBarAccountSwitcher({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final accounts = ref.watch(accountsProvider);
    final activeId = ref.watch(activeAccountProvider)?.id;
    if (accounts.isEmpty) {
      return const SizedBox.shrink();
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final account in accounts) _AccountTile(account: account, isActive: account.id == activeId),
        const _AddAccountTile(),
      ],
    );
  }
}

class _AccountTile extends ConsumerWidget {
  const _AccountTile({required this.account, required this.isActive});

  final Account account;
  final bool isActive;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = context.themeData;
    final initial = account.name.isEmpty ? '?' : account.name.substring(0, 1).toUpperCase();

    return ListTile(
      dense: true,
      contentPadding: const EdgeInsets.only(left: 30, right: 30),
      minLeadingWidth: 40,
      leading: CircleAvatar(
        radius: 16,
        backgroundColor: context.primaryColor.withAlpha(40),
        child: Text(initial, style: theme.textTheme.labelLarge?.copyWith(color: context.primaryColor)),
      ),
      title: Text(account.name, style: theme.textTheme.labelLarge),
      subtitle: Text(account.email, style: theme.textTheme.bodySmall),
      trailing: isActive ? Icon(Icons.check_circle, size: 20, color: context.primaryColor) : null,
      onTap: () => _switch(context, ref),
    );
  }

  Future<void> _switch(BuildContext context, WidgetRef ref) async {
    if (isActive) {
      ContextHelper(context).pop();
      return;
    }

    // Persist the choice first, then rebuild the app against the account's
    // database. The rebuild dismisses this drawer and the splash screen resumes
    // the session for the new account.
    await ref.read(accountRegistryProvider.notifier).switchTo(account.id);
    await ref.read(accountSwitchProvider)(account.databaseName);
  }
}

class _AddAccountTile extends ConsumerWidget {
  const _AddAccountTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = context.themeData;
    return ListTile(
      dense: true,
      contentPadding: const EdgeInsets.only(left: 30, right: 30),
      minLeadingWidth: 40,
      leading: Icon(Icons.person_add_alt, size: 20, color: theme.textTheme.labelLarge?.color?.withAlpha(250)),
      title: Text(context.t.add_account, style: theme.textTheme.labelLarge),
      onTap: () {
        ContextHelper(context).pop();
        unawaited(context.pushRoute(const LoginRoute()));
      },
    );
  }
}
