import 'dart:async';

import 'package:common_ui/common_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../l10n/s.dart';
import '../../models/stored_account.dart';
import '../../pages/login_page.dart';
import '../../providers/app_state_refresher.dart';
import '../../providers/core_providers.dart';
import '../../services/account/account_manager_service.dart';
import '../../services/browser_trust_coordinator.dart';
import '../../services/discourse/discourse_service.dart';
import '../../services/log/log_writer.dart';
import '../../services/toast_service.dart';
import '../../utils/dialog_utils.dart';
import '../common/loading_dialog.dart';

/// 多账号切换、添加/重登、单账号退出移除的统一交互编排。
///
/// 所有异步流程均在 await 前提前捕获 [ProviderContainer] 与根 [NavigatorState]，
/// 避免切号/登出过程中页面重建导致 `context` 失效或加载弹窗悬挂。
class AccountFlowHelper {
  AccountFlowHelper._();

  /// 切换到已保存账号；若目标账号已标记会话过期或本地已无有效快照，自动引导重新登录该账号。
  static Future<bool> switchOrReloginAccount(
    BuildContext context,
    StoredAccount target,
  ) async {
    final manager = AccountManagerService.instance;
    if (manager.isTransitioning) return false;

    if (target.accountKey == manager.activeAccountKey &&
        !target.sessionExpired) {
      return false;
    }

    if (target.sessionExpired) {
      return addOrReloginAccount(context, reloginAccount: target);
    }

    final container = ProviderScope.containerOf(context, listen: false);
    final rootNav = Navigator.of(context, rootNavigator: true);
    final loading = LoadingDialog.show(
      context,
      message: S.current.account_switchingLoading,
    );

    bool switched = false;
    try {
      switched = await DiscourseService().switchToAccount(target.accountKey);
      if (!switched) {
        await AppStateRefresher.resetForPassiveExpiry(container);
      } else {
        await AppStateRefresher.resetAndRefreshForAccountSwitch(
          container,
          keepUsername: target.username,
        );
        try {
          await Future.wait([
            container.read(currentUserProvider.future),
            container.read(userSummaryProvider.future),
          ]).timeout(const Duration(seconds: 8));
        } catch (e) {
          debugPrint('[AccountFlow] 切号后预热用户资料超时或异常(忽略): $e');
        }
      }
    } catch (e) {
      debugPrint('[AccountFlow] 切换账号失败: $e');
      ToastService.showError(e.toString());
      return false;
    } finally {
      loading.hide();
    }

    if (!switched) {
      ToastService.showInfo(S.current.auth_loginExpiredRelogin);
      if (rootNav.mounted) {
        return addOrReloginAccount(rootNav.context, reloginAccount: target);
      }
      return false;
    }

    LogWriter.instance.write({
      'timestamp': DateTime.now().toIso8601String(),
      'level': 'info',
      'type': 'lifecycle',
      'event': 'account_switched',
      'message': '用户切换活跃账号',
      'accountKey': target.accountKey,
      'username': target.username,
    });
    ToastService.showSuccess(S.current.account_switchedToast(target.username));
    return true;
  }

  /// 进入干净的登录上下文以添加新账号（或为指定过期账号重新登录）。
  ///
  /// 若用户中途返回、取消或登录失败，自动无损回滚至进入前的活跃账号。
  static Future<bool> addOrReloginAccount(
    BuildContext context, {
    StoredAccount? reloginAccount,
  }) async {
    final manager = AccountManagerService.instance;
    if (manager.isTransitioning) return false;

    final container = ProviderScope.containerOf(context, listen: false);
    final rootNav = Navigator.of(context, rootNavigator: true);

    final prepLoading = LoadingDialog.show(
      context,
      message: S.current.account_preparingAddLoading,
    );
    try {
      await DiscourseService().beginAddAccountContext(
        reloginAccountKey: reloginAccount?.accountKey,
      );
    } finally {
      prepLoading.hide();
    }

    bool? loginResult;
    try {
      if (!rootNav.mounted) return false;
      loginResult = await rootNav.push<bool>(
        InteractionPageRoute(builder: (_) => const LoginPage()),
      );
    } finally {
      // 无论因返回键、侧滑手势还是异常退出登录页，只要未完成新登录提交，均执行无损回滚
      if (loginResult != true && manager.isAddingAccount) {
        final restoreLoading = rootNav.mounted
            ? LoadingDialog.show(
                rootNav.context,
                message: S.current.account_restoringLoading,
              )
            : null;
        try {
          final restored = await DiscourseService()
              .rollbackAddAccountContextIfNeeded(refreshPreload: true);
          if (restored != null && !restored.sessionExpired) {
            AppStateRefresher.restoreAfterAddAccountRollback(container);
            BrowserTrustCoordinator.instance.startClearanceRefresh(
              reason: 'add_account_rollback',
            );
          }
        } finally {
          restoreLoading?.hide();
        }
      }
    }

    if (loginResult != true) {
      return false;
    }

    await WidgetsBinding.instance.endOfFrame;
    final active = manager.activeAccount;
    await AppStateRefresher.resetAndRefreshForAccountSwitch(
      container,
      keepUsername: active?.username,
    );

    final dataLoading = rootNav.mounted
        ? LoadingDialog.show(
            rootNav.context,
            message: S.current.profile_loadingData,
          )
        : null;
    try {
      await Future.wait([
        container.read(currentUserProvider.future),
        container.read(userSummaryProvider.future),
      ]).timeout(const Duration(seconds: 10));
    } catch (e) {
      debugPrint('[AccountFlow] 添加账号后加载资料超时或异常(忽略): $e');
    } finally {
      dataLoading?.hide();
    }
    return true;
  }

  /// 弹窗确认后退出并移除指定账号。
  ///
  /// - 移除当前活跃账号时：若仍有其他有效账号，服务端登出当前号后自动无缝切换到下一个有效账号；
  ///   无其他有效账号时回到未登录态。
  /// - 移除非当前活跃账号时：仅清理该账号本地存储，不影响当前活跃账号会话。
  static Future<bool> confirmAndRemoveAccount(
    BuildContext context,
    StoredAccount target,
  ) async {
    final manager = AccountManagerService.instance;
    if (manager.isTransitioning) return false;

    final isCurrentActive = target.accountKey == manager.activeAccountKey;
    final nextCandidate = isCurrentActive
        ? manager.pickNextValidAccount(excludeKey: target.accountKey)
        : null;

    final dialogMessage = isCurrentActive && nextCandidate != null
        ? context.l10n.account_removeAndAutoSwitchContent(
            target.username,
            nextCandidate.username,
          )
        : context.l10n.account_removeContent(target.username);

    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(dialogContext.l10n.account_removeTitle),
        content: Text(dialogMessage),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(dialogContext.l10n.common_cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(
              isCurrentActive
                  ? dialogContext.l10n.common_exit
                  : dialogContext.l10n.account_removeAction,
            ),
          ),
        ],
      ),
    );

    if (confirmed != true || !context.mounted) return false;

    final container = ProviderScope.containerOf(context, listen: false);
    final loading = LoadingDialog.show(
      context,
      message: context.l10n.profile_loggingOut,
    );

    LogWriter.instance.write({
      'timestamp': DateTime.now().toIso8601String(),
      'level': 'info',
      'type': 'lifecycle',
      'event': 'account_remove',
      'message': isCurrentActive ? '用户主动退出并移除当前账号' : '用户移除已保存的非活跃账号',
      'accountKey': target.accountKey,
      'username': target.username,
    });

    ({StoredAccount? switchedTo, bool loggedOutAll})? result;
    try {
      result = await DiscourseService().logoutAccount(
        accountKey: target.accountKey,
        // 仅在移除当前活跃且未过期的账号时通知服务端销毁该会话
        callApi: isCurrentActive && !target.sessionExpired,
      );
      if (isCurrentActive) {
        if (result.switchedTo != null && !result.switchedTo!.sessionExpired) {
          await AppStateRefresher.resetAndRefreshForAccountSwitch(
            container,
            keepUsername: result.switchedTo!.username,
          );
          try {
            await Future.wait([
              container.read(currentUserProvider.future),
              container.read(userSummaryProvider.future),
            ]).timeout(const Duration(seconds: 8));
          } catch (_) {}
        } else {
          await AppStateRefresher.resetForLogout(container);
        }
      }
    } catch (e) {
      debugPrint('[AccountFlow] 移除账号异常: $e');
      if (isCurrentActive) {
        await AppStateRefresher.resetForLogout(container);
      }
    } finally {
      loading.hide();
    }

    final switchedAccount = isCurrentActive ? result?.switchedTo : null;
    if (switchedAccount != null && !switchedAccount.sessionExpired) {
      ToastService.showSuccess(
        S.current.account_switchedToast(switchedAccount.username),
      );
    } else {
      ToastService.showSuccess(S.current.account_removedToast(target.username));
    }
    return true;
  }
}
