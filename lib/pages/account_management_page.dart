import 'package:app_icons/app_icons.dart';
import 'package:common_ui/common_ui.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flux_ui/flux_ui.dart';

import '../l10n/s.dart';
import '../models/stored_account.dart';
import '../providers/account_providers.dart';
import '../utils/time_utils.dart';
import '../widgets/account/account_flow_helper.dart';
import '../widgets/common/smart_avatar.dart';

/// 多账号管理页：支持查看本机已保存账号列表、上次活跃时间、会话状态，
/// 并可执行切换、过期账号重新登录、添加新账号或单账号退出移除。
class AccountManagementPage extends ConsumerWidget {
  const AccountManagementPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = FluxTheme.of(context);
    final scheme = theme.colorScheme;
    final accountState = ref.watch(accountStateProvider);
    final accounts = accountState.accounts;
    final activeKey = accountState.activeAccountKey;

    return FluxScaffold(
      appBar: FluxPageBar(
        title: Text(context.l10n.account_manageTitle),
        actions: [
          FluxIconButton(
            label: context.l10n.account_addAction,
            onPressed: accountState.isTransitioning
                ? null
                : () => AccountFlowHelper.addOrReloginAccount(context),
            icon: AppIcon(AppIcons.addUser),
          ),
        ],
      ),
      scrollBody: (topInset) => Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: accounts.isEmpty
              ? Padding(
                  padding: EdgeInsets.only(top: topInset),
                  child: _buildEmptyState(
                    context,
                    theme,
                    scheme,
                    accountState.isTransitioning,
                  ),
                )
              : ListView(
                  padding: EdgeInsets.fromLTRB(
                    16,
                    16 + topInset,
                    16,
                    24 + MediaQuery.paddingOf(context).bottom,
                  ),
                  children: [
                    FluxListGroup(
                      children: [
                        for (final account in accounts)
                          _ManagedAccountCardTile(
                            key: ValueKey(
                              'manage-account-${account.accountKey}',
                            ),
                            account: account,
                            isActive: account.accountKey == activeKey,
                            isBusy: accountState.isTransitioning,
                          ),
                      ],
                    ),
                    const SizedBox(height: 20),
                    FluxButton(
                      variant: FluxButtonVariant.tonal,
                      onPressed: accountState.isTransitioning
                          ? null
                          : () => AccountFlowHelper.addOrReloginAccount(
                              context,
                            ),
                      icon: AppIcon(AppIcons.addUser, size: 20),
                      style: FluxButtonStyle.fixed(
                        minimumSize: const Size(double.infinity, 48),
                        shape: RoundedSuperellipseBorder(
                          borderRadius: context.shapes.borderRadius(16),
                        ),
                      ),
                      child: Text(context.l10n.account_addAction),
                    ),
                  ],
                ),
        ),
      ),
    );
  }

  Widget _buildEmptyState(
    BuildContext context,
    FluxThemeData theme,
    FluxPalette scheme,
    bool isBusy,
  ) {
    return Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 72,
            height: 72,
            decoration: ShapeDecoration(
              color: scheme.surfaceContainerHighest,
              shape: context.shapes.circle(),
            ),
            child: Center(
              child: AppIcon(
                AppIcons.people,
                size: 36,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          const SizedBox(height: 16),
          Text(
            context.l10n.account_emptyTitle,
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            context.l10n.account_emptySubtitle,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 24),
          FluxButton(
            onPressed: isBusy
                ? null
                : () => AccountFlowHelper.addOrReloginAccount(context),
            icon: AppIcon(AppIcons.addUser, size: 20),
            style: FluxButtonStyle.fixed(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
              shape: RoundedSuperellipseBorder(
                borderRadius: context.shapes.borderRadius(16),
              ),
            ),
            child: Text(context.l10n.account_addAction),
          ),
        ],
      ),
    );
  }
}

class _ManagedAccountCardTile extends StatelessWidget {
  const _ManagedAccountCardTile({
    super.key,
    required this.account,
    required this.isActive,
    required this.isBusy,
  });

  final StoredAccount account;
  final bool isActive;
  final bool isBusy;

  @override
  Widget build(BuildContext context) {
    final theme = FluxTheme.of(context);
    final scheme = theme.colorScheme;
    final avatarUrl = account.getAvatarUrl(size: 96);
    final relativeTime = TimeUtils.formatRelativeTime(account.lastActiveAt);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      child: Row(
        children: [
          SmartAvatar(
            imageUrl: avatarUrl.isNotEmpty ? avatarUrl : null,
            radius: 24,
            fallbackText: account.displayName,
            backgroundColor: scheme.surfaceContainerHighest,
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      account.displayName,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (account.userId != null || account.trustLevel > 0)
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
                          context.l10n.user_trustLevelShort(account.trustLevel),
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: scheme.onSecondaryContainer,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    if (isActive && !account.sessionExpired)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 1.5,
                        ),
                        decoration: ShapeDecoration(
                          color: context.emphasis.selected.withValues(
                            alpha: 0.14,
                          ),
                          shape: RoundedSuperellipseBorder(
                            borderRadius: context.shapes.borderRadius(6),
                          ),
                        ),
                        child: Text(
                          context.l10n.account_currentBadge,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: context.emphasis.selected,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    if (account.sessionExpired)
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
                ),
                const SizedBox(height: 3),
                Text(
                  '@${account.username}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                if (relativeTime.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    context.l10n.account_lastActive(relativeTime),
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.outline,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 8),
          if (account.sessionExpired)
            FluxButton(
              variant: FluxButtonVariant.tonal,
              onPressed: isBusy
                  ? null
                  : () => AccountFlowHelper.addOrReloginAccount(
                      context,
                      reloginAccount: account,
                    ),
              style: FluxButtonStyle.fixed(
                density: FluxDensity.compact,
                shape: RoundedSuperellipseBorder(
                  borderRadius: context.shapes.borderRadius(12),
                ),
              ),
              child: Text(context.l10n.account_reloginAction),
            )
          else if (!isActive)
            FluxButton(
              variant: FluxButtonVariant.tonal,
              onPressed: isBusy
                  ? null
                  : () => AccountFlowHelper.switchOrReloginAccount(
                      context,
                      account,
                    ),
              style: FluxButtonStyle.fixed(
                density: FluxDensity.compact,
                shape: RoundedSuperellipseBorder(
                  borderRadius: context.shapes.borderRadius(12),
                ),
              ),
              child: Text(context.l10n.account_switchAction),
            ),
          const SizedBox(width: 4),
          FluxIconButton(
            label: context.l10n.account_removeTitle,
            onPressed: isBusy
                ? null
                : () => AccountFlowHelper.confirmAndRemoveAccount(
                    context,
                    account,
                  ),
            icon: AppIcon(
              isActive ? AppIcons.logout : AppIcons.removeUser,
              size: 20,
              color: scheme.error.withValues(alpha: 0.85),
            ),
          ),
        ],
      ),
    );
  }
}
