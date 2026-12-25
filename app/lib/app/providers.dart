import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../capture/merchant_memory.dart';
import '../core/dates.dart';
import '../data/api/api_client.dart';
import '../data/local/local_store.dart';
import '../data/local/outbox.dart';
import '../data/local/secure_store.dart';
import '../data/models/models.dart';
import '../data/repos/inbox_repo.dart';
import '../data/repos/ledger_repo.dart';
import '../data/repos/merchants_repo.dart';
import '../data/repos/recurring_repo.dart';
import '../data/repos/session_repo.dart';
import '../data/repos/settings_repo.dart';
import '../data/repos/stats_repo.dart';
import '../data/repos/transactions_repo.dart';
import '../platform/perk_notifications.dart';

// —— 启动时在 main() 里 override 的三个「外设」 ——

final localStoreProvider = Provider<LocalStore>(
  (ref) => throw UnimplementedError('localStoreProvider 必须在 main() 里 override'),
);

final secureStoreProvider = Provider<SecureStore>(
  (ref) => throw UnimplementedError('secureStoreProvider 必须在 main() 里 override'),
);

/// 会话仓库在 main() 里就建好并 `restore()` 过，路由跳转才能是同步的。
final sessionRepoProvider = Provider<SessionRepo>(
  (ref) => throw UnimplementedError('sessionRepoProvider 必须在 main() 里 override'),
);

/// 退出登录时、删会话之前要先做完的事：撤掉排着的会员提醒（platform/perk_reminders.dart 登记）。
/// 单独一个 provider，是因为登记的一方自己也听会话，不能反过来让会话去读它（Riverpod 不许循环依赖）。
class LogoutHooks {
  final List<Future<void> Function()> _hooks = [];

  void add(Future<void> Function() hook) => _hooks.add(hook);

  void remove(Future<void> Function() hook) => _hooks.remove(hook);

  /// 挨个做完；哪个出错都不拦着退出登录。
  Future<void> run() async {
    for (final hook in [..._hooks]) {
      try {
        await hook();
      } catch (_) {
        // 退出登录一定要退得出去。
      }
    }
  }
}

final logoutHooksProvider = Provider<LogoutHooks>((ref) => LogoutHooks());

/// 本机缓存被清空的次数（退出登录会清）。读本机设置的 provider watch 它：清空之后跟着重新读盘，
/// 内存里不留上一个人的设置（会员提醒的时间、「知道了」）。
final localStoreEpochProvider = StateProvider<int>((ref) => 0);

/// 登录页顶上要显示的一句话（「登录已过期，请重新登录」）；null = 没话说。
/// 令牌过期时由 [SessionController.expire] 或启动时的 `restore()` 放进来，登录成功后登录页清掉。
final sessionNoticeProvider = StateProvider<String?>((ref) => null);

/// 当前会话；null = 没登录。
final sessionProvider = NotifierProvider<SessionController, Session?>(
  SessionController.new,
);

class SessionController extends Notifier<Session?> {
  @override
  Session? build() {
    final repo = ref.read(sessionRepoProvider);
    final current = repo.current;
    // 没登录就启动了（停在登录页）：把系统里排着的会员提醒撤干净 —— 上次退出登录时进程可能在撤到一半时被杀了，
    // 上一家的卡名不该再弹 30 天。登录着的由外壳里的排程接手（platform/perk_reminders.dart）。
    if (current == null) unawaited(clearPerkNotifications(ref.read(perkNotificationSchedulerProvider), DateTime.now()));
    // 启动时 restore() 发现令牌已经过期：把那句话搬给登录页。build 里不许改别的 provider
    // （Riverpod 会断言「modify other providers during their initialization」），推到下一个微任务。
    final notice = repo.lastNotice;
    if (notice != null) {
      repo.lastNotice = null;
      unawaited(Future.microtask(() => ref.read(sessionNoticeProvider.notifier).state = notice));
    }
    return current;
  }

  SessionRepo get _repo => ref.read(sessionRepoProvider);

  bool get needsSetup => _repo.needsSetup;
  String? get storedBaseUrl => _repo.storedBaseUrl;
  String? get householdName => _repo.householdName;

  Future<void> connect(String baseUrl) => _repo.connect(baseUrl);

  /// 见 [SessionRepo.probeSetup]。
  Future<bool?> probeSetup() => _repo.probeSetup();

  Future<void> setup({
    required String householdName,
    required String username,
    required String password,
    required String displayName,
    String? setupToken,
  }) async {
    state = await _repo.setup(
      householdName: householdName,
      username: username,
      password: password,
      displayName: displayName,
      setupToken: setupToken,
    );
  }

  Future<void> login(String username, String password) async {
    state = await _repo.login(username, password);
  }

  /// 退出登录顺手清掉本地缓存，换个人登录不会看到上一家的数据。
  ///
  /// 先撤掉排着的会员提醒再删会话：撤到一半进程被杀的话，下次打开还登录着，外壳会接着排（或再退一次）；
  /// 反过来先删了会话，那些提醒就没人管了。
  Future<void> logout() async {
    await ref.read(logoutHooksProvider).run();
    await _repo.logout();
    await ref.read(localStoreProvider).clear();
    state = null;
    ref.read(localStoreEpochProvider.notifier).state++;
  }

  /// 令牌被服务端打回（过期 / 吊销）：删掉会话、回登录页，并让登录页说一句 [reason]。
  ///
  /// 和 [logout] 不同：**不**清本地缓存、不跑 logoutHooks —— 同一个人待会儿还会登回来，
  /// outbox 里排着的账要等重新登录后再发（`TransactionsRepo.definitiveStatuses` 本来就不含 401）。
  /// 几个并发请求同时撞上 401 会各调一次，`state == null` 就不再做第二遍。
  ///
  /// [token] 是撞上 401 的那个客户端当时拿的令牌：换过会话之后还在飞的慢请求（比如导入上传）回来报 401，
  /// 不能把刚登进来的新会话也踢掉 —— 和现在的不是同一个就不理。
  Future<void> expire(String reason, {String? token}) async {
    if (state == null) return;
    if (token != null && state!.token != token) return;
    try {
      await _repo.dropSession();
    } catch (_) {
      // 安全存储抽风也要把人送回登录页；下次启动 restore() 还会再判一次。
    }
    state = null;
    ref.read(sessionNoticeProvider.notifier).state = reason;
  }

  Future<void> changePassword({
    required String oldPassword,
    required String newPassword,
  }) => _repo.changePassword(oldPassword: oldPassword, newPassword: newPassword);

  Future<void> refreshMe() async {
    await _repo.refreshMe();
    state = _repo.current;
  }
}

/// 带着当前会话令牌的 API 客户端；换账号会自动重建。
/// 令牌被服务端打回就 [SessionController.expire]：删会话、回登录页。
final apiProvider = Provider<ApiClient>((ref) {
  final session = ref.watch(sessionProvider);
  final baseUrl = session?.baseUrl ?? ref.read(sessionRepoProvider).storedBaseUrl ?? '';
  final client = ApiClient(baseUrl: baseUrl, token: session?.token);
  final controller = ref.read(sessionProvider.notifier);
  final token = session?.token;
  client.onUnauthorized = () => unawaited(controller.expire(SessionRepo.expiredNotice, token: token));
  ref.onDispose(client.close);
  return client;
});

final outboxProvider = Provider<Outbox>(
  (ref) => Outbox(ref.watch(localStoreProvider)),
);

final ledgerRepoProvider = Provider<LedgerRepo>((ref) {
  final repo = LedgerRepo(
    api: ref.watch(apiProvider),
    store: ref.watch(localStoreProvider),
  );
  ref.onDispose(repo.dispose);
  return repo;
});

/// 主数据（成员/账户/基金/类别/规则/预算）。先给本地缓存，再后台增量同步。
final ledgerProvider = AsyncNotifierProvider<LedgerController, LedgerData>(
  LedgerController.new,
);

class LedgerController extends AsyncNotifier<LedgerData> {
  @override
  Future<LedgerData> build() async {
    final repo = ref.watch(ledgerRepoProvider);
    final sub = repo.changes.listen((_) => state = AsyncData(repo.snapshot));
    var alive = true;
    Timer? again;
    ref.onDispose(() {
      alive = false;
      again?.cancel();
      sub.cancel();
    });
    await repo.load();

    // 首屏用缓存也能看，同步失败等下拉刷新时再报。一次都没同步成过的屏上什么都没有（由 LedgerGate 说），
    // 就隔几秒自己再试，网络一通就进来，不用人守着点「重试」。
    Future<void> attempt(Duration wait, {bool retrying = false}) async {
      try {
        await _track(repo.sync, keepReason: retrying);
      } catch (error) {
        if (!alive || !repo.snapshot.neverSynced || error is! ApiException || !error.isNetwork) return;
        again = Timer(wait, () {
          if (repo.snapshot.neverSynced) unawaited(attempt(wait < _longestWait ? wait * 2 : wait, retrying: true));
        });
      }
    }

    unawaited(attempt(const Duration(seconds: 3)));
    return repo.snapshot;
  }

  static const Duration _longestWait = Duration(seconds: 24);

  LedgerRepo get repo => ref.read(ledgerRepoProvider);

  /// 下拉刷新：失败要让用户看见。
  Future<void> sync({bool full = false}) async {
    await _track(() => repo.sync(full: full));
    state = AsyncData(repo.snapshot);
  }

  /// [keepReason]：在后台自己重试的，结果出来之前还显示上次的原因，别让整页来回闪。
  Future<void> _track(Future<void> Function() sync, {bool keepReason = false}) async {
    final failure = ref.read(ledgerSyncErrorProvider.notifier);
    if (!keepReason) failure.state = null;
    try {
      await sync();
      if (keepReason && failure.mounted) failure.state = null;
    } catch (error) {
      if (failure.mounted) failure.state = error;
      rethrow;
    }
  }
}

/// 最近一次主数据同步没成的原因；正在同步、同步成了是 null。
final ledgerSyncErrorProvider = StateProvider<Object?>((ref) => null);

final transactionsRepoProvider = Provider<TransactionsRepo>(
  (ref) => TransactionsRepo(
    api: ref.watch(apiProvider),
    outbox: ref.watch(outboxProvider),
    store: ref.watch(localStoreProvider),
  ),
);

// —— 自动化：商户记忆、周期账单 ——

final merchantsRepoProvider = Provider<MerchantsRepo>(
  (ref) => MerchantsRepo(
    api: ref.watch(apiProvider),
    store: ref.watch(localStoreProvider),
  ),
);

final inboxRepoProvider = Provider<InboxRepo>((ref) => InboxRepo(ref.watch(apiProvider)));

/// 商户记忆：先给本机缓存，再后台拉新的。拿不到（断网又没缓存、老服务端）就是空的 ——
/// 少的只是「替你带出来」，不值得在页面上报错。
final merchantMemoryProvider = AsyncNotifierProvider<MerchantMemoryController, MerchantMemory>(
  MerchantMemoryController.new,
);

class MerchantMemoryController extends AsyncNotifier<MerchantMemory> {
  /// 这一轮 build 用的仓库；换了账号 / 服务器会重建，页面关了是 null。
  MerchantsRepo? _repo;
  Future<void>? _pulling;

  @override
  Future<MerchantMemory> build() async {
    ref.watch(localStoreEpochProvider);
    final repo = ref.watch(merchantsRepoProvider);
    _repo = repo;
    _pulling = null;
    ref.onDispose(() => _repo = null);
    final cached = await repo.cached();
    if (cached == null) return await _fetch(repo) ?? MerchantMemory.empty;
    unawaited(refresh());
    return cached;
  }

  /// 静默再拉一次（打开「记一笔」时）；正在拉就等那一次。
  Future<void> refresh() => _pulling ??= _pull().whenComplete(() => _pulling = null);

  Future<void> _pull() async {
    final repo = _repo;
    if (repo == null) return;
    final fresh = await _fetch(repo);
    // 拉的工夫里换了账号：这份是上一家的，不能要。
    if (fresh != null && identical(repo, _repo)) state = AsyncData(fresh);
  }

  Future<MerchantMemory?> _fetch(MerchantsRepo repo) async {
    try {
      return await repo.fetch();
    } catch (_) {
      return null;
    }
  }
}

final recurringRepoProvider = Provider<RecurringRepo>(
  (ref) => RecurringRepo(api: ref.watch(apiProvider), ledger: ref.watch(ledgerRepoProvider)),
);

/// 从历史流水里认出来、还没设成周期账单的固定收支。建了 / 删了一条就重新问；失败当没有（它只是个提议）。
final recurringSuggestionsProvider = FutureProvider<List<RecurringSuggestion>>((ref) async {
  final repo = ref.watch(recurringRepoProvider);
  ref.watch(ledgerProvider.select((v) => v.valueOrNull?.recurring.map((r) => r.id).join(',')));
  try {
    return await repo.suggestions();
  } catch (_) {
    return const [];
  }
});

/// 按最近三个整月花的给出的预算建议（板块、支出类别各一份，已取整、折基准币）。
/// 取不到、服务端太旧没有这个接口都当没有。
final budgetSuggestionsProvider = FutureProvider.autoDispose<List<Budget>>((ref) async {
  final repo = ref.watch(ledgerRepoProvider);
  try {
    return await repo.budgetSuggestions(Dates.currentMonth());
  } catch (_) {
    return const [];
  }
});

final statsRepoProvider = Provider<StatsRepo>(
  (ref) => StatsRepo(ref.watch(apiProvider), ref.watch(localStoreProvider)),
);

/// 某个月（`YYYY-MM`）的统计总览。
final statsProvider =
    AsyncNotifierProvider.family<StatsController, StatsOverview, String>(
      StatsController.new,
    );

class StatsController extends FamilyAsyncNotifier<StatsOverview, String> {
  @override
  Future<StatsOverview> build(String month) =>
      ref.watch(statsRepoProvider).overview(month);

  Future<void> refresh() async {
    state = const AsyncLoading<StatsOverview>().copyWithPrevious(state);
    state = await AsyncValue.guard(
      () => ref.read(statsRepoProvider).overview(arg),
    );
  }
}

final settingsRepoProvider = Provider<SettingsRepo>(
  (ref) => SettingsRepo(
    api: ref.watch(apiProvider),
    store: ref.watch(localStoreProvider),
  ),
);

/// 家庭级设置。
final settingsProvider = AsyncNotifierProvider<SettingsController, Settings>(
  SettingsController.new,
);

class SettingsController extends AsyncNotifier<Settings> {
  @override
  Future<Settings> build() => ref.watch(settingsRepoProvider).fetch();

  Future<void> patch(Map<String, dynamic> body) async {
    final updated = await ref.read(settingsRepoProvider).patch(body);
    state = AsyncData(updated);
  }
}

// —— 多币种显示（需求4）——

/// 家庭基准币（默认 CNY）：所有聚合都由服务端折到它。
final baseCurrencyProvider = Provider<String>(
  (ref) => ref.watch(settingsProvider).valueOrNull?.currency ?? 'CNY',
);

/// 当前生效的汇率表：直接取当月总览里内嵌的 `fx`（服务端算聚合用的同一份，
/// 杜绝两边对不上）。总览还没加载时给空表 —— 那时「换算」不可用，各金额只显示原生币。
final fxRatesProvider = Provider<FxRates>((ref) {
  final overview = ref.watch(statsProvider(Dates.currentMonth())).valueOrNull;
  if (overview != null) return overview.fx;
  return FxRates(base: ref.watch(baseCurrencyProvider));
});

/// 并排显示的币种（默认 [CNY, USD]）；读家庭设置 ui.displayCurrencies。
final displayCurrenciesProvider = Provider<List<String>>((ref) {
  final list = ref.watch(settingsProvider).valueOrNull?.ui.displayCurrencies ?? const ['CNY', 'USD'];
  return list.isEmpty ? const ['CNY', 'USD'] : list;
});

/// 账本里用到的币种（账户、理财、物品、债务），「换算」菜单里给出这些选项。
final usedCurrenciesProvider = Provider<List<String>>((ref) {
  final ledger = ref.watch(ledgerProvider).valueOrNull;
  if (ledger == null) return const [];
  final set = <String>{
    for (final a in ledger.accounts) a.currency.toUpperCase(),
    for (final h in ledger.holdings) h.currency.toUpperCase(),
    for (final a in ledger.assets) a.currency.toUpperCase(),
    for (final d in ledger.debts) d.currency.toUpperCase(),
  };
  return set.toList()..sort();
});

/// 「换算」目标币种：null = 并排显示原生币 + 显示币；非 null = 全量以该币显示
/// （纯显示层，不改任何存量金额）。
final displayCurrencyOverrideProvider = StateProvider<String?>((ref) => null);
