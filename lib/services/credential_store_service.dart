import 'package:flutter/foundation.dart';

import '../models/stored_account.dart';
import 'storage/secret_store.dart';
import 'storage/system_secret_store.dart';

/// 登录凭证安全存储服务（单例，基于 [SecretStore] + [SecretScope] 按账号隔离）。
///
/// - 添加新账号模式下默认不预填当前已登录账号的密码，避免误用旧账号凭证；
/// - 针对某个已保存（或已过期）账号重新登录时，精确读取该账号作用域下的保存凭证；
/// - 首次读取老版本升级账号时通过 `legacyKeys` 自动无缝迁移历史单账号凭证。
class CredentialStoreService {
  CredentialStoreService._();
  static final CredentialStoreService _instance = CredentialStoreService._();
  factory CredentialStoreService() => _instance;

  static const String namespace = 'login_credential';
  static const _legacyKeyUsername = 'login_credential_username';
  static const _legacyKeyPassword = 'login_credential_password';

  SecretStore _secretStore = SystemSecretStore.instance;
  String? _activeAccountId;
  bool _isAddingAccount = false;
  bool _allowLegacyFallback = true;

  @visibleForTesting
  void setSecretStoreForTesting(SecretStore? store) {
    _secretStore = store ?? SystemSecretStore.instance;
  }

  static SecretScope scopeForAccount(String accountId) =>
      SecretScope(namespace: namespace, accountId: accountId);

  void bindAccountScope(
    String? accountId, {
    bool isAddingAccount = false,
    bool allowLegacyFallback = false,
  }) {
    _activeAccountId = (accountId != null && accountId.isNotEmpty)
        ? accountId
        : null;
    _isAddingAccount = isAddingAccount;
    _allowLegacyFallback = allowLegacyFallback;
  }

  SecretKey _usernameKey(String? accountId, {bool allowLegacy = false}) =>
      SecretKey(
        namespace: namespace,
        name: 'username',
        accountId: accountId,
        fallbackPolicy: SecretFallbackPolicy.memoryOnly,
        legacyKeys: allowLegacy ? const [_legacyKeyUsername] : const [],
      );

  SecretKey _passwordKey(String? accountId, {bool allowLegacy = false}) =>
      SecretKey(
        namespace: namespace,
        name: 'password',
        accountId: accountId,
        fallbackPolicy: SecretFallbackPolicy.memoryOnly,
        legacyKeys: allowLegacy ? const [_legacyKeyPassword] : const [],
      );

  /// 保存凭证（未显式传入 [accountId] 时，若正处于添加账号态则先按用户名临时作用域保存，登录收口升级 uid 时自动迁移）。
  Future<void> save(
    String username,
    String password, {
    String? accountId,
  }) async {
    final trimmedUser = username.trim();
    final targetId =
        accountId ??
        (_isAddingAccount
            ? (trimmedUser.isNotEmpty
                  ? StoredAccount.keyForUsername(trimmedUser)
                  : null)
            : (_activeAccountId ??
                  (trimmedUser.isNotEmpty
                      ? StoredAccount.keyForUsername(trimmedUser)
                      : null)));
    await _secretStore.write(_usernameKey(targetId), trimmedUser);
    await _secretStore.write(_passwordKey(targetId), password);
  }

  /// 读取凭证（处于添加新账号态且未指定目标 [accountId] 时返回空，避免带入原账号凭证）。
  Future<({String? username, String? password})> load({
    String? accountId,
  }) async {
    if (accountId == null && _isAddingAccount) {
      return (username: null, password: null);
    }
    final targetId = accountId ?? _activeAccountId;
    final allowLegacy = accountId == null && _allowLegacyFallback;
    final username = await _secretStore.read(
      _usernameKey(targetId, allowLegacy: allowLegacy),
    );
    final password = await _secretStore.read(
      _passwordKey(targetId, allowLegacy: allowLegacy),
    );
    return (username: username, password: password);
  }

  /// 清除当前或指定账号作用域下的保存凭证。
  Future<void> clear({String? accountId}) async {
    if (accountId == null && _isAddingAccount) return;
    final targetId = accountId ?? _activeAccountId;
    final allowLegacy = accountId == null && _allowLegacyFallback;
    await _secretStore.delete(_usernameKey(targetId, allowLegacy: allowLegacy));
    await _secretStore.delete(_passwordKey(targetId, allowLegacy: allowLegacy));
  }

  Future<void> migrateAccountScope({
    required String fromAccountId,
    required String toAccountId,
  }) async {
    if (fromAccountId == toAccountId) return;
    final creds = await load(accountId: fromAccountId);
    if (creds.username != null &&
        creds.username!.isNotEmpty &&
        creds.password != null &&
        creds.password!.isNotEmpty) {
      await save(creds.username!, creds.password!, accountId: toAccountId);
    }
    await deleteAccountScope(fromAccountId);
    if (_activeAccountId == fromAccountId) {
      _activeAccountId = toAccountId;
    }
  }

  Future<void> deleteAccountScope(String accountId) async {
    await _secretStore.deleteScope(scopeForAccount(accountId));
  }

  /// 是否已保存凭证
  Future<bool> hasCredentials({String? accountId}) async {
    final loaded = await load(accountId: accountId);
    return loaded.username != null &&
        loaded.password != null &&
        loaded.username!.isNotEmpty &&
        loaded.password!.isNotEmpty;
  }
}
