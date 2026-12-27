import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../capture/pipeline.dart' show CaptureOutcome;
import '../core/dates.dart';
import '../data/repos/backup_repo.dart' show backupStatusProvider;
import '../data/update/app_update.dart';
import '../platform/capture_providers.dart';
import '../platform/perk_reminders.dart';
import '../platform/share_import.dart';
import '../ui/assets/asset_providers.dart' show assetClockProvider;
import '../ui/home/home_page.dart' show homeMonthProvider;
import '../ui/settings/update_dialog.dart';
import '../ui/transactions/tx_actions.dart';
import '../ui/widgets/widgets.dart';
import 'providers.dart';
import 'router.dart';

/// 外壳挂上时，把几条「没人拉一下就不会活」的接线接通：
///
/// - [capturePlatformProvider]：读一次就够 —— 它在构造时注册 MethodChannel 处理器，
///   原生的 `onOpenCapture(captureId)` 从此由 Dart 接手（查本地捕获记录 →
///   `/transactions/:id`），不必等用户打开「自动记账」设置页；随容器一起释放。
/// - [shareImportProvider]：`start()`（幂等）订阅深链 / 读冷启动链接 / drain 一次
///   App Group，并自己挂了生命周期观察者（回到前台再 drain）；`outcomes` 每出一条
///   结论就弹一条 SnackBar，有本地捕获记录的可点「查看」跳到对应流水。
///
/// - [perkReminderControllerProvider]：会员提醒（spec §5「Android 通知」）。挂上时 `start()`：初始化通知插件，
///   冷启动是点通知进来的就跳到会员权益 tab，然后排一次；回到前台 `request()` 重排（防抖 2 秒）；卸掉时收起
///   还没到点的防抖。数据变了的重排由 provider 自己听 ledger。
/// - 离线时记下的账：打开应用、回到前台都自动补发一次，不用等下一次记账或去「服务器与账号」里点。
///   自动记账攒着的（断网时、登录过期那阵子抓到的付款）归后台那头传，叫它一声，传完了再取下来。
/// - 离开这段时间里家里别人记的、自动记账和周期账单进来的：回到前台自己取下来，不用下拉。
/// - 通知使用权：回到前台再查一次。系统更新、清理软件都可能把它关掉，首页和「我的」要说得出来。
///
/// 两个服务在没有原生通道的平台（Web、桌面、测试）都自己吞 `MissingPluginException`
/// 且一次 `invokeMethod` 都不发，这里不再判平台（通知调度器同样：插件初始化失败就当不支持）。
/// 只包在登录后的外壳外面：没登录本来也导不进去，认证页不需要这些。
class StartupWiring extends ConsumerStatefulWidget {
  const StartupWiring({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<StartupWiring> createState() => _StartupWiringState();
}

class _StartupWiringState extends ConsumerState<StartupWiring> with WidgetsBindingObserver {
  StreamSubscription<CaptureOutcome>? _outcomes;
  late final PerkReminderController _reminders;

  /// 上次在前台时的「本月」。
  late String _month;

  @override
  void initState() {
    super.initState();
    // 读一下就完成了注册；返回值不需要。
    ref.read(capturePlatformProvider);

    final share = ref.read(shareImportProvider);
    unawaited(share.start());
    _outcomes = share.outcomes.listen(_showOutcome);

    _reminders = ref.read(perkReminderControllerProvider);
    unawaited(_reminders.start());
    _month = _currentMonth();
    unawaited(_sendQueued());
    unawaited(_sendCaptured());
    // 开屏顺带查一次新版（只安卓；没成不出声，有新版且没被忽略过才弹，见 data/update）。
    unawaited(ref.read(appUpdateProvider.notifier).silentCheck());
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    // 回到前台：可能已经过了一天（窗口要往后挪），也可能别的设备改过数据。
    _reminders.request();
    ref.invalidate(listenerStateProvider);
    ref.invalidate(inboxProvider);
    _followMonth();
    unawaited(_catchUp());
    unawaited(_sendCaptured());
  }

  String _currentMonth() => Dates.monthKey(ref.read(assetClockProvider)());

  /// 跨月了：首页还停在那时的「本月」就跟过来；人自己翻到别的月份的不动。
  void _followMonth() {
    final now = _currentMonth();
    if (now == _month) return;
    final shown = ref.read(homeMonthProvider.notifier);
    if (shown.state == _month) shown.state = now;
    _month = now;
  }

  /// 先补发离线时记的，再增量同步，然后屏上从流水算出来的都重取。还是连不上就接着看手上的，不打扰人。
  Future<void> _catchUp() async {
    final container = ProviderScope.containerOf(context, listen: false);
    try {
      await container.read(transactionsRepoProvider).flushOutbox();
      await container.read(ledgerProvider.notifier).sync();
    } catch (_) {
      return;
    }
    if (!mounted) return;
    refreshTxLists(container);
    container.invalidate(backupStatusProvider);
  }

  Future<void> _sendCaptured() async {
    try {
      final platform = ref.read(capturePlatformProvider);
      if (!platform.isSupported) return;
      final store = await ref.read(captureStoreProvider.future);
      if ((await store.pendingUploads()).isEmpty && (await store.pendingOps()).isEmpty) return;
      await platform.sendWaiting();
    } catch (_) {
      return;
    }
    if (mounted) await _catchUp();
  }

  /// 补发离线时没发出去的操作；发出去了哪怕一条，流水和统计就都要重取。还是连不上就等下次。
  Future<void> _sendQueued() async {
    try {
      final repo = ref.read(transactionsRepoProvider);
      final before = await repo.pendingCount();
      if (before == 0) return;
      await repo.flushOutbox();
      final left = await repo.pendingCount();
      if (!mounted || left >= before) return;
      refreshTxLists(ProviderScope.containerOf(context, listen: false));
    } catch (_) {
      // 补发失败不打扰人：没发出去的都还在队列里。
    }
  }

  @override
  void dispose() {
    // 只取消自己的订阅；服务本身归 provider 管，登出再登入时 start() 是幂等的。
    unawaited(_outcomes?.cancel());
    WidgetsBinding.instance.removeObserver(this);
    _reminders.cancelPending();
    super.dispose();
  }

  void _showOutcome(CaptureOutcome outcome) {
    if (!mounted) return;
    final captureId = outcome.captureId;
    showActionSnackBar(
      ScaffoldMessenger.of(context),
      SnackBar(
        content: Text(outcome.title),
        action: captureId == null
            ? null
            : SnackBarAction(label: '查看', onPressed: () => _open(captureId)),
      ),
    );
  }

  /// captureId → 详情页：本地捕获记录里已经有流水 id 就去 `/transactions/:id`，
  /// 还没同步出 id 就回首页看「待确认」（与 `openCaptureRoute` 同一条规则）。
  Future<void> _open(String captureId) async {
    try {
      final store = await ref.read(captureStoreProvider.future);
      final txId = (await store.loadCapture(captureId))?.transactionId;
      final router = ref.read(routerProvider);
      // 首页是底部 tab 要 go；push 从整屏页上推外壳地址会再叠一个外壳（go_router 直接断言）。
      txId == null ? router.go('/home') : router.push('/transactions/$txId');
    } catch (_) {
      // 本地记录读不到就算了：SnackBar 只是个提示，别为它抛错。
    }
  }

  @override
  Widget build(BuildContext context) {
    // 状态走到 prompt（开屏查的或「关于」页手动查的）就弹窗；下载中/出错回 prompt 时
    // 弹窗已经开着，不重复弹。
    ref.listen<AppUpdateState>(appUpdateProvider, (prev, next) {
      final opened = prev == null ||
          prev.phase == AppUpdatePhase.idle ||
          prev.phase == AppUpdatePhase.checking;
      if (next.phase == AppUpdatePhase.prompt && opened && mounted) {
        showAppUpdateDialog(context);
      }
    });
    return widget.child;
  }
}
