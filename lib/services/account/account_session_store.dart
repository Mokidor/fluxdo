import 'dart:convert';

import 'package:enhanced_cookie_jar/enhanced_cookie_jar.dart';
import 'package:flutter/foundation.dart';

import '../storage/secret_store.dart';
import '../storage/system_secret_store.dart';

/// 单个账号的会话快照（Cookie 集合 + CSRF Token）。
class AccountSessionSnapshot {
  const AccountSessionSnapshot({
    this.cookies = const [],
    this.csrfToken,
  });

  final List<CanonicalCookie> cookies;
  final String? csrfToken;

  bool get hasAuthSession =>
      cookies.any((c) => c.name == '_t' && c.value.isNotEmpty && !c.isExpired);

  String? get tToken {
    for (final cookie in cookies) {
      if (cookie.name == '_t' && cookie.value.isNotEmpty && !cookie.isExpired) {
        return cookie.value;
      }
    }
    return null;
  }

  Set<String> get knownHosts => {
    for (final cookie in cookies)
      if (cookie.normalizedDomain != null &&
          cookie.normalizedDomain!.isNotEmpty)
        cookie.normalizedDomain!,
  };
}

/// 基于 [SecretStore] + [SecretScope] 的按账号加密会话存储。
///
/// 统一将每个账号的会话 Cookie（主站 `_t`、`_forum_session` 及子域 OAuth 会话）
/// 与 CSRF Token 保存在系统安全存储中，不落明文 SharedPreferences。
/// 内置写穿内存缓存与内容指纹脏检查，避免反复切号时重复触发系统钥匙串 IPC。
class AccountSessionStore {
  AccountSessionStore({SecretStore? secretStore})
    : _secretStore = secretStore ?? SystemSecretStore.instance;

  static const String namespace = 'account_session';
  static const String _cookiesField = 'cookies_json';
  static const String _csrfField = 'csrf_token';

  final SecretStore _secretStore;
  final Map<String, AccountSessionSnapshot> _cache = {};
  final Map<String, String> _lastPersistedFingerprint = {};

  static SecretScope scopeFor(String accountKey) =>
      SecretScope(namespace: namespace, accountId: accountKey);

  static SecretKey _cookiesKey(String accountKey) => SecretKey(
    namespace: namespace,
    name: _cookiesField,
    accountId: accountKey,
    fallbackPolicy: SecretFallbackPolicy.memoryOnly,
  );

  static SecretKey _csrfKey(String accountKey) => SecretKey(
    namespace: namespace,
    name: _csrfField,
    accountId: accountKey,
    fallbackPolicy: SecretFallbackPolicy.memoryOnly,
  );

  @visibleForTesting
  void clearMemoryCache() {
    _cache.clear();
    _lastPersistedFingerprint.clear();
  }

  Future<AccountSessionSnapshot> readSession(String accountKey) async {
    final cached = _cache[accountKey];
    if (cached != null) {
      final activeCookies = cached.cookies
          .where((c) => !c.isExpired)
          .toList(growable: false);
      if (activeCookies.length == cached.cookies.length) {
        return cached;
      }
      final pruned = AccountSessionSnapshot(
        cookies: activeCookies,
        csrfToken: cached.csrfToken,
      );
      _cache[accountKey] = pruned;
      return pruned;
    }

    final results = await Future.wait<String?>([
      _secretStore.read(_cookiesKey(accountKey)),
      _secretStore.read(_csrfKey(accountKey)),
    ]);
    final rawCookies = results[0];
    final csrfToken = results[1];
    final cookies = <CanonicalCookie>[];
    if (rawCookies != null && rawCookies.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawCookies);
        if (decoded is List) {
          for (final item in decoded) {
            if (item is Map<String, dynamic>) {
              final cookie = CanonicalCookie.fromJson(item);
              if (!cookie.isExpired) cookies.add(cookie);
            } else if (item is Map) {
              final cookie = CanonicalCookie.fromJson(
                Map<String, dynamic>.from(item),
              );
              if (!cookie.isExpired) cookies.add(cookie);
            }
          }
        }
      } catch (e) {
        debugPrint('[AccountSessionStore] 解析账号会话 Cookie 失败 ($accountKey): $e');
      }
    }
    final normalizedCsrf =
        (csrfToken != null && csrfToken.isNotEmpty) ? csrfToken : null;
    final snapshot = AccountSessionSnapshot(
      cookies: List.unmodifiable(cookies),
      csrfToken: normalizedCsrf,
    );
    _cache[accountKey] = snapshot;
    if (rawCookies != null) {
      _lastPersistedFingerprint[accountKey] =
          _buildFingerprint(rawCookies, normalizedCsrf);
    }
    return snapshot;
  }

  Future<void> writeSession(
    String accountKey, {
    required List<CanonicalCookie> cookies,
    String? csrfToken,
  }) async {
    final activeList = cookies
        .where((c) => !c.isExpired && c.value.isNotEmpty && c.value != 'del')
        .toList(growable: true)
      ..sort((a, b) => a.storageKey.compareTo(b.storageKey));
    final encodedCookies = jsonEncode(
      activeList.map((c) => c.toJson()).toList(growable: false),
    );
    final normalizedCsrf =
        (csrfToken != null && csrfToken.isNotEmpty) ? csrfToken : null;
    final snapshot = AccountSessionSnapshot(
      cookies: List.unmodifiable(activeList),
      csrfToken: normalizedCsrf,
    );
    _cache[accountKey] = snapshot;

    final fingerprint = _buildFingerprint(encodedCookies, normalizedCsrf);
    if (_lastPersistedFingerprint[accountKey] == fingerprint) {
      return;
    }

    await Future.wait<void>([
      _secretStore.write(_cookiesKey(accountKey), encodedCookies),
      if (normalizedCsrf != null)
        _secretStore.write(_csrfKey(accountKey), normalizedCsrf)
      else
        _secretStore.delete(_csrfKey(accountKey)),
    ]);
    _lastPersistedFingerprint[accountKey] = fingerprint;
  }

  static String _buildFingerprint(String encodedCookies, String? csrfToken) =>
      '$encodedCookies\u0000${csrfToken ?? ''}';

  /// 被动失效时仅剔除该账号已失效的主站认证 Cookie（保留子域或其他未失效状态，或清空认证令牌）。
  Future<void> clearAuthCookies(
    String accountKey, {
    required Set<String> authCookieNames,
  }) async {
    final current = await readSession(accountKey);
    final remaining = current.cookies
        .where((c) => !authCookieNames.contains(c.name))
        .toList(growable: false);
    await writeSession(
      accountKey,
      cookies: remaining,
      csrfToken: null,
    );
  }

  /// 将临时 `uname:*` 作用域下的会话平滑迁移到正式 `uid:*` 作用域。
  Future<void> migrateScope({
    required String fromAccountKey,
    required String toAccountKey,
  }) async {
    if (fromAccountKey == toAccountKey) return;
    final snapshot = await readSession(fromAccountKey);
    if (snapshot.cookies.isNotEmpty || snapshot.csrfToken != null) {
      final targetExisting = await readSession(toAccountKey);
      if (!targetExisting.hasAuthSession) {
        await writeSession(
          toAccountKey,
          cookies: snapshot.cookies,
          csrfToken: snapshot.csrfToken,
        );
      }
    }
    await deleteSession(fromAccountKey);
  }

  Future<void> deleteSession(String accountKey) async {
    _cache.remove(accountKey);
    _lastPersistedFingerprint.remove(accountKey);
    await _secretStore.deleteScope(scopeFor(accountKey));
  }
}
