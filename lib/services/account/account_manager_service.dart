import 'dart:async';
import 'dart:convert';

import 'package:enhanced_cookie_jar/enhanced_cookie_jar.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/stored_account.dart';
import '../../models/user.dart';
import '../credential_store_service.dart';
import '../local_draft_store.dart';
import '../network/cookie/cookie_jar_service.dart';
import '../network/cookie/csrf_token_service.dart';
import '../storage/secret_store.dart';
import '../storage/system_secret_store.dart';
import '../user_api_key_service.dart';
import '../../storage/app_database.dart';
import 'account_session_store.dart';

/// 添加新账号期间暂存的原活跃账号现场（取消或失败时用于无损回滚）。
class _StagedAccountContext {
  const _StagedAccountContext({
    required this.previousAccount,
    required this.previousSession,
  });

  final StoredAccount? previousAccount;
  final AccountSessionSnapshot previousSession;
}

/// 异步串行互斥锁，防止并发切号、添加账号、登出或失效回调导致 Cookie 与偏好槽位串写。
class _AsyncMutex {
  Future<void>? _tail;

  Future<T> synchronized<T>(Future<T> Function() action) {
    final previous = _tail;
    final completer = Completer<void>();
    _tail = completer.future;

    Future<T> run() async {
      if (previous != null) {
        try {
          await previous;
        } catch (_) {}
      }
      try {
        return await action();
      } finally {
        completer.complete();
        if (identical(_tail, completer.future)) {
          _tail = null;
        }
      }
    }

    return run();
  }
}

/// 多账号注册表、会话快照与按账号偏好槽位管理服务。
///
/// 设计约束：
/// - 启动首帧前通过 [initializeSync] 仅读取 `SharedPreferences` 中的非敏感账号元数据，
///   不在 `runApp()` 前阻塞等待系统钥匙串；
/// - 敏感 Cookie（`_t`、`_forum_session` 及各子域 OAuth 会话）与 CSRF Token 统一通过
///   [AccountSessionStore] 存入 [SecretStore] 的按账号 [SecretScope]；
/// - 老版本已登录单账号升级后通过 [ensureMigratedAndSynced] 自动纳入账号列表并设为当前活跃账号。
class AccountManagerService extends ChangeNotifier {
  AccountManagerService._internal();
  static final AccountManagerService _instance =
      AccountManagerService._internal();
  factory AccountManagerService() => _instance;
  static AccountManagerService get instance => _instance;

  static const String registryPrefsKey = 'accounts_registry_v1';
  static const String activeAccountPrefsKey = 'accounts_active_key_v1';
  static const String _prefSlotPrefix = 'accounts_pref_slot_v1';

  static const List<String> _scopedBoolPrefKeys = <String>[
    'ldc_enabled',
    'cdk_enabled',
  ];

  static const List<String> _scopedStringPrefKeys = <String>[
    'current_user_cache',
    'current_user_cache_username',
    'user_summary_cache',
    'user_summary_cache_username',
    'ldc_user_info',
    'ldc_user_info_username',
    'cdk_user_info',
    'cdk_user_info_username',
    'connect_stats_cache',
    'connect_stats_cache_username',
  ];

  final _AsyncMutex _mutex = _AsyncMutex();

  SharedPreferences? _prefs;
  AccountSessionStore _sessionStore = AccountSessionStore();
  CookieJarService _cookieJar = CookieJarService();
  CsrfTokenService _csrfService = CsrfTokenService();
  UserApiKeyService _userApiKeyService = UserApiKeyService();
  CredentialStoreService _credentialStore = CredentialStoreService();

  List<StoredAccount> _accounts = const <StoredAccount>[];
  String? _activeAccountKey;
  _StagedAccountContext? _stagedAddContext;
  bool _isTransitioning = false;
  bool _syncInitialized = false;
  Timer? _persistDebounce;

  List<StoredAccount> get accounts => List.unmodifiable(_accounts);

  String? get activeAccountKey => _activeAccountKey;

  StoredAccount? get activeAccount {
    final key = _activeAccountKey;
    if (key == null || key.isEmpty) return null;
    for (final account in _accounts) {
      if (account.accountKey == key) return account;
    }
    return null;
  }

  /// 是否正处于「添加新账号」的干净临时登录上下文。
  bool get isAddingAccount => _stagedAddContext != null;

  /// 是否正在执行账号切换 / 添加回滚 / 登出迁移。
  bool get isTransitioning => _isTransitioning;

  /// 除当前活跃账号外，是否还有其他未过期的可用账号。
  bool get hasOtherValidAccounts => _accounts.any(
    (a) => a.accountKey != _activeAccountKey && !a.sessionExpired,
  );

  /// 列表中是否存在会话已过期的保存账号（用于个人页入口角标提示）。
  bool get hasExpiredAccounts => _accounts.any((a) => a.sessionExpired);

  StoredAccount? findByKey(String? accountKey) {
    if (accountKey == null || accountKey.isEmpty) return null;
    for (final account in _accounts) {
      if (account.accountKey == accountKey) return account;
    }
    return null;
  }

  StoredAccount? findMatching({int? userId, String? username}) {
    for (final account in _accounts) {
      if (account.matchesIdentity(userId: userId, username: username)) {
        return account;
      }
    }
    return null;
  }

  /// 挑选除 [excludeKey] 外的下一个最佳活跃账号（优先未过期且最近活跃时间最新）。
  StoredAccount? pickNextValidAccount({String? excludeKey}) {
    final candidates = _accounts
        .where((a) => a.accountKey != excludeKey && !a.sessionExpired)
        .toList();
    if (candidates.isEmpty) return null;
    candidates.sort((a, b) => b.lastActiveAt.compareTo(a.lastActiveAt));
    return candidates.first;
  }

  @visibleForTesting
  void configureForTesting({
    SharedPreferences? prefs,
    SecretStore? secretStore,
    AccountSessionStore? sessionStore,
    CookieJarService? cookieJar,
    CsrfTokenService? csrfService,
    UserApiKeyService? userApiKeyService,
    CredentialStoreService? credentialStore,
  }) {
    _persistDebounce?.cancel();
    _persistDebounce = null;
    _prefs = prefs;
    final resolvedSecretStore = secretStore ?? SystemSecretStore.instance;
    _sessionStore =
        sessionStore ?? AccountSessionStore(secretStore: resolvedSecretStore);
    _cookieJar = cookieJar ?? CookieJarService();
    _csrfService = csrfService ?? CsrfTokenService();
    _userApiKeyService = userApiKeyService ?? UserApiKeyService();
    _credentialStore = credentialStore ?? CredentialStoreService();
    // ignore: invalid_use_of_visible_for_testing_member
    _csrfService.setSecretStoreForTesting(resolvedSecretStore);
    // ignore: invalid_use_of_visible_for_testing_member
    _userApiKeyService.setSecretStoreForTesting(resolvedSecretStore);
    // ignore: invalid_use_of_visible_for_testing_member
    _credentialStore.setSecretStoreForTesting(resolvedSecretStore);
    _accounts = const <StoredAccount>[];
    _activeAccountKey = null;
    _stagedAddContext = null;
    _isTransitioning = false;
    _syncInitialized = false;
  }

  AccountSessionStore get sessionStore => _sessionStore;

  /// 在专属互斥锁内串行执行账号生命周期变更。
  Future<T> runExclusively<T>(Future<T> Function() action) {
    return _mutex.synchronized(action);
  }

  void setTransitioning(bool value) {
    if (_isTransitioning == value) return;
    _isTransitioning = value;
    notifyListeners();
  }

  /// 首帧前同步初始化：仅读取 `SharedPreferences`，不触发钥匙串 I/O。
  void initializeSync(SharedPreferences prefs) {
    _prefs = prefs;
    final rawRegistry = prefs.getString(registryPrefsKey);
    final loaded = <StoredAccount>[];
    if (rawRegistry != null && rawRegistry.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawRegistry);
        if (decoded is List) {
          for (final entry in decoded) {
            if (entry is Map<String, dynamic>) {
              final account = StoredAccount.fromJson(entry);
              if (account.username.isNotEmpty) loaded.add(account);
            } else if (entry is Map) {
              final account = StoredAccount.fromJson(
                Map<String, dynamic>.from(entry),
              );
              if (account.username.isNotEmpty) loaded.add(account);
            }
          }
        }
      } catch (e) {
        debugPrint('[AccountManager] 解析账号注册表失败: $e');
      }
    }

    _accounts = _deduplicateAccounts(loaded);
    final savedActive = prefs.getString(activeAccountPrefsKey);
    if (savedActive != null &&
        savedActive.isNotEmpty &&
        _accounts.any((a) => a.accountKey == savedActive)) {
      _activeAccountKey = savedActive;
    } else {
      _activeAccountKey = null;
    }

    _bindServiceScopes(
      _activeAccountKey,
      isAdding: false,
      allowLegacyFallback: _accounts.length <= 1,
    );
    _syncInitialized = true;
  }

  Future<SharedPreferences> _ensurePrefs() async {
    final existing = _prefs;
    if (existing != null) return existing;
    final prefs = await SharedPreferences.getInstance();
    if (!_syncInitialized) {
      initializeSync(prefs);
    } else {
      _prefs = prefs;
    }
    return prefs;
  }

  void _bindServiceScopes(
    String? accountKey, {
    required bool isAdding,
    String? restoredCsrfToken,
    bool allowLegacyFallback = false,
    bool updateCsrfMemory = false,
  }) {
    if (updateCsrfMemory) {
      _csrfService.bindAccountScope(
        accountKey,
        restoredToken: restoredCsrfToken,
        allowLegacyFallback: allowLegacyFallback,
      );
    }
    _userApiKeyService.bindAccountScope(
      accountKey,
      allowLegacyFallback: allowLegacyFallback,
    );
    _credentialStore.bindAccountScope(
      accountKey,
      isAddingAccount: isAdding,
      allowLegacyFallback: allowLegacyFallback,
    );
  }

  /// 启动后异步检查老版本单账号平滑升级迁移，并将当前活跃会话同步落盘到 [AccountSessionStore]。
  Future<void> ensureMigratedAndSynced({String? fallbackUsername}) async {
    await runExclusively(() async {
      final prefs = await _ensurePrefs();
      final liveTToken = await _cookieJar.getTToken();
      final hasLiveSession = liveTToken != null && liveTToken.isNotEmpty;

      if (_accounts.isEmpty && hasLiveSession) {
        final cachedUser = _tryReadCachedUser(prefs);
        final resolvedUsername =
            cachedUser?.username ??
            prefs.getString('current_user_cache_username')?.trim() ??
            fallbackUsername?.trim();
        if (resolvedUsername != null && resolvedUsername.isNotEmpty) {
          final migrated = cachedUser != null
              ? StoredAccount.fromUser(cachedUser)
              : StoredAccount(
                  accountKey: StoredAccount.resolveKey(
                    username: resolvedUsername,
                  ),
                  username: resolvedUsername,
                  lastActiveAt: DateTime.now(),
                );
          _accounts = <StoredAccount>[migrated];
          _activeAccountKey = migrated.accountKey;
          await _persistRegistry(prefs);
          _bindServiceScopes(
            migrated.accountKey,
            isAdding: false,
            allowLegacyFallback: true,
          );
          await _snapshotActivePrefsToSlot(prefs, migrated.accountKey);
          await _persistLiveCookiesToAccount(migrated.accountKey);
          notifyListeners();
          return;
        }
      }

      final currentActive = activeAccount;
      if (currentActive != null && hasLiveSession && _stagedAddContext == null) {
        await _persistLiveCookiesToAccount(currentActive.accountKey);
      }
    });
  }

  User? _tryReadCachedUser(SharedPreferences prefs) {
    final raw = prefs.getString('current_user_cache');
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        final user = User.fromCacheJson(decoded);
        if (user.username.isNotEmpty) return user;
      }
    } catch (_) {}
    return null;
  }

  /// 登录刚完成、尚未拉取全量 `/u/:username.json` 时，用已知用户名或预加载 `currentUser` 先行登记活跃账号。
  Future<StoredAccount> registerLoginSession({
    required String username,
    Map<String, dynamic>? preloadedCurrentUser,
  }) async {
    return runExclusively(() async {
      final prefs = await _ensurePrefs();
      final trimmed = username.trim();
      User? preloadedUser;
      if (preloadedCurrentUser != null) {
        try {
          final parsed = User.fromJson(preloadedCurrentUser);
          if (parsed.username.isNotEmpty) {
            preloadedUser = parsed;
          }
        } catch (_) {}
      }

      // 若此前处于「添加账号」暂存态，登录成功即正式提交新账号，丢弃回滚暂存点（原账号快照早已安全落盘）。
      _stagedAddContext = null;

      final StoredAccount target;
      if (preloadedUser != null) {
        target = await _upsertUserUnlocked(
          prefs,
          preloadedUser,
          makeActive: true,
        );
      } else {
        final existing = findMatching(username: trimmed);
        final now = DateTime.now();
        if (existing != null) {
          target = existing.copyWith(
            username: trimmed.isNotEmpty ? trimmed : existing.username,
            lastActiveAt: now,
            sessionExpired: false,
            clearExpiredReason: true,
          );
          _accounts = [
            target,
            for (final a in _accounts)
              if (a.accountKey != existing.accountKey) a,
          ];
        } else {
          target = StoredAccount(
            accountKey: StoredAccount.resolveKey(username: trimmed),
            username: trimmed,
            lastActiveAt: now,
          );
          _accounts = [target, ..._accounts];
        }
        _activeAccountKey = target.accountKey;
        await _persistRegistry(prefs);
      }

      _bindServiceScopes(
        target.accountKey,
        isAdding: false,
        allowLegacyFallback: _accounts.length <= 1,
      );
      await _userApiKeyService.adoptDeviceStagedKeyToAccount(target.accountKey);
      await _persistLiveCookiesToAccount(target.accountKey);
      await _snapshotActivePrefsToSlot(prefs, target.accountKey);
      notifyListeners();
      return target;
    });
  }

  /// 收到最新 [User] 资料时刷新账号元数据，并在首次获知 `user.id` 时自动将临时 `uname:*` 升级为 `uid:*`。
  Future<StoredAccount> syncFromUser(
    User user, {
    bool makeActiveIfUnset = true,
    bool persistLiveCookies = true,
  }) async {
    return runExclusively(() async {
      if (_stagedAddContext != null) {
        // 添加账号暂存窗口内且尚未完成新登录收口前，忽略旧请求晚到的资料回写
        final existing = findMatching(userId: user.id, username: user.username);
        if (existing != null) return existing;
      }
      final prefs = await _ensurePrefs();
      final shouldActivate =
          _activeAccountKey == null
              ? makeActiveIfUnset
              : (activeAccount?.matchesIdentity(
                      userId: user.id,
                      username: user.username,
                    ) ??
                    makeActiveIfUnset);
      final updated = await _upsertUserUnlocked(
        prefs,
        user,
        makeActive: shouldActivate,
      );
      if (_activeAccountKey == updated.accountKey) {
        _bindServiceScopes(
          updated.accountKey,
          isAdding: false,
          allowLegacyFallback: _accounts.length <= 1,
        );
        if (persistLiveCookies) {
          await _persistLiveCookiesToAccount(updated.accountKey);
        }
        await _snapshotActivePrefsToSlot(prefs, updated.accountKey);
      }
      notifyListeners();
      return updated;
    });
  }

  Future<StoredAccount> _upsertUserUnlocked(
    SharedPreferences prefs,
    User user, {
    required bool makeActive,
  }) async {
    final matches = _accounts
        .where(
          (a) => a.matchesIdentity(userId: user.id, username: user.username),
        )
        .toList();
    final now = DateTime.now();

    StoredAccount merged;
    if (matches.isEmpty) {
      merged = StoredAccount.fromUser(user, lastActiveAt: now);
    } else {
      merged = matches.first.mergeUser(
        user,
        lastActiveAt: makeActive ? now : matches.first.lastActiveAt,
        clearExpired: makeActive ? true : false,
      );
    }

    final matchedKeys = {for (final m in matches) m.accountKey};
    for (final oldKey in matchedKeys) {
      if (oldKey != merged.accountKey) {
        await _migrateAccountKeyUnlocked(
          prefs,
          fromKey: oldKey,
          toKey: merged.accountKey,
        );
      }
    }

    final remaining = _accounts
        .where(
          (a) =>
              !matchedKeys.contains(a.accountKey) &&
              a.accountKey != merged.accountKey,
        )
        .toList();

    if (makeActive) {
      _accounts = [merged, ...remaining];
      _activeAccountKey = merged.accountKey;
    } else {
      final insertIndex = matches.isEmpty
          ? _accounts.length
          : _accounts.indexWhere((a) => matchedKeys.contains(a.accountKey));
      final updatedList = [...remaining];
      final clamped = insertIndex < 0
          ? updatedList.length
          : (insertIndex > updatedList.length
                ? updatedList.length
                : insertIndex);
      updatedList.insert(clamped, merged);
      _accounts = updatedList;
      if (matchedKeys.contains(_activeAccountKey)) {
        _activeAccountKey = merged.accountKey;
      }
    }

    await _persistRegistry(prefs);
    return merged;
  }

  Future<void> _migrateAccountKeyUnlocked(
    SharedPreferences prefs, {
    required String fromKey,
    required String toKey,
  }) async {
    if (fromKey == toKey) return;
    await _sessionStore.migrateScope(
      fromAccountKey: fromKey,
      toAccountKey: toKey,
    );
    await _csrfService.migrateAccountScope(
      fromAccountId: fromKey,
      toAccountId: toKey,
    );
    await _userApiKeyService.migrateAccountScope(
      fromAccountId: fromKey,
      toAccountId: toKey,
    );
    await _credentialStore.migrateAccountScope(
      fromAccountId: fromKey,
      toAccountId: toKey,
    );
    await _migratePrefSlots(prefs, fromKey: fromKey, toKey: toKey);
  }

  /// 运行期 `_t` 轮换或 WebView 同步新 Cookie 后，防抖写回当前活跃账号的加密快照。
  void schedulePersistActiveSession() {
    if (_isTransitioning || _stagedAddContext != null) return;
    final key = _activeAccountKey;
    if (key == null || key.isEmpty) return;
    _persistDebounce?.cancel();
    _persistDebounce = Timer(const Duration(milliseconds: 250), () {
      unawaited(persistActiveSessionNow());
    });
  }

  /// 立即将当前运行态 CookieJar 与 CSRF Token 持久化到活跃账号快照。
  Future<void> persistActiveSessionNow() async {
    if (_isTransitioning || _stagedAddContext != null) return;
    final key = _activeAccountKey;
    if (key == null || key.isEmpty) return;
    await _persistLiveCookiesToAccount(key);
    final prefs = await _ensurePrefs();
    await _snapshotActivePrefsToSlot(prefs, key);
  }

  Future<List<CanonicalCookie>> _persistLiveCookiesToAccount(
    String accountKey,
  ) async {
    final cookies = await _cookieJar.exportAccountCookies();
    final hasLiveAuth = cookies.any(
      (c) => c.name == '_t' && c.value.isNotEmpty && !c.isExpired,
    );
    if (!hasLiveAuth) {
      // 当前活跃 Jar 已无有效 _t 时，避免用空快照覆盖已有有效会话（被动失效由 markAccountExpired 显式处理）。
      final existing = await _sessionStore.readSession(accountKey);
      if (existing.hasAuthSession) return existing.cookies;
    }
    await _sessionStore.writeSession(
      accountKey,
      cookies: cookies,
      csrfToken: _csrfService.csrfToken,
    );
    return cookies;
  }

  /// 保存当前活跃账号的会话与偏好槽位，随后切换到干净的「添加账号」上下文（保留设备级 `cf_clearance`）。
  /// 若传入 [reloginAccountKey]，则允许登录页读取该已保存账号的历史凭证以便快速重新登录。
  Future<void> prepareCleanContextForAddAccount({
    String? reloginAccountKey,
    bool clearWebView = true,
  }) async {
    final prefs = await _ensurePrefs();
    _persistDebounce?.cancel();
    _persistDebounce = null;

    if (_stagedAddContext == null) {
      final current = activeAccount;
      AccountSessionSnapshot previousSnapshot = const AccountSessionSnapshot();
      if (current != null) {
        final liveCookies = await _cookieJar.exportAccountCookies();
        final liveCsrf = _csrfService.csrfToken;
        if (liveCookies.isNotEmpty || (liveCsrf != null && liveCsrf.isNotEmpty)) {
          await Future.wait<void>([
            _sessionStore.writeSession(
              current.accountKey,
              cookies: liveCookies,
              csrfToken: liveCsrf,
            ),
            _snapshotActivePrefsToSlot(prefs, current.accountKey),
          ]);
          previousSnapshot = AccountSessionSnapshot(
            cookies: liveCookies,
            csrfToken: liveCsrf,
          );
        } else {
          final results = await Future.wait<Object?>([
            _sessionStore.readSession(current.accountKey),
            _snapshotActivePrefsToSlot(prefs, current.accountKey),
          ]);
          previousSnapshot = results[0]! as AccountSessionSnapshot;
        }
      }
      _stagedAddContext = _StagedAccountContext(
        previousAccount: current,
        previousSession: previousSnapshot,
      );
    }

    final extraHosts =
        _stagedAddContext?.previousSession.knownHosts ?? const <String>{};
    await Future.wait<void>([
      _cookieJar.switchAccountCookies(
        const [],
        extraHosts: extraHosts,
        clearWebView: clearWebView,
      ),
      _clearActivePrefs(prefs),
      _userApiKeyService.clearPendingNonce(),
    ]);
    final isReloginTarget =
        reloginAccountKey != null && reloginAccountKey.isNotEmpty;
    _bindServiceScopes(
      isReloginTarget ? reloginAccountKey : null,
      isAdding: !isReloginTarget,
      restoredCsrfToken: null,
      allowLegacyFallback: isReloginTarget && _accounts.length <= 1,
      updateCsrfMemory: true,
    );
    notifyListeners();
  }

  /// 取消或放弃「添加账号」流程时，无损恢复原活跃账号的 Cookie、CSRF、安全作用域与偏好槽位。
  /// 返回恢复后的原活跃账号（若原本就是未登录态则返回 `null`）。
  Future<StoredAccount?> restoreStagedAccountAfterCancel({
    bool clearWebView = true,
  }) async {
    final staged = _stagedAddContext;
    if (staged == null) return activeAccount;

    final prefs = await _ensurePrefs();
    _stagedAddContext = null;

    final prevAccount = staged.previousAccount;
    if (prevAccount == null) {
      _activeAccountKey = null;
      await Future.wait<void>([
        _userApiKeyService.clearPendingNonce(),
        _cookieJar.switchAccountCookies(
          const [],
          clearWebView: clearWebView,
        ),
        _clearActivePrefs(prefs),
        _persistRegistry(prefs),
      ]);
      _bindServiceScopes(
        null,
        isAdding: false,
        restoredCsrfToken: null,
        allowLegacyFallback: false,
        updateCsrfMemory: true,
      );
      notifyListeners();
      return null;
    }

    _activeAccountKey = prevAccount.accountKey;
    await Future.wait<void>([
      _userApiKeyService.clearPendingNonce(),
      _cookieJar.switchAccountCookies(
        staged.previousSession.cookies,
        extraHosts: staged.previousSession.knownHosts,
        clearWebView: clearWebView,
      ),
      _restoreAccountPrefsFromSlot(prefs, prevAccount.accountKey),
      _persistRegistry(prefs),
    ]);
    _bindServiceScopes(
      prevAccount.accountKey,
      isAdding: false,
      restoredCsrfToken: staged.previousSession.csrfToken,
      allowLegacyFallback: _accounts.length <= 1,
      updateCsrfMemory: true,
    );
    notifyListeners();
    return prevAccount;
  }

  /// 将底层 CookieJar、CSRF、安全存储作用域与按账号偏好槽位原子切换到目标账号。
  /// 返回目标账号的 [AccountSessionSnapshot]。
  Future<AccountSessionSnapshot> activateStoredAccountStorage(
    String targetAccountKey, {
    bool clearWebView = true,
    bool awaitWebViewCleanup = true,
  }) async {
    final prefs = await _ensurePrefs();
    _persistDebounce?.cancel();
    _persistDebounce = null;
    _stagedAddContext = null;

    final target = findByKey(targetAccountKey);
    if (target == null) {
      throw StateError('目标账号不存在: $targetAccountKey');
    }

    Set<String> outgoingHosts = const <String>{};
    final outgoing = activeAccount;
    final AccountSessionSnapshot incomingSession;
    if (outgoing != null && outgoing.accountKey != targetAccountKey) {
      final outgoingCookiesFuture = _persistLiveCookiesToAccount(
        outgoing.accountKey,
      );
      final incomingFuture = _sessionStore.readSession(targetAccountKey);
      final results = await Future.wait<Object?>([
        outgoingCookiesFuture,
        incomingFuture,
        _snapshotActivePrefsToSlot(prefs, outgoing.accountKey),
      ]);
      final outgoingCookies = results[0]! as List<CanonicalCookie>;
      incomingSession = results[1]! as AccountSessionSnapshot;
      outgoingHosts = {
        for (final cookie in outgoingCookies)
          if (cookie.normalizedDomain != null &&
              cookie.normalizedDomain!.isNotEmpty)
            cookie.normalizedDomain!,
      };
    } else {
      incomingSession = await _sessionStore.readSession(targetAccountKey);
    }

    final updatedTarget = target.copyWith(lastActiveAt: DateTime.now());
    _accounts = [
      updatedTarget,
      for (final a in _accounts)
        if (a.accountKey != targetAccountKey) a,
    ];
    _activeAccountKey = targetAccountKey;

    await Future.wait<void>([
      _cookieJar.switchAccountCookies(
        incomingSession.cookies,
        extraHosts: {...outgoingHosts, ...incomingSession.knownHosts},
        clearWebView: clearWebView,
        awaitWebViewCleanup: awaitWebViewCleanup,
      ),
      // _restoreAccountPrefsFromSlot 会对目标槽位缺失的键执行移除，无需先额外清空一遍
      _restoreAccountPrefsFromSlot(prefs, targetAccountKey),
      _persistRegistry(prefs),
    ]);

    _bindServiceScopes(
      targetAccountKey,
      isAdding: false,
      restoredCsrfToken: incomingSession.csrfToken,
      allowLegacyFallback: _accounts.length <= 1,
      updateCsrfMemory: true,
    );
    notifyListeners();
    return incomingSession;
  }

  /// 被动登录失效时：仅将当前活跃账号标记为「已过期」，清理当前运行态会话（保留 `cf_clearance`），绝不触碰其他账号。
  Future<StoredAccount?> deactivateActiveAccountOnExpiry({
    String? reason,
    bool clearWebView = true,
  }) async {
    final prefs = await _ensurePrefs();
    _persistDebounce?.cancel();
    _persistDebounce = null;

    final current = activeAccount;
    Set<String> currentHosts = const <String>{};
    StoredAccount? updated;

    if (current != null) {
      await _snapshotActivePrefsToSlot(prefs, current.accountKey);
      try {
        final snap = await _sessionStore.readSession(current.accountKey);
        currentHosts = snap.knownHosts;
      } catch (_) {}
      await _sessionStore.clearAuthCookies(
        current.accountKey,
        authCookieNames: CookieJarService.authCookieNames,
      );
      await _csrfService.deleteAccountScope(current.accountKey);

      updated = current.copyWith(
        sessionExpired: true,
        expiredReason: reason,
      );
      _accounts = [
        for (final a in _accounts)
          if (a.accountKey == current.accountKey) updated else a,
      ];
    }

    _activeAccountKey = null;
    await _clearActivePrefs(prefs);
    await _cookieJar.switchAccountCookies(
      const [],
      extraHosts: currentHosts,
      clearWebView: clearWebView,
    );
    _bindServiceScopes(
      null,
      isAdding: false,
      restoredCsrfToken: null,
      allowLegacyFallback: false,
      updateCsrfMemory: true,
    );
    await _persistRegistry(prefs);
    notifyListeners();
    return updated;
  }

  /// 仅将指定账号（默认当前活跃账号）标记为「会话已过期」并清除其失效认证令牌，绝不触碰其他保存账号。
  Future<StoredAccount?> markAccountSessionExpired({
    String? accountKey,
    String? reason,
  }) async {
    return runExclusively(() async {
      final prefs = await _ensurePrefs();
      final targetKey = accountKey ?? _activeAccountKey;
      if (targetKey == null || targetKey.isEmpty) return null;
      final target = findByKey(targetKey);
      if (target == null) return null;

      await _sessionStore.clearAuthCookies(
        targetKey,
        authCookieNames: CookieJarService.authCookieNames,
      );
      await _csrfService.deleteAccountScope(targetKey);

      final updated = target.copyWith(
        sessionExpired: true,
        expiredReason: reason,
      );
      _accounts = [
        for (final a in _accounts)
          if (a.accountKey == targetKey) updated else a,
      ];
      await _persistRegistry(prefs);
      notifyListeners();
      return updated;
    });
  }

  /// 彻底移除单个已保存账号及其专属安全存储、偏好槽位、Hive Box 与本地草稿（不影响其他账号）。
  Future<void> purgeRemovedAccountStorage(
    String accountKey, {
    bool clearActiveRuntimeIfCurrent = true,
    bool clearWebView = true,
  }) async {
    final prefs = await _ensurePrefs();
    _persistDebounce?.cancel();
    _persistDebounce = null;

    final removed = findByKey(accountKey);
    final wasActive = _activeAccountKey == accountKey;

    Set<String> removedHosts = const <String>{};
    try {
      final snap = await _sessionStore.readSession(accountKey);
      removedHosts = snap.knownHosts;
    } catch (_) {}

    await _sessionStore.deleteSession(accountKey);
    await _csrfService.deleteAccountScope(accountKey);
    await _userApiKeyService.deleteAccountScope(accountKey);
    await _credentialStore.deleteAccountScope(accountKey);

    if (removed != null) {
      await _deleteAccountPrefSlots(prefs, removed);
      // 若列表中没有同名账号残留，清理该 username 关联的账号级 Hive Box 与本地草稿
      final otherSameUsername = _accounts.any(
        (a) =>
            a.accountKey != accountKey &&
            a.username.toLowerCase() == removed.username.toLowerCase(),
      );
      if (!otherSameUsername && removed.username.isNotEmpty) {
        try {
          await AppDatabase.deleteBoxesForAccount(removed.username);
        } catch (e) {
          debugPrint('[AccountManager] 清理账号 Hive Box 失败(忽略): $e');
        }
        try {
          await LocalDraftStore().clearAccount(removed.username);
        } catch (e) {
          debugPrint('[AccountManager] 清理账号本地草稿失败(忽略): $e');
        }
      }
    }

    _accounts = _accounts
        .where((a) => a.accountKey != accountKey)
        .toList(growable: false);

    if (wasActive && clearActiveRuntimeIfCurrent) {
      _activeAccountKey = null;
      await _clearActivePrefs(prefs);
      await _cookieJar.switchAccountCookies(
        const [],
        extraHosts: removedHosts,
        clearWebView: clearWebView,
      );
      _bindServiceScopes(
        null,
        isAdding: false,
        restoredCsrfToken: null,
        allowLegacyFallback: false,
        updateCsrfMemory: true,
      );
    }

    await _persistRegistry(prefs);
    notifyListeners();
  }

  List<StoredAccount> _deduplicateAccounts(List<StoredAccount> input) {
    final result = <StoredAccount>[];
    for (final candidate in input) {
      final idx = result.indexWhere(
        (existing) => existing.matchesIdentity(
          userId: candidate.userId,
          username: candidate.username,
        ),
      );
      if (idx == -1) {
        result.add(candidate);
      } else {
        final existing = result[idx];
        final preferCandidate =
            (existing.userId == null && candidate.userId != null) ||
            candidate.lastActiveAt.isAfter(existing.lastActiveAt);
        if (preferCandidate) {
          result[idx] = candidate.copyWith(
            userId: candidate.userId ?? existing.userId,
            accountKey: StoredAccount.resolveKey(
              userId: candidate.userId ?? existing.userId,
              username: candidate.username,
            ),
            avatarTemplate: candidate.avatarTemplate ?? existing.avatarTemplate,
            name: candidate.name ?? existing.name,
          );
        }
      }
    }
    return result;
  }

  Future<void> _persistRegistry(SharedPreferences prefs) async {
    final encoded = jsonEncode(_accounts.map((a) => a.toJson()).toList());
    final tasks = <Future<bool>>[];
    if (prefs.getString(registryPrefsKey) != encoded) {
      tasks.add(prefs.setString(registryPrefsKey, encoded));
    }
    final activeKey = _activeAccountKey;
    if (activeKey != null && activeKey.isNotEmpty) {
      if (prefs.getString(activeAccountPrefsKey) != activeKey) {
        tasks.add(prefs.setString(activeAccountPrefsKey, activeKey));
      }
    } else if (prefs.containsKey(activeAccountPrefsKey)) {
      tasks.add(prefs.remove(activeAccountPrefsKey));
    }
    if (tasks.isNotEmpty) {
      await Future.wait(tasks);
    }
  }

  static String _slotKey(String accountKey, String baseKey) =>
      '$_prefSlotPrefix:$accountKey:$baseKey';

  Future<void> _snapshotActivePrefsToSlot(
    SharedPreferences prefs,
    String accountKey,
  ) async {
    final tasks = <Future<bool>>[];
    for (final key in _scopedBoolPrefKeys) {
      final slot = _slotKey(accountKey, key);
      final val = prefs.containsKey(key) ? prefs.getBool(key) : null;
      if (val != null) {
        if (!prefs.containsKey(slot) || prefs.getBool(slot) != val) {
          tasks.add(prefs.setBool(slot, val));
        }
      } else if (prefs.containsKey(slot)) {
        tasks.add(prefs.remove(slot));
      }
    }
    for (final key in _scopedStringPrefKeys) {
      final slot = _slotKey(accountKey, key);
      final val = prefs.getString(key);
      if (val != null) {
        if (prefs.getString(slot) != val) {
          tasks.add(prefs.setString(slot, val));
        }
      } else if (prefs.containsKey(slot)) {
        tasks.add(prefs.remove(slot));
      }
    }
    if (tasks.isNotEmpty) {
      await Future.wait(tasks);
    }
  }

  Future<void> _clearActivePrefs(SharedPreferences prefs) async {
    final tasks = <Future<bool>>[
      for (final key in _scopedBoolPrefKeys)
        if (prefs.containsKey(key)) prefs.remove(key),
      for (final key in _scopedStringPrefKeys)
        if (prefs.containsKey(key)) prefs.remove(key),
    ];
    if (tasks.isNotEmpty) {
      await Future.wait(tasks);
    }
  }

  Future<void> _restoreAccountPrefsFromSlot(
    SharedPreferences prefs,
    String accountKey,
  ) async {
    final tasks = <Future<bool>>[];
    for (final key in _scopedBoolPrefKeys) {
      final slot = _slotKey(accountKey, key);
      final val = prefs.containsKey(slot) ? prefs.getBool(slot) : null;
      if (val != null) {
        if (!prefs.containsKey(key) || prefs.getBool(key) != val) {
          tasks.add(prefs.setBool(key, val));
        }
      } else if (prefs.containsKey(key)) {
        tasks.add(prefs.remove(key));
      }
    }
    for (final key in _scopedStringPrefKeys) {
      final slot = _slotKey(accountKey, key);
      final val = prefs.getString(slot);
      if (val != null) {
        if (prefs.getString(key) != val) {
          tasks.add(prefs.setString(key, val));
        }
      } else if (prefs.containsKey(key)) {
        tasks.add(prefs.remove(key));
      }
    }
    if (tasks.isNotEmpty) {
      await Future.wait(tasks);
    }
  }

  Future<void> _migratePrefSlots(
    SharedPreferences prefs, {
    required String fromKey,
    required String toKey,
  }) async {
    for (final key in _scopedBoolPrefKeys) {
      final fromSlot = _slotKey(fromKey, key);
      final toSlot = _slotKey(toKey, key);
      if (prefs.containsKey(fromSlot)) {
        final val = prefs.getBool(fromSlot);
        if (val != null && !prefs.containsKey(toSlot)) {
          await prefs.setBool(toSlot, val);
        }
        await prefs.remove(fromSlot);
      }
    }
    for (final key in _scopedStringPrefKeys) {
      final fromSlot = _slotKey(fromKey, key);
      final toSlot = _slotKey(toKey, key);
      final val = prefs.getString(fromSlot);
      if (val != null && !prefs.containsKey(toSlot)) {
        await prefs.setString(toSlot, val);
      }
      await prefs.remove(fromSlot);
    }
  }

  Future<void> _deleteAccountPrefSlots(
    SharedPreferences prefs,
    StoredAccount account,
  ) async {
    for (final key in _scopedBoolPrefKeys) {
      await prefs.remove(_slotKey(account.accountKey, key));
    }
    for (final key in _scopedStringPrefKeys) {
      await prefs.remove(_slotKey(account.accountKey, key));
    }
    if (account.username.isNotEmpty) {
      await prefs.remove('ldc.payment.biometric.${account.username}');
    }
  }
}
