import 'package:app_icons/app_icons.dart';
import 'package:common_ui/common_ui.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flux_ui/flux_ui.dart';

import '../../l10n/s.dart';
import '../../models/stored_account.dart';
import '../../pages/account_management_page.dart';
import '../../providers/account_providers.dart';
import '../../utils/dialog_utils.dart';
import '../../utils/responsive.dart';
import '../common/smart_avatar.dart';
import 'account_flow_helper.dart';

/// 多账号快速切换弹层：
/// - 手机端以底部弹层（[showAppBottomSheet] + [FluxSheetScaffold]）弹出；
/// - 平板与桌面端以居中模态框（[showAppDialog] + [FluxDialog]）弹出。
class AccountSwitcherSheet {
  AccountSwitcherSheet._();

  static Future<void> show(BuildContext context) async {
    if (Responsive.isMobile(context)) {
      await showAppBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        backgroundColor: FluxSwatches.transparent,
        useRootNavigator: true,
        builder: (_) => const FluxSheetScaffold(
          showCloseButton: false,
          showDragHandle: true,
          contentPadding: EdgeInsets.zero,
          child: AccountSwitcherPanel(inSheet: true),
        ),
      );
    } else {
      await showAppDialog<void>(
        context: context,
        builder: (dialogContext) => FluxDialog(
          clipBehavior: Clip.antiAlias,
          shape: RoundedSuperellipseBorder(
            borderRadius: dialogContext.shapes.borderRadius(24),
          ),
          child: const SizedBox(
            width: 420,
            child: AccountSwitcherPanel(inSheet: false),
          ),
        ),
      );
    }
  }
}

class AccountSwitcherPanel extends ConsumerWidget {
  const AccountSwitcherPanel({super.key, required this.inSheet});

  final bool inSheet;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = FluxTheme.of(context);
    final scheme = theme.colorScheme;
    final accountState = ref.watch(accountStateProvider);
    final accounts = accountState.accounts;
    final activeKey = accountState.activeAccountKey;

    final maxListHeight = MediaQuery.sizeOf(context).height * 0.52;

    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.fromLTRB(16, inSheet ? 4 : 16, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    context.l10n.account_switchTitle,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (accounts.isNotEmpty)
                  FluxButton(
                    variant: FluxButtonVariant.plain,
                    onPressed: () {
                      final rootNav = Navigator.of(
                        context,
                        rootNavigator: true,
                      );
                      Navigator.of(context).pop();
                      rootNav.push(
                        InteractionPageRoute(
                          builder: (_) => const AccountManagementPage(),
                        ),
                      );
                    },
                    icon: AppIcon(AppIcons.manageAccount, size: 18),
                    child: Text(context.l10n.account_manageAction),
                  ),
                if (!inSheet)
                  FluxIconButton(
                    label: context.l10n.common_close,
                    onPressed: () => Navigator.of(context).pop(),
                    icon: AppIcon(AppIcons.close, size: 20),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            if (accounts.isNotEmpty) ...[
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxListHeight),
                child: SingleChildScrollView(
                  child: FluxListGroup(
                    children: [
                      for (final account in accounts)
                        _AccountSwitchTile(
                          key: ValueKey('switcher-account-${account.accountKey}'),
                          account: account,
                          isActive: account.accountKey == activeKey,
                          onTap: () {
                            final rootNav = Navigator.of(
                              context,
                              rootNavigator: true,
                            );
                            Navigator.of(context).pop();
                            if (account.accountKey == activeKey &&
                                !account.sessionExpired) {
                              return;
                            }
                            if (rootNav.mounted) {
                              AccountFlowHelper.switchOrReloginAccount(
                                rootNav.context,
                                account,
                              );
                            }
                          },
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
            ] else ...[
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 20,
                ),
                decoration: ShapeDecoration(
                  color: scheme.surfaceContainerLow,
                  shape: RoundedSuperellipseBorder(
                    borderRadius: context.shapes.borderRadius(16),
                  ),
                ),
                child: Column(
                  children: [
                    AppIcon(
                      AppIcons.people,
                      size: 32,
                      color: scheme.outline,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      context.l10n.account_emptyTitle,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      context.l10n.account_emptySubtitle,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
            ],
            FluxListGroup(
              children: [
                FluxListAction(
                  key: const ValueKey('switcher-add-account'),
                  onTap: () {
                    final rootNav = Navigator.of(context, rootNavigator: true);
                    Navigator.of(context).pop();
                    if (rootNav.mounted) {
                      AccountFlowHelper.addOrReloginAccount(rootNav.context);
                    }
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 14,
                    ),
                    child: Row(
                      children: [
                        Container(
                          width: 40,
                          height: 40,
                          decoration: ShapeDecoration(
                            color: context.emphasis.accent.withValues(
                              alpha: 0.12,
                            ),
                            shape: context.shapes.circle(),
                          ),
                          child: Center(
                            child: AppIcon(
                              AppIcons.addUser,
                              color: context.emphasis.accent,
                              size: 20,
                            ),
                          ),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Text(
                            context.l10n.account_addAction,
                            style: theme.textTheme.bodyLarge?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        AppIcon(
                          AppIcons.chevronRight,
                          size: 20,
                          color: scheme.outline.withValues(alpha: 0.5),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _AccountSwitchTile extends StatelessWidget {
  const _AccountSwitchTile({
    super.key,
    required this.account,
    required this.isActive,
    required this.onTap,
  });

  final StoredAccount account;
  final bool isActive;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = FluxTheme.of(context);
    final scheme = theme.colorScheme;
    final avatarUrl = account.getAvatarUrl(size: 96);

    return FluxListAction(
      onTap: onTap,
      selected: isActive && !account.sessionExpired,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          children: [
            SmartAvatar(
              imageUrl: avatarUrl.isNotEmpty ? avatarUrl : null,
              radius: 21,
              fallbackText: account.displayName,
              backgroundColor: scheme.surfaceContainerHighest,
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          account.displayName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyLarge?.copyWith(
                            fontWeight: isActive
                                ? FontWeight.w600
                                : FontWeight.w500,
                          ),
                        ),
                      ),
                      if (account.userId != null || account.trustLevel > 0) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 5,
                            vertical: 1.5,
                          ),
                          decoration: ShapeDecoration(
                            color: scheme.secondaryContainer,
                            shape: RoundedSuperellipseBorder(
                              borderRadius: context.shapes.borderRadius(4),
                            ),
                          ),
                          child: Text(
                            context.l10n.user_trustLevelShort(
                              account.trustLevel,
                            ),
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: scheme.onSecondaryContainer,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 2),
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          '@${account.username}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      if (account.sessionExpired) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1.5,
                          ),
                          decoration: ShapeDecoration(
                            color: scheme.errorContainer,
                            shape: RoundedSuperellipseBorder(
                              borderRadius: context.shapes.borderRadius(6),
                            ),
                          ),
                          child: Text(
                            context.l10n.account_expiredBadge,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: scheme.onErrorContainer,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (isActive && !account.sessionExpired)
              AppIcon(
                AppIcons.checkCircle,
                fill: 1,
                size: 22,
                color: context.emphasis.selected,
              )
            else if (account.sessionExpired)
              Text(
                context.l10n.account_reloginAction,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: scheme.error,
                  fontWeight: FontWeight.w600,
                ),
              )
            else
              AppIcon(
                AppIcons.swap,
                size: 20,
                color: scheme.onSurfaceVariant,
              ),
          ],
        ),
      ),
    );
  }
}
