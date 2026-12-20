import 'dart:convert';

import 'package:app_icons/app_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo/l10n/s.dart';
import 'package:fluxdo/models/stored_account.dart';
import 'package:fluxdo/navigation/nav_action_bus.dart';
import 'package:fluxdo/pages/account_management_page.dart';
import 'package:fluxdo/providers/theme_provider.dart';
import 'package:fluxdo/services/account/account_manager_service.dart';
import 'package:fluxdo/services/local_notification_service.dart'
    show navigatorKey;
import 'package:fluxdo/services/storage/secret_store.dart';
import 'package:fluxdo/utils/platform_utils.dart';
import 'package:fluxdo/widgets/account/account_switcher_sheet.dart';
import 'package:fluxdo/widgets/layout/adaptive_navigation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<SharedPreferences> seedTwoAccounts({bool floatingNav = false}) async {
    final now = DateTime.now().toUtc();
    final accounts = [
      StoredAccount(
        accountKey: 'uid:101',
        userId: 101,
        username: 'alice',
        name: 'Alice',
        trustLevel: 3,
        lastActiveAt: now,
      ),
      StoredAccount(
        accountKey: 'uid:303',
        userId: 303,
        username: 'charlie',
        name: 'Charlie',
        trustLevel: 2,
        lastActiveAt: now.subtract(const Duration(hours: 2)),
        sessionExpired: true,
      ),
    ];

    SharedPreferences.setMockInitialValues({
      AccountManagerService.registryPrefsKey: jsonEncode(
        accounts.map((a) => a.toJson()).toList(),
      ),
      AccountManagerService.activeAccountPrefsKey: 'uid:101',
      'pref_bottom_nav_floating': floatingNav,
    });
    final prefs = await SharedPreferences.getInstance();
    AccountManagerService.instance.configureForTesting(
      prefs: prefs,
      secretStore: InMemorySecretStore(),
    );
    AccountManagerService.instance.initializeSync(prefs);
    return prefs;
  }

  tearDown(() {
    AccountManagerService.instance.configureForTesting();
    PlatformUtils.debugDesktopOverride = null;
  });

  testWidgets('账号切换面板显示活跃态、过期标识、添加账号并可进入账号管理页', (tester) async {
    final prefs = await seedTwoAccounts();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
        child: TranslationProvider(
          child: MaterialApp(
            navigatorKey: navigatorKey,
            locale: const Locale('zh'),
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            supportedLocales: AppLocaleUtils.supportedLocales,
            home: const Scaffold(
              body: AccountSwitcherPanel(inSheet: true),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('切换账号'), findsOneWidget);
    expect(find.text('Alice'), findsOneWidget);
    expect(find.text('@alice'), findsOneWidget);
    expect(find.byIcon(Symbols.check_circle_rounded), findsOneWidget);

    expect(find.text('Charlie'), findsOneWidget);
    expect(find.text('@charlie'), findsOneWidget);
    expect(find.text('登录已过期'), findsOneWidget);
    expect(find.text('重新登录'), findsOneWidget);
    expect(find.text('添加账号'), findsOneWidget);

    // 点击「管理」跳转至账号管理页
    await tester.tap(find.text('管理'));
    await tester.pumpAndSettle();

    expect(find.byType(AccountManagementPage), findsOneWidget);
    expect(find.text('账号管理'), findsOneWidget);
    expect(find.text('当前'), findsOneWidget);
  });

  testWidgets('底部导航栏（标准栏与悬浮胶囊栏）及侧边栏长按「我的」弹出账号切换弹层', (tester) async {
    PlatformUtils.debugDesktopOverride = false;
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    List<AdaptiveDestination> buildDestinations(BuildContext context) => [
      const AdaptiveDestination(
        id: NavEntryIds.home,
        icon: Icon(Symbols.home_rounded),
        selectedIcon: Icon(Symbols.home_rounded, fill: 1),
        label: '首页',
      ),
      AdaptiveDestination(
        id: NavEntryIds.profile,
        icon: const Icon(Symbols.person_rounded),
        selectedIcon: const Icon(Symbols.person_rounded, fill: 1),
        label: '我的',
        onLongPress: () => AccountSwitcherSheet.show(context),
      ),
    ];

    // 1. 标准 M3 NavigationBar 模式长按「我的」
    final standardPrefs = await seedTwoAccounts(floatingNav: false);
    await tester.pumpWidget(
      ProviderScope(
        key: const ValueKey('standard-nav-scope'),
        overrides: [sharedPreferencesProvider.overrideWithValue(standardPrefs)],
        child: TranslationProvider(
          child: MaterialApp(
            navigatorKey: navigatorKey,
            locale: const Locale('zh'),
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            supportedLocales: AppLocaleUtils.supportedLocales,
            home: Builder(
              builder: (context) => Scaffold(
                body: const SizedBox.expand(),
                bottomNavigationBar: AdaptiveBottomNavigation(
                  selectedIndex: 0,
                  onDestinationSelected: (_) {},
                  destinations: buildDestinations(context),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.longPress(find.text('我的'));
    await tester.pumpAndSettle();

    expect(find.byType(AccountSwitcherPanel), findsOneWidget);
    expect(find.text('@alice'), findsOneWidget);

    Navigator.of(tester.element(find.byType(AccountSwitcherPanel))).pop();
    await tester.pumpAndSettle();

    // 2. 悬浮胶囊底栏模式长按「我的」
    final floatingPrefs = await seedTwoAccounts(floatingNav: true);
    await tester.pumpWidget(
      ProviderScope(
        key: const ValueKey('floating-nav-scope'),
        overrides: [sharedPreferencesProvider.overrideWithValue(floatingPrefs)],
        child: TranslationProvider(
          child: MaterialApp(
            navigatorKey: navigatorKey,
            locale: const Locale('zh'),
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            supportedLocales: AppLocaleUtils.supportedLocales,
            home: Builder(
              builder: (context) => Scaffold(
                body: const SizedBox.expand(),
                bottomNavigationBar: AdaptiveBottomNavigation(
                  selectedIndex: 0,
                  onDestinationSelected: (_) {},
                  destinations: buildDestinations(context),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.longPress(find.text('我的'));
    await tester.pumpAndSettle();

    expect(find.byType(AccountSwitcherPanel), findsOneWidget);

    Navigator.of(tester.element(find.byType(AccountSwitcherPanel))).pop();
    await tester.pumpAndSettle();

    // 3. 侧边导航栏 AdaptiveNavigationRail 模式长按「我的」
    await tester.pumpWidget(
      ProviderScope(
        key: const ValueKey('rail-nav-scope'),
        overrides: [sharedPreferencesProvider.overrideWithValue(standardPrefs)],
        child: TranslationProvider(
          child: MaterialApp(
            navigatorKey: navigatorKey,
            locale: const Locale('zh'),
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            supportedLocales: AppLocaleUtils.supportedLocales,
            home: Builder(
              builder: (context) => Scaffold(
                body: Row(
                  children: [
                    AdaptiveNavigationRail(
                      selectedIndex: 0,
                      onDestinationSelected: (_) {},
                      destinations: buildDestinations(context),
                      extended: true,
                    ),
                    const Expanded(child: SizedBox.expand()),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.longPress(find.text('我的'));
    await tester.pumpAndSettle();

    expect(find.byType(AccountSwitcherPanel), findsOneWidget);
  });
}
