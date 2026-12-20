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
class AccountSessionStore {
  AccountSessionStore({SecretStore? secretStore})
    : _secretStore = secretStore ?? SystemSecretStore.instance;

  static const String namespace = 'account_session';
  static const String _cookiesField = 'cookies_json';
  static const String _csrfField = 'csrf_token';

  final SecretStore _secretStore;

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

  Future<AccountSessionSnapshot> readSession(String accountKey) async {
    final rawCookies = await _secretStore.read(_cookiesKey(accountKey));
    final csrfToken = await _secretStore.read(_csrfKey(accountKey));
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
    return AccountSessionSnapshot(
      cookies: cookies,
      csrfToken: (csrfToken != null && csrfToken.isNotEmpty) ? csrfToken : null,
    );
  }

  Future<void> writeSession(
    String accountKey, {
    required List<CanonicalCookie> cookies,
    String? csrfToken,
  }) async {
    final activeCookies = cookies
        .where((c) => !c.isExpired && c.value.isNotEmpty && c.value != 'del')
        .map((c) => c.toJson())
        .toList(growable: false);
    await _secretStore.write(_cookiesKey(accountKey), jsonEncode(activeCookies));
    if (csrfToken != null && csrfToken.isNotEmpty) {
      await _secretStore.write(_csrfKey(accountKey), csrfToken);
    } else {
      await _secretStore.delete(_csrfKey(accountKey));
    }
  }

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
    await _secretStore.deleteScope(scopeFor(accountKey));
  }
}
