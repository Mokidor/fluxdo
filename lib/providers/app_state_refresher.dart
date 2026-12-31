import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/pending_post.dart';
import '../services/account/account_manager_service.dart';
import '../storage/app_database.dart';
import 'core_providers.dart';
import 'bookmark_name_suggestions_provider.dart';
import 'bookmark_sync_controller.dart';
import 'chat/chat_channels_provider.dart';
import 'chat/chat_notification_alert_provider.dart';
import 'cloud_bookmark_providers.dart';
import 'export_history_provider.dart';
import 'following_feed_provider.dart';
import 'notification_list_provider.dart';
import 'recent_notifications_provider.dart';
import 'topic_list/topic_list_provider.dart';
import 'topic_list/filter_provider.dart';
import 'topic_list/sort_provider.dart';
import 'topic_list/tab_state_provider.dart';
import 'pinned_categories_provider.dart';
import 'search_provider.dart';
import 'user_content_providers.dart';
import 'category_provider.dart';
import 'message_bus/notification_providers.dart';
import 'message_bus/pm_tracking_providers.dart';
import 'message_bus/session_channel_providers.dart';
import 'message_bus/topic_tracking_providers.dart';
import 'ldc_providers.dart';
import 'cdk_providers.dart';
import 'directory_providers.dart';
import '../modules/metaverse/plugin/providers/metaverse_plugin_providers.dart';

class AppStateRefresher {
  AppStateRefresher._();

  static DateTime? _lastRefreshTime;

  /// 调用方用 [ProviderScope.containerOf] 取 container 后传入，
  /// 避免 [Future.delayed] 闭包持有的 [WidgetRef] 在延迟期间随 widget unmount 失效，
  /// 进而抛 StateError 中断后续 invalidate（曾导致登录后 ProfilePage 卡 loading）。
  static void refreshAll(ProviderContainer container) {
    // 去抖：2 秒内重复调用直接跳过（如 authStateProvider listener + _goToLogin 同时触发）
    final now = DateTime.now();
    if (_lastRefreshTime != null &&
        now.difference(_lastRefreshTime!) < const Duration(seconds: 2)) {
      return;
    }
    _lastRefreshTime = now;

    // 第一批：主页渲染必需（用户信息 + 分类 + 话题列表）
    for (final refresh in _coreRefreshers) {
      refresh(container);
    }
    _refreshTopicTabs(container);
    // 切号或重新登录刷新后，关闭不属于当前账号的旧账号 Hive Box（同账号刷新保留）
    unawaited(() async {
      try {
        final user = await container.read(currentUserProvider.future);
        await AppDatabase.closeAccountBoxes(keepAccountId: user?.username);
      } catch (_) {
        // 容器销毁或拉取当前用户失败时忽略清理异常
      }
    }());
    // 第二批：延迟 1 秒执行，避免并发请求过多触发风控
    Future.delayed(const Duration(seconds: 1), () {
      for (final refresh in _deferredRefreshers) {
        refresh(container);
      }
    });
  }

  /// 多账号切换专用重置与刷新：不受 2 秒去抖抑制，立即释放旧账号内存态、插件宿主与旧账号 Hive Box，
  /// 并按当前活跃账号的偏好槽位重建全部账号级 Provider。
  static Future<void> resetAndRefreshForAccountSwitch(
    ProviderContainer container, {
    String? keepUsername,
  }) async {
    _lastRefreshTime = DateTime.now();

    container.read(bookmarkNameSuggestionsProvider.notifier).clearCache();
    container.read(recentSearchesProvider.notifier).clearCache();
    final clearVisits = container
        .read(recentlyViewedTopicsProvider.notifier)
        .clearCache();
    container.read(bookmarkSyncControllerProvider.notifier).reset();
    PendingReplyTargetRegistry.clear();

    _releaseTopicListTabs(container);
    container.read(activeCategorySlugsProvider.notifier).reset();

    // 停掉旧账号运行中的 Metaverse 脚本宿主实例，但不撤销已安装插件开关与凭证
    if (container.read(metaversePluginHostsProvider.exists)) {
      container.read(metaversePluginHostsProvider).shutdownAll();
      container.invalidate(metaversePluginHostsProvider);
    }

    await clearVisits;
    for (final refresh in _coreRefreshers) {
      refresh(container);
    }
    _refreshTopicTabs(container);
    for (final refresh in _deferredRefreshers) {
      refresh(container);
    }

    final targetUsername =
        keepUsername ?? AccountManagerService.instance.activeAccount?.username;
    // 新账号使用独立 username 前缀 Box，关闭旧账号 Box 放后台执行不阻塞切号响应
    unawaited(
      AppDatabase.closeAccountBoxes(keepAccountId: targetUsername).catchError(
        (_) {},
      ),
    );
  }

  /// 被动失效时的 UI 状态清理：清空当前失效会话的页面状态与打开的 Hive Box，
  /// 若本地仍保留其他已保存账号则不执行全局 `metaversePluginsProvider.signOutAll()`。
  static Future<void> resetForPassiveExpiry(ProviderContainer container) async {
    await resetForLogout(
      container,
      preserveSavedAccountPlugins:
          AccountManagerService.instance.accounts.isNotEmpty,
    );
  }

  /// 取消「添加账号」并回滚至原活跃账号后，恢复此前暂停的 MessageBus 频道订阅与通知计数。
  static void restoreAfterAddAccountRollback(ProviderContainer container) {
    container.invalidate(messageBusInitProvider);
    container.invalidate(notificationChannelProvider);
    container.invalidate(notificationAlertChannelProvider);
    container.invalidate(chatNotificationAlertProvider);
    container.invalidate(logoutChannelProvider);
    container.invalidate(pmTrackingProvider);
    container.invalidate(doNotDisturbProvider);
    container.invalidate(userStatusProvider);
    container.invalidate(userDraftCountProvider);
    container.invalidate(reviewableCountsProvider);
    container.invalidate(topicTrackingStateMetaProvider);
    container.invalidate(topicTrackingStateProvider);
  }

  static Future<void> resetForLogout(
    ProviderContainer container, {
    bool preserveSavedAccountPlugins = false,
  }) async {
    // 若单账号退出已自动切换到下一个有效账号，走切号重建而非全量置空
    final nextActive = AccountManagerService.instance.activeAccount;
    if (nextActive != null && !nextActive.sessionExpired) {
      await resetAndRefreshForAccountSwitch(
        container,
        keepUsername: nextActive.username,
      );
      return;
    }

    _lastRefreshTime = DateTime.now();
    await container.read(currentUserProvider.notifier).clearCache();
    await container.read(userSummaryProvider.notifier).clearCache();
    await container.read(connectStatsProvider.notifier).clearCache();
    container.read(bookmarkNameSuggestionsProvider.notifier).clearCache();
    container.read(recentSearchesProvider.notifier).clearCache();
    final clearVisits = container
        .read(recentlyViewedTopicsProvider.notifier)
        .clearCache();
    container.read(bookmarkSyncControllerProvider.notifier).reset();
    PendingReplyTargetRegistry.clear();
    // 登出时 invalidate 所有（不会发请求，因为数据被清空了）
    for (final refresh in _coreRefreshers) {
      refresh(container);
    }
    for (final refresh in _deferredRefreshers) {
      refresh(container);
    }
    // 重置筛选/排序/标签，并释放所有已实例化的话题列表与标签筛选状态
    container
        .read(topicFilterProvider.notifier)
        .setFilter(TopicListFilter.latest);
    container
        .read(topicSortOrderProvider.notifier)
        .setOrder(TopicSortOrder.defaultOrder);
    container.read(topicSortAscendingProvider.notifier).setAscending(false);
    _releaseTopicListTabs(container);
    container.read(activeCategorySlugsProvider.notifier).reset();
    try {
      await clearVisits;
      await container.read(ldcUserInfoProvider.notifier).disable();
      await container.read(cdkUserInfoProvider.notifier).disable();
      if (preserveSavedAccountPlugins) {
        if (container.read(metaversePluginHostsProvider.exists)) {
          container.read(metaversePluginHostsProvider).shutdownAll();
          container.invalidate(metaversePluginHostsProvider);
        }
      } else {
        await container.read(metaversePluginsProvider.notifier).signOutAll();
      }
    } finally {
      // 登出后统一关闭旧账号打开的全部账号级 Hive Box，释放文件句柄与内存缓存
      await AppDatabase.closeAccountBoxes();
    }
  }

  static void _releaseTopicListTabs(ProviderContainer container) {
    final pinnedIds = container.read(pinnedCategoriesProvider);
    final allTabIds = <int?>{
      null,
      ...pinnedIds,
      ...TopicListNotifier.activeCategoryIds,
    };
    for (final id in allTabIds) {
      if (container.read(tabTagsProvider(id).exists)) {
        container.invalidate(tabTagsProvider(id));
      }
      final listProvider = topicListProvider(id);
      if (container.read(listProvider.exists)) {
        container.read(listProvider.notifier).releaseForLogout();
        container.invalidate(listProvider);
      }
    }
  }

  /// 刷新话题列表各 tab
  /// 只刷新当前 tab，非活跃 tab 标记 stale，切换到时才刷新
  static void _refreshTopicTabs(ProviderContainer container) {
    final currentCategoryId = container.read(currentTabCategoryIdProvider);
    container.invalidate(topicListProvider(currentCategoryId));

    // 非当前 tab 标记 stale，不发请求
    final pinnedIds = container.read(pinnedCategoriesProvider);
    final staleTabs = <int?>{};
    for (final categoryId in [null, ...pinnedIds]) {
      if (categoryId == currentCategoryId) continue;
      staleTabs.add(categoryId);
    }
    container.read(staleTabsProvider.notifier).state = staleTabs;
  }

  /// 第一批：主页渲染必需的 provider
  /// 用户信息、分类列表（tab 栏依赖）
  static final List<void Function(ProviderContainer container)>
      _coreRefreshers = [
    (c) => c.invalidate(currentUserProvider),
    (c) => c.invalidate(recentNotificationsProvider),
    (c) => c.invalidate(categoriesProvider),
    (c) => c.invalidate(topicTrackingStateMetaProvider),
    (c) => c.invalidate(topicTrackingStateProvider),
  ];

  /// 第二批：非首屏必需，延迟执行以降低并发请求量
  static final List<void Function(ProviderContainer container)>
      _deferredRefreshers = [
    (c) => c.invalidate(userSummaryProvider),
    (c) => c.invalidate(notificationListProvider),
    (c) => c.invalidate(tagsProvider),
    (c) => c.invalidate(canTagTopicsProvider),
    (c) {
      final activeSlugs = c.read(activeCategorySlugsProvider);
      for (final slug in activeSlugs) {
        c.invalidate(categoryTopicsProvider(slug));
      }
    },
    (c) => c.invalidate(browsingHistoryProvider),
    (c) => c.invalidate(bookmarksProvider),
    (c) => c.invalidate(myTopicsProvider),
    (c) => c.invalidate(followingFeedProvider),
    (c) => c.invalidate(exportHistoryProvider),
    (c) => c.invalidate(exportHistoryDaoProvider),
    (c) => c.invalidate(cloudBookmarkMirrorDaoProvider),
    (c) => c.invalidate(cloudBookmarksProvider),
    (c) => c.invalidate(chatChannelsProvider),
    (c) => c.invalidate(chatNotificationAlertProvider),
    (c) => c.invalidate(notificationCountStateProvider),
    (c) => c.invalidate(notificationChannelProvider),
    (c) => c.invalidate(notificationAlertChannelProvider),
    (c) => c.invalidate(logoutChannelProvider),
    (c) => c.invalidate(pmTrackingProvider),
    (c) => c.invalidate(doNotDisturbProvider),
    (c) => c.invalidate(userStatusProvider),
    (c) => c.invalidate(userDraftCountProvider),
    (c) => c.invalidate(reviewableCountsProvider),
    (c) => c.invalidate(messageBusInitProvider),
    (c) => c.invalidate(ldcUserInfoProvider),
    (c) => c.invalidate(cdkUserInfoProvider),
    (c) => c.invalidate(connectStatsProvider),
    (c) => c.invalidate(recentSearchesProvider),
  ];
}
