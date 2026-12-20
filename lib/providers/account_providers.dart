import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/stored_account.dart';
import '../services/account/account_manager_service.dart';

/// 多账号状态只读视图快照。
class AccountManagerViewState {
  const AccountManagerViewState({
    required this.accounts,
    required this.activeAccountKey,
    required this.activeAccount,
    required this.isAddingAccount,
    required this.isTransitioning,
    required this.hasOtherValidAccounts,
    required this.hasExpiredAccounts,
  });

  factory AccountManagerViewState.fromService(AccountManagerService service) {
    return AccountManagerViewState(
      accounts: service.accounts,
      activeAccountKey: service.activeAccountKey,
      activeAccount: service.activeAccount,
      isAddingAccount: service.isAddingAccount,
      isTransitioning: service.isTransitioning,
      hasOtherValidAccounts: service.hasOtherValidAccounts,
      hasExpiredAccounts: service.hasExpiredAccounts,
    );
  }

  final List<StoredAccount> accounts;
  final String? activeAccountKey;
  final StoredAccount? activeAccount;
  final bool isAddingAccount;
  final bool isTransitioning;
  final bool hasOtherValidAccounts;
  final bool hasExpiredAccounts;
}

final accountManagerServiceProvider = Provider<AccountManagerService>((ref) {
  return AccountManagerService.instance;
});

class AccountStateNotifier extends Notifier<AccountManagerViewState> {
  @override
  AccountManagerViewState build() {
    final service = ref.watch(accountManagerServiceProvider);
    void listener() {
      state = AccountManagerViewState.fromService(service);
    }

    service.addListener(listener);
    ref.onDispose(() => service.removeListener(listener));
    return AccountManagerViewState.fromService(service);
  }
}

/// 全局多账号状态 Provider。
final accountStateProvider =
    NotifierProvider<AccountStateNotifier, AccountManagerViewState>(
      AccountStateNotifier.new,
    );

/// 已保存账号列表 Provider。
final storedAccountsProvider = Provider<List<StoredAccount>>((ref) {
  return ref.watch(accountStateProvider.select((s) => s.accounts));
});

/// 当前活跃账号元数据 Provider。
final activeStoredAccountProvider = Provider<StoredAccount?>((ref) {
  return ref.watch(accountStateProvider.select((s) => s.activeAccount));
});
