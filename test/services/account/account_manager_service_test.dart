import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:enhanced_cookie_jar/enhanced_cookie_jar.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo/constants.dart';
import 'package:fluxdo/models/user.dart';
import 'package:fluxdo/services/account/account_manager_service.dart';
import 'package:fluxdo/services/account/account_session_store.dart';
import 'package:fluxdo/services/credential_store_service.dart';
import 'package:fluxdo/services/data_management/data_backup_service.dart';
import 'package:fluxdo/services/discourse/discourse_service.dart';
import 'package:fluxdo/services/network/cookie/cookie_full_info.dart';
import 'package:fluxdo/services/network/cookie/cookie_jar_service.dart';
import 'package:fluxdo/services/network/cookie/csrf_token_service.dart';
import 'package:fluxdo/services/network/cookie/raw_cookie_writer.dart';
import 'package:fluxdo/services/storage/secret_store.dart';
import 'package:fluxdo/services/user_api_key_service.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _CountingSecretStore implements SecretStore {
  final InMemorySecretStore _inner = InMemorySecretStore();
  int readCount = 0;
  int writeCount = 0;
  int deleteCount = 0;
  int deleteScopeCount = 0;

  @override
  Future<String?> read(SecretKey key) {
    readCount++;
    return _inner.read(key);
  }

  @override
  Future<void> write(SecretKey key, String value) {
    writeCount++;
    return _inner.write(key, value);
  }

  @override
  Future<void> delete(SecretKey key) {
    deleteCount++;
    return _inner.delete(key);
  }

  @override
  Future<void> deleteScope(SecretScope scope) {
    deleteScopeCount++;
    return _inner.deleteScope(scope);
  }

  @override
  Future<Map<String, String>> readScope(SecretScope scope) =>
      _inner.readScope(scope);

  @override
  Future<SecretStoreAvailability> checkAvailability() =>
      _inner.checkAvailability();
}

class _HeldRawCookieWriter implements RawCookieWriter {
  _HeldRawCookieWriter({this.holdDelete});

  final Completer<void>? holdDelete;
  final List<({String url, String name})> deletedCalls = [];

  @override
  bool get isSupported => true;

  @override
  void invalidateReads() {}

  @override
  Future<void> clearSharedAuthCookieCopies(
    String url,
    Iterable<String> names,
  ) async {}

  @override
  Future<int> nukeAllVariants({
    required String url,
    required String name,
    required List<String?> domainCandidates,
    required List<String> pathCandidates,
  }) async {
    if (holdDelete != null && !holdDelete!.isCompleted) {
      await holdDelete!.future;
    }
    deletedCalls.add((url: url, name: name));
    return 1;
  }

  @override
  Future<List<CookieFullInfo>> getAllCookieInfos(String url) async => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempCookieDir;
  late EnhancedPersistCookieJar testJar;
  late InMemorySecretStore secretStore;
  late SharedPreferences prefs;

  final baseUri = Uri.parse(AppConstants.baseUrl);
  final creditUri = Uri.parse('https://credit.linux.do/');
  final cdkUri = Uri.parse('https://cdk.linux.do/');

  Future<String?> readCookieFromJar(Uri uri, String name) async {
    final list = await testJar.loadForRequest(uri);
    for (final c in list) {
      if (c.name == name) return c.value;
    }
    return null;
  }

  setUp(() async {
    tempCookieDir = await Directory.systemTemp.createTemp('fluxdo_acct_test_');
    testJar = EnhancedPersistCookieJar(
      ignoreExpires: false,
      store: FileCookieStore(tempCookieDir.path),
    );
    CookieJarService().setCookieJarForTesting(testJar);

    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    secretStore = InMemorySecretStore();

    CsrfTokenService().reset();
    AccountManagerService.instance.configureForTesting(
      prefs: prefs,
      secretStore: secretStore,
    );
  });

  tearDown(() async {
    AccountManagerService.instance.configureForTesting();
    CookieJarService().setRawCookieWriterForTesting(null);
    CookieJarService().setCookieJarForTesting(null);
    if (await tempCookieDir.exists()) {
      await tempCookieDir.delete(recursive: true);
    }
  });

  test('老版本已登录单账号升级后自动平滑纳管并分离设备级 cf_clearance', () async {
    final legacyUser = User(
      id: 101,
      username: 'alice',
      name: 'Alice Wonderland',
      avatarTemplate: '/user_avatar/linux.do/alice/{size}/1_2.png',
      trustLevel: 3,
    );
    SharedPreferences.setMockInitialValues({
      'current_user_cache': jsonEncode(legacyUser.toCacheJson()),
      'current_user_cache_username': 'alice',
      'ldc_enabled': true,
      'ldc_user_info': '{"balance":128}',
    });
    prefs = await SharedPreferences.getInstance();
    AccountManagerService.instance.configureForTesting(
      prefs: prefs,
      secretStore: secretStore,
    );

    await testJar.saveFromResponse(baseUri, [
      Cookie('_t', 'alice_legacy_token')..httpOnly = true,
      Cookie('_forum_session', 'alice_forum_sess')..httpOnly = true,
      Cookie('cf_clearance', 'device_cf_clearance_1')..domain = 'linux.do',
    ]);
    await testJar.saveFromResponse(creditUri, [
      Cookie('linux_do_credit_session_id', 'alice_ldc_oauth_1')..httpOnly = true,
    ]);
    CsrfTokenService().setCsrfToken('csrf_legacy_alice');

    AccountManagerService.instance.initializeSync(prefs);
    expect(AccountManagerService.instance.accounts, isEmpty);

    await AccountManagerService.instance.ensureMigratedAndSynced(
      fallbackUsername: 'alice',
    );

    final manager = AccountManagerService.instance;
    expect(manager.accounts, hasLength(1));
    expect(manager.activeAccountKey, 'uid:101');
    expect(manager.activeAccount?.username, 'alice');
    expect(manager.activeAccount?.name, 'Alice Wonderland');
    expect(manager.activeAccount?.trustLevel, 3);
    expect(manager.activeAccount?.sessionExpired, isFalse);

    final snapshot = await manager.sessionStore.readSession('uid:101');
    expect(snapshot.hasAuthSession, isTrue);
    expect(snapshot.csrfToken, 'csrf_legacy_alice');
    expect(
      snapshot.cookies.any(
        (c) => c.name == '_t' && c.value == 'alice_legacy_token',
      ),
      isTrue,
    );
    expect(
      snapshot.cookies.any(
        (c) =>
            c.name == 'linux_do_credit_session_id' &&
            c.value == 'alice_ldc_oauth_1',
      ),
      isTrue,
    );
    // 设备级 cf_clearance 不应混入单账号会话快照
    expect(
      snapshot.cookies.any((c) => c.name == 'cf_clearance'),
      isFalse,
    );
  });

  test('临时 uname 作用域获知 userId 后原地升级为 uid，且重复登录去重刷新', () async {
    final manager = AccountManagerService.instance;

    await testJar.saveFromResponse(baseUri, [
      Cookie('_t', 'bob_token_v1')..httpOnly = true,
    ]);
    CsrfTokenService().setCsrfToken('csrf_bob_v1');

    // 先暂存浏览器授权产生的设备级暂存 API Key，验证登录收口自动归档到该账号
    await secretStore.write(
      const SecretKey(
        namespace: UserApiKeyService.namespace,
        name: 'api_key',
        fallbackPolicy: SecretFallbackPolicy.memoryOnly,
      ),
      'bob_user_api_key_v1',
    );

    final provisional = await manager.registerLoginSession(username: 'Bob');
    expect(provisional.accountKey, 'uname:bob');
    expect(await UserApiKeyService().readApiKey(), 'bob_user_api_key_v1');

    await CredentialStoreService().save('Bob', 'bob_secret_pw');

    // 首次拉取到完整用户资料，原地从 uname:bob 升级为 uid:202
    final upgraded = await manager.syncFromUser(
      User(
        id: 202,
        username: 'bob',
        name: 'Bob Builder',
        trustLevel: 2,
      ),
    );
    expect(upgraded.accountKey, 'uid:202');
    expect(manager.accounts, hasLength(1));
    expect(manager.activeAccountKey, 'uid:202');

    // 旧临时作用域已被清理，新 uid:202 作用域完整承接会话、CSRF、API Key 与密码凭证
    final oldSnapshot = await manager.sessionStore.readSession('uname:bob');
    expect(oldSnapshot.hasAuthSession, isFalse);

    final newSnapshot = await manager.sessionStore.readSession('uid:202');
    expect(newSnapshot.hasAuthSession, isTrue);
    expect(await UserApiKeyService().readApiKey(), 'bob_user_api_key_v1');
    final savedCred = await CredentialStoreService().load();
    expect(savedCred.username, 'Bob');
    expect(savedCred.password, 'bob_secret_pw');

    // 重复登录同一账号（大小写不同）不会产生重复条目，且可清除过期标记
    await manager.markAccountSessionExpired(
      accountKey: 'uid:202',
      reason: 'expired',
    );
    expect(manager.activeAccount?.sessionExpired, isTrue);

    await testJar.saveFromResponse(baseUri, [
      Cookie('_t', 'bob_token_v2')..httpOnly = true,
    ]);
    await manager.registerLoginSession(username: 'BOB');
    expect(manager.accounts, hasLength(1));
    expect(manager.activeAccountKey, 'uid:202');
    expect(manager.activeAccount?.sessionExpired, isFalse);
  });

  test('切换账号隔离主站与子域 OAuth Cookie、回写运行期 _t 轮换、保留 cf_clearance 且不触发服务端登出', () async {
    final manager = AccountManagerService.instance;
    final dio = DiscourseService().dio;
    final capturedRequests = <RequestOptions>[];
    final guardInterceptor = InterceptorsWrapper(
      onRequest: (options, handler) {
        capturedRequests.add(options);
        handler.resolve(Response(requestOptions: options, data: const {}));
      },
    );
    dio.interceptors.insert(0, guardInterceptor);
    addTearDown(() => dio.interceptors.remove(guardInterceptor));

    // 设备级 cf_clearance
    await testJar.saveFromResponse(baseUri, [
      Cookie('cf_clearance', 'shared_cf_token_999')..domain = 'linux.do',
    ]);

    // 登录账号 A（Alice，开启 LDC 并带 credit.linux.do 会话）
    await testJar.saveFromResponse(baseUri, [
      Cookie('_t', 'alice_t_initial')..httpOnly = true,
      Cookie('_forum_session', 'alice_sess_1')..httpOnly = true,
    ]);
    await testJar.saveFromResponse(creditUri, [
      Cookie('linux_do_credit_session_id', 'alice_credit_cookie')
        ..httpOnly = true,
    ]);
    await prefs.setBool('ldc_enabled', true);
    await prefs.setBool('cdk_enabled', false);
    CsrfTokenService().setCsrfToken('csrf_alice');
    await manager.registerLoginSession(
      username: 'alice',
      preloadedCurrentUser: {
        'id': 101,
        'username': 'alice',
        'name': 'Alice',
        'trust_level': 3,
      },
    );

    // 准备添加并登录账号 B（Bob，开启 CDK 并带 cdk.linux.do 会话）
    await DiscourseService().beginAddAccountContext(clearWebView: false);
    await testJar.saveFromResponse(baseUri, [
      Cookie('_t', 'bob_t_initial')..httpOnly = true,
      Cookie('_forum_session', 'bob_sess_1')..httpOnly = true,
    ]);
    await testJar.saveFromResponse(cdkUri, [
      Cookie('linux_do_cdk_session_id', 'bob_cdk_cookie')..httpOnly = true,
    ]);
    await prefs.setBool('ldc_enabled', false);
    await prefs.setBool('cdk_enabled', true);
    CsrfTokenService().setCsrfToken('csrf_bob');
    await manager.registerLoginSession(
      username: 'bob',
      preloadedCurrentUser: {
        'id': 202,
        'username': 'bob',
        'name': 'Bob',
        'trust_level': 2,
      },
    );

    expect(manager.accounts, hasLength(2));
    expect(manager.activeAccountKey, 'uid:202');

    // 模拟 Bob 活跃期间服务端响应触发 _t 轮换
    await testJar.saveFromResponse(baseUri, [
      Cookie('_t', 'bob_t_rotated')..httpOnly = true,
    ]);
    await manager.persistActiveSessionNow();

    capturedRequests.clear();

    // 从 Bob 切回 Alice
    final switchedToAlice = await DiscourseService().switchToAccount(
      'uid:101',
      clearWebView: false,
      refreshPreload: false,
    );
    expect(switchedToAlice, isTrue);
    expect(manager.activeAccountKey, 'uid:101');
    // 切号严禁调用 DELETE /session/*
    expect(
      capturedRequests.where((r) => r.method.toUpperCase() == 'DELETE'),
      isEmpty,
    );

    // 验证 CookieJar 已切换为 Alice，清理了 Bob 的 cdk.linux.do 会话，且保留了设备 cf_clearance
    expect(await readCookieFromJar(baseUri, '_t'), 'alice_t_initial');
    expect(
      await readCookieFromJar(creditUri, 'linux_do_credit_session_id'),
      'alice_credit_cookie',
    );
    expect(
      await readCookieFromJar(cdkUri, 'linux_do_cdk_session_id'),
      isNull,
    );
    expect(
      await readCookieFromJar(baseUri, 'cf_clearance'),
      'shared_cf_token_999',
    );
    expect(prefs.getBool('ldc_enabled'), isTrue);
    expect(prefs.getBool('cdk_enabled'), isFalse);

    // 再从 Alice 切回 Bob，验证 Bob 此前轮换后的 _t 与 CDK 会话完整恢复
    final switchedToBob = await DiscourseService().switchToAccount(
      'uid:202',
      clearWebView: false,
      refreshPreload: false,
    );
    expect(switchedToBob, isTrue);
    expect(await readCookieFromJar(baseUri, '_t'), 'bob_t_rotated');
    expect(
      await readCookieFromJar(cdkUri, 'linux_do_cdk_session_id'),
      'bob_cdk_cookie',
    );
    expect(
      await readCookieFromJar(creditUri, 'linux_do_credit_session_id'),
      isNull,
    );
    expect(
      await readCookieFromJar(baseUri, 'cf_clearance'),
      'shared_cf_token_999',
    );
    expect(prefs.getBool('ldc_enabled'), isFalse);
    expect(prefs.getBool('cdk_enabled'), isTrue);
  });

  test('添加账号中途取消可无损回滚原账号会话、CSRF、偏好槽位与密码凭证', () async {
    final manager = AccountManagerService.instance;

    await testJar.saveFromResponse(baseUri, [
      Cookie('cf_clearance', 'cf_keep_me')..domain = 'linux.do',
      Cookie('_t', 'alice_live_token')..httpOnly = true,
      Cookie('_forum_session', 'alice_live_sess')..httpOnly = true,
    ]);
    await prefs.setBool('ldc_enabled', true);
    CsrfTokenService().setCsrfToken('csrf_alice_live');

    await manager.registerLoginSession(
      username: 'alice',
      preloadedCurrentUser: {
        'id': 101,
        'username': 'alice',
        'trust_level': 3,
      },
    );
    await CredentialStoreService().save('alice', 'alice_pw_123');

    // 进入添加新账号的干净上下文
    await DiscourseService().beginAddAccountContext(clearWebView: false);
    expect(manager.isAddingAccount, isTrue);
    expect(await readCookieFromJar(baseUri, '_t'), isNull);
    expect(await readCookieFromJar(baseUri, 'cf_clearance'), 'cf_keep_me');
    expect(CsrfTokenService().csrfToken, isNull);
    expect(prefs.getBool('ldc_enabled'), isNull);

    // 添加新账号期间读取保存密码应返回空，不泄露原账号密码
    final stagingCred = await CredentialStoreService().load();
    expect(stagingCred.username, isNull);
    expect(stagingCred.password, isNull);

    // 用户取消登录，执行回滚
    final restored = await DiscourseService().rollbackAddAccountContextIfNeeded(
      clearWebView: false,
      refreshPreload: false,
    );
    expect(restored?.accountKey, 'uid:101');
    expect(manager.isAddingAccount, isFalse);
    expect(manager.activeAccountKey, 'uid:101');
    expect(await readCookieFromJar(baseUri, '_t'), 'alice_live_token');
    expect(await readCookieFromJar(baseUri, 'cf_clearance'), 'cf_keep_me');
    expect(CsrfTokenService().csrfToken, 'csrf_alice_live');
    expect(prefs.getBool('ldc_enabled'), isTrue);

    final restoredCred = await CredentialStoreService().load();
    expect(restoredCred.username, 'alice');
    expect(restoredCred.password, 'alice_pw_123');
  });

  test('单账号被动失效不波及其他已保存账号；主动退出当前账号仅登出该号并自动切换到下一有效账号', () async {
    final manager = AccountManagerService.instance;
    final dio = DiscourseService().dio;
    final deletedPaths = <String>[];
    final mockInterceptor = InterceptorsWrapper(
      onRequest: (options, handler) {
        if (options.method.toUpperCase() == 'DELETE') {
          deletedPaths.add(options.path);
        }
        handler.resolve(Response(requestOptions: options, data: const {}));
      },
    );
    dio.interceptors.insert(0, mockInterceptor);
    addTearDown(() => dio.interceptors.remove(mockInterceptor));

    // 注册 Alice
    await testJar.saveFromResponse(baseUri, [
      Cookie('cf_clearance', 'cf_alive')..domain = 'linux.do',
      Cookie('_t', 'alice_valid_token')..httpOnly = true,
    ]);
    await manager.registerLoginSession(
      username: 'alice',
      preloadedCurrentUser: {'id': 101, 'username': 'alice', 'trust_level': 2},
    );
    await CredentialStoreService().save('alice', 'alice_pw');

    // 添加并激活 Bob
    await DiscourseService().beginAddAccountContext(clearWebView: false);
    await testJar.saveFromResponse(baseUri, [
      Cookie('_t', 'bob_valid_token')..httpOnly = true,
    ]);
    await manager.registerLoginSession(
      username: 'bob',
      preloadedCurrentUser: {'id': 202, 'username': 'bob', 'trust_level': 2},
    );
    await CredentialStoreService().save('bob', 'bob_pw');

    // 1. 模拟 Bob 被动会话失效
    await manager.deactivateActiveAccountOnExpiry(
      reason: '403 session invalid',
      clearWebView: false,
    );
    expect(manager.activeAccountKey, isNull);
    expect(manager.findByKey('uid:202')?.sessionExpired, isTrue);
    expect(await readCookieFromJar(baseUri, '_t'), isNull);
    expect(await readCookieFromJar(baseUri, 'cf_clearance'), 'cf_alive');

    // Alice 完全未受影响
    expect(manager.findByKey('uid:101')?.sessionExpired, isFalse);
    final aliceSnap = await manager.sessionStore.readSession('uid:101');
    expect(aliceSnap.hasAuthSession, isTrue);

    // 2. Bob 重新登录后主动退出并移除 Bob，验证自动切换到 Alice 且仅对 Bob 发过服务端 DELETE
    await DiscourseService().beginAddAccountContext(
      reloginAccountKey: 'uid:202',
      clearWebView: false,
    );
    // 指定重登 Bob 时可读取 Bob 的已保存密码以便一键重登
    final reloginCred = await CredentialStoreService().load();
    expect(reloginCred.username, 'bob');
    expect(reloginCred.password, 'bob_pw');

    await testJar.saveFromResponse(baseUri, [
      Cookie('_t', 'bob_relogin_token')..httpOnly = true,
    ]);
    await manager.registerLoginSession(
      username: 'bob',
      preloadedCurrentUser: {'id': 202, 'username': 'bob', 'trust_level': 2},
    );
    expect(manager.activeAccountKey, 'uid:202');
    expect(manager.findByKey('uid:202')?.sessionExpired, isFalse);

    deletedPaths.clear();
    final logoutRes = await DiscourseService().logoutAccount(
      accountKey: 'uid:202',
      callApi: true,
      clearWebView: false,
      refreshPreload: false,
    );

    expect(deletedPaths, ['/session/bob']);
    expect(logoutRes.loggedOutAll, isFalse);
    expect(logoutRes.switchedTo?.accountKey, 'uid:101');
    expect(manager.accounts.map((a) => a.accountKey).toList(), ['uid:101']);
    expect(manager.activeAccountKey, 'uid:101');
    expect(await readCookieFromJar(baseUri, '_t'), 'alice_valid_token');
    expect(
      (await manager.sessionStore.readSession('uid:202')).cookies,
      isEmpty,
    );
  });

  test('DataBackupService 导出备份时排除多账号注册表与按账号偏好槽位', () async {
    PackageInfo.setMockInitialValues(
      appName: 'FluxDO',
      packageName: 'com.fluxdo.app',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
    SharedPreferences.setMockInitialValues({
      'pref_theme_mode': 'dark',
      AccountManagerService.registryPrefsKey: '[{"accountKey":"uid:101"}]',
      AccountManagerService.activeAccountPrefsKey: 'uid:101',
      'accounts_pref_slot_v1_uid%3A101': '{"bools":{"ldc_enabled":true}}',
      'ldc_enabled': true,
      'cdk_enabled': true,
    });
    final backupPrefs = await SharedPreferences.getInstance();

    final exported = await DataBackupService.exportData(backupPrefs);
    final exportedData = exported['data'] as Map<String, dynamic>;

    expect(exportedData.containsKey('pref_theme_mode'), isTrue);
    expect(
      exportedData.containsKey(AccountManagerService.registryPrefsKey),
      isFalse,
    );
    expect(
      exportedData.containsKey(AccountManagerService.activeAccountPrefsKey),
      isFalse,
    );
    expect(
      exportedData.keys.any((k) => k.startsWith('accounts_')),
      isFalse,
    );
    expect(exportedData.containsKey('ldc_enabled'), isFalse);
    expect(exportedData.containsKey('cdk_enabled'), isFalse);
  });

  test('AccountSessionStore 命中写穿内存缓存与内容指纹脏检查，避免重复钥匙串 IPC', () async {
    final countingStore = _CountingSecretStore();
    final store = AccountSessionStore(secretStore: countingStore);
    final expiry = DateTime.now().toUtc().add(const Duration(days: 7));
    final created = DateTime.now().toUtc().subtract(const Duration(minutes: 5));

    final cookieT = CanonicalCookie(
      name: '_t',
      value: 'tok_v1',
      domain: 'linux.do',
      path: '/',
      hostOnly: true,
      persistent: true,
      expiresAt: expiry,
      creationTime: created,
      lastAccessTime: created,
      originUrl: 'https://linux.do',
    );
    final cookieLdc = CanonicalCookie(
      name: 'linux_do_credit_session_id',
      value: 'ldc_v1',
      domain: 'credit.linux.do',
      path: '/',
      hostOnly: true,
      persistent: true,
      expiresAt: expiry,
      creationTime: created,
      lastAccessTime: created,
      originUrl: 'https://credit.linux.do',
    );

    await store.writeSession(
      'uid:101',
      cookies: [cookieT, cookieLdc],
      csrfToken: 'csrf_v1',
    );
    expect(countingStore.writeCount, 2);

    // 重复读直接命中内存缓存，不触发底层钥匙串读取
    final cached = await store.readSession('uid:101');
    expect(cached.tToken, 'tok_v1');
    expect(cached.csrfToken, 'csrf_v1');
    expect(countingStore.readCount, 0);

    // 即使 Cookie 顺序不同但内容完全一致，脏检查应跳过重复写入
    await store.writeSession(
      'uid:101',
      cookies: [cookieLdc, cookieT],
      csrfToken: 'csrf_v1',
    );
    expect(countingStore.writeCount, 2);

    // _t 发生轮换后正常落盘
    await store.writeSession(
      'uid:101',
      cookies: [cookieT.copyWith(value: 'tok_v2'), cookieLdc],
      csrfToken: 'csrf_v1',
    );
    expect(countingStore.writeCount, 4);

    // 清空内存缓存后从底层安全存储重读并重建缓存
    store.clearMemoryCache();
    final reloaded = await store.readSession('uid:101');
    expect(reloaded.tToken, 'tok_v2');
    expect(countingStore.readCount, 2);
    await store.readSession('uid:101');
    expect(countingStore.readCount, 2);
  });

  test('switchAccountCookies 非阻塞释放切号并按宿主域精准清理 WebView，保留 cf_clearance 且提供完成屏障',
      () async {
    final expiry = DateTime.now().toUtc().add(const Duration(days: 7));
    await testJar.saveCanonicalCookies(baseUri, [
      CanonicalCookie(
        name: 'cf_clearance',
        value: 'cf_keep_device',
        domain: '.linux.do',
        path: '/',
        hostOnly: false,
        persistent: true,
        expiresAt: expiry,
        originUrl: 'https://linux.do',
      ),
      CanonicalCookie(
        name: '_t',
        value: 'alice_token',
        domain: 'linux.do',
        path: '/',
        hostOnly: true,
        persistent: true,
        expiresAt: expiry,
        originUrl: 'https://linux.do',
      ),
      CanonicalCookie(
        name: '_forum_session',
        value: 'alice_sess',
        domain: 'linux.do',
        path: '/',
        hostOnly: true,
        persistent: true,
        expiresAt: expiry,
        originUrl: 'https://linux.do',
      ),
    ], trusted: true);
    await testJar.saveCanonicalCookies(creditUri, [
      CanonicalCookie(
        name: 'linux_do_credit_session_id',
        value: 'alice_credit_only',
        domain: 'credit.linux.do',
        path: '/',
        hostOnly: true,
        persistent: true,
        expiresAt: expiry,
        originUrl: 'https://credit.linux.do',
      ),
    ], trusted: true);

    final holdDelete = Completer<void>();
    final writer = _HeldRawCookieWriter(holdDelete: holdDelete);
    CookieJarService().setRawCookieWriterForTesting(writer);

    final bobCookies = [
      CanonicalCookie(
        name: '_t',
        value: 'bob_token',
        domain: 'linux.do',
        path: '/',
        hostOnly: true,
        persistent: true,
        expiresAt: expiry,
        originUrl: 'https://linux.do',
      ),
      CanonicalCookie(
        name: 'linux_do_cdk_session_id',
        value: 'bob_cdk_only',
        domain: 'cdk.linux.do',
        path: '/',
        hostOnly: true,
        persistent: true,
        expiresAt: expiry,
        originUrl: 'https://cdk.linux.do',
      ),
    ];

    // awaitWebViewCleanup: false 应在 WebView 删除尚未完成前立即返回，同时 CookieJar 已切换就绪
    await CookieJarService().switchAccountCookies(
      bobCookies,
      clearWebView: true,
      awaitWebViewCleanup: false,
    );

    expect(await readCookieFromJar(baseUri, '_t'), 'bob_token');
    expect(
      await readCookieFromJar(cdkUri, 'linux_do_cdk_session_id'),
      'bob_cdk_only',
    );
    expect(
      await readCookieFromJar(creditUri, 'linux_do_credit_session_id'),
      isNull,
    );
    expect(await readCookieFromJar(baseUri, 'cf_clearance'), 'cf_keep_device');

    // 后台清理仍在等待 holdDelete，屏障应处于活动态
    expect(CookieJarService().pendingWebViewCleanup, isNotNull);
    var barrierDone = false;
    final barrierFuture = CookieJarService()
        .waitForPendingWebViewCleanup()
        .then((_) => barrierDone = true);
    await Future<void>.delayed(Duration.zero);
    expect(barrierDone, isFalse);

    // 放行 WebView 删除，验证屏障收敛且只按真实宿主域删除（无笛卡尔积扩散、不删 cf_clearance）
    holdDelete.complete();
    await barrierFuture;
    expect(barrierDone, isTrue);
    expect(CookieJarService().pendingWebViewCleanup, isNull);

    expect(
      writer.deletedCalls.any((c) => c.name == 'cf_clearance'),
      isFalse,
    );
    expect(
      writer.deletedCalls,
      contains((url: 'https://linux.do', name: '_t')),
    );
    expect(
      writer.deletedCalls,
      contains((url: 'https://linux.do', name: '_forum_session')),
    );
    expect(
      writer.deletedCalls,
      contains((url: 'https://credit.linux.do', name: 'linux_do_credit_session_id')),
    );
    // credit 的会话 Cookie 不应向主站或其他子域笛卡尔积重复删除
    expect(
      writer.deletedCalls.any(
        (c) => c.name == 'linux_do_credit_session_id' && c.url != 'https://credit.linux.do',
      ),
      isFalse,
    );
    expect(
      writer.deletedCalls.any(
        (c) => c.name == '_t' && c.url != 'https://linux.do',
      ),
      isFalse,
    );
  });
}
