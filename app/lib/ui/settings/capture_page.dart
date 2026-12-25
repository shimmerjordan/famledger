import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../capture/accuracy_stats.dart';
import '../../capture/parser.dart';
import '../../capture/pipeline.dart';
import '../../data/models/models.dart';
import '../../data/repos/ledger_repo.dart';
import '../../platform/capture_channel.dart';
import '../../platform/capture_dry_run.dart';
import '../../platform/capture_providers.dart';
import '../../platform/file_capture_store.dart';
import '../../platform/share_import.dart';
import '../ai/ai_controls.dart';
import '../widgets/widgets.dart';
import 'capture_apps_sheet.dart';
import 'capture_widgets.dart';

/// 自动记账：在不在记、看哪些应用、按什么规则记；装好之后不动的参数都在「高级」里，最后是最近捕获。
///
/// Android 之外没有通知可读，只剩规则和「高级」（iOS 另有分享/快捷指令的入口）。
class CapturePage extends ConsumerStatefulWidget {
  const CapturePage({super.key});

  @override
  ConsumerState<CapturePage> createState() => _CapturePageState();
}

/// 「试一条通知」可选的来源。
class _DrySource {
  const _DrySource(this.label, this.package, this.title);

  final String label;
  final String package;
  final String title;

  static const List<_DrySource> all = [
    _DrySource('支付宝', 'com.eg.android.AlipayGphone', '支付宝'),
    _DrySource('微信支付', 'com.tencent.mm', '微信支付'),
    _DrySource('云闪付', 'com.unionpay', '云闪付'),
    _DrySource('银行短信', 'com.android.mms', '95555'),
    _DrySource('银行 App', 'cmb.pb', '招商银行'),
    _DrySource('其他应用', 'com.example.other', '通知'),
  ];
}

class _CapturePageState extends ConsumerState<CapturePage> with WidgetsBindingObserver {
  final TextEditingController _dryText = TextEditingController();
  _DrySource _drySource = _DrySource.all.first;
  CaptureDryRun? _dryResult;
  bool _dryBusy = false;

  /// iOS「从剪贴板导入」的结果。
  CaptureOutcome? _clipboardOutcome;
  String? _clipboardTxId;
  bool _importing = false;

  /// 拖动滑条时的临时值；松手后 PATCH，成功前一直显示它。
  double? _threshold;
  bool _savingSettings = false;
  String? _settingsError;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _dryText.dispose();
    super.dispose();
  }

  /// 从系统设置页回来要重新查一遍权限。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refreshStatus();
  }

  Future<void> _refreshStatus() async {
    ref.invalidate(listenerEnabledProvider);
    ref.invalidate(notificationPermissionProvider);
    ref.invalidate(allowedPackagesProvider);
    ref.invalidate(recentCapturesProvider);
    try {
      await ref.read(recentCapturesProvider.future);
    } catch (_) {
      // 取不到的原因，「最近捕获」那一段会说。
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  // ------------------------------------------------------------ 动作

  Future<void> _patchCapture(Map<String, dynamic> patch) async {
    setState(() {
      _savingSettings = true;
      _settingsError = null;
    });
    try {
      await ref.read(settingsProvider.notifier).patch({'capture': patch});
    } catch (e) {
      if (mounted) setState(() => _settingsError = '没改成：${describeError(e)}');
    } finally {
      if (mounted) {
        setState(() {
          _savingSettings = false;
          _threshold = null;
        });
      }
    }
  }

  Future<void> _editAllowed(List<String> current) async {
    final platform = ref.read(capturePlatformProvider);
    final installed = await ref.read(installedAppsProvider.future);
    if (!mounted) return;
    final picked = await showAllowedAppsSheet(context, selected: current, installed: installed);
    if (picked == null) return;
    await platform.setAllowedPackages(picked);
    ref.invalidate(allowedPackagesProvider);
  }

  Future<void> _runDryRun() async {
    final text = _dryText.text.trim();
    if (text.isEmpty) return;
    setState(() => _dryBusy = true);
    try {
      final ledger = ref.read(ledgerProvider).valueOrNull ?? const LedgerData();
      final settings = ref.read(settingsProvider).valueOrNull?.capture ?? const CaptureSettings();
      final memberId = ref.read(sessionProvider)?.me.id ?? '';
      LocalCaptureStore? store;
      try {
        store = await ref.read(captureStoreProvider.future);
      } catch (_) {
        // 存储打不开就用种子模型解析
      }
      final result = await dryRunCapture(
        notification: RawNotification(
          packageName: _drySource.package,
          title: _drySource.title,
          text: text,
          postedAt: DateTime.now(),
        ),
        ledger: ledger,
        settings: settings,
        memberId: memberId,
        memory: ref.read(merchantMemoryProvider).valueOrNull,
        modelSource: store,
      );
      if (mounted) setState(() => _dryResult = result);
    } catch (e) {
      _toast('解析失败：$e');
    } finally {
      if (mounted) setState(() => _dryBusy = false);
    }
  }

  /// iOS：把剪贴板里的文字喂给管线（Task 14b 的分享导入服务）。
  Future<void> _importClipboard() async {
    setState(() => _importing = true);
    try {
      final outcome = await ref.read(shareImportProvider).importFromClipboard();
      if (!mounted) return;
      if (outcome == null) {
        _toast('剪贴板是空的');
        return;
      }
      String? txId;
      final captureId = outcome.captureId;
      if (captureId != null) {
        try {
          final store = await ref.read(captureStoreProvider.future);
          txId = (await store.loadCapture(captureId))?.transactionId;
        } catch (_) {
          // 打不开存储就只显示结论，不给「打开」
        }
      }
      if (mounted) {
        setState(() {
          _clipboardOutcome = outcome;
          _clipboardTxId = txId;
        });
      }
    } catch (e) {
      _toast('导入失败：$e');
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  Future<void> _sendTestNotification() async {
    final ok = await ref
        .read(capturePlatformProvider)
        .postTestNotification('支付宝', '你有一笔35.00元的支出，来自美团');
    _toast(ok ? '已发出测试通知，几秒后看通知栏' : '只有调试构建能发测试通知');
  }

  // ------------------------------------------------------------ 界面

  @override
  Widget build(BuildContext context) {
    final platform = ref.watch(capturePlatformProvider);
    final supported = platform.isSupported;
    final ios = !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

    final list = ReadableListView(
      maxWidth: 720,
      padding: const EdgeInsets.only(top: 8, bottom: 32),
      physics: const AlwaysScrollableScrollPhysics(),
      children: [
        if (supported) ...[
          ..._status(platform),
          _allowedRow(),
          _rulesRow(),
          ?_miuiRow(platform),
        ] else ...[
          CapturePlatformNotice(isWeb: kIsWeb),
          if (ios) ...[
            const SizedBox(height: LedgerLayout.groupGap),
            _iosImportSection(),
            const SizedBox(height: LedgerLayout.groupGap),
          ],
          _rulesRow(),
        ],
        _advanced(supported),
        if (supported) ...[
          const SizedBox(height: LedgerLayout.groupGap),
          _recentSection(),
        ],
      ],
    );
    return Scaffold(
      appBar: AppBar(title: const Text('自动记账')),
      body: supported ? RefreshIndicator(onRefresh: _refreshStatus, child: list) : list,
    );
  }

  /// 在不在记：正常就一行；哪儿没开就只说哪儿，右边直接给按钮。
  List<Widget> _status(CapturePlatform platform) {
    final enabled = ref.watch(listenerEnabledProvider);
    final nothingAllowed = ref.watch(allowedPackagesProvider).valueOrNull?.isEmpty ?? false;
    final permission = ref.watch(notificationPermissionProvider).valueOrNull;
    return [
      if (enabled.isLoading && !enabled.hasValue)
        const CaptureStatusTile(title: '自动记账', subtitle: '正在检查…', ok: false, pending: true)
      else if (!(enabled.valueOrNull ?? false))
        CaptureStatusTile(
          title: '自动记账还没开',
          subtitle: '在系统里打开「通知使用权」，家账才读得到支付通知',
          ok: false,
          actionLabel: '去开启',
          onAction: platform.openListenerSettings,
        )
      else if (nothingAllowed)
        CaptureStatusTile(
          title: '还没选应用',
          subtitle: '一个应用都没允许，什么通知都不会看',
          ok: false,
          actionLabel: '去选',
          onAction: () => _editAllowed(const []),
        )
      else
        const CaptureStatusTile(
          title: '正在自动记账',
          subtitle: '支付通知一到就记下来，拿不准的进「待确认」',
          ok: true,
        ),
      if (permission == NotificationPermission.denied)
        CaptureStatusTile(
          title: '通知权限没开',
          subtitle: '看不到记账结果，也没有「正确 / 修改」按钮',
          ok: false,
          actionLabel: '允许',
          onAction: platform.requestNotificationPermission,
        ),
    ];
  }

  Widget _allowedRow() {
    final allowed = ref.watch(allowedPackagesProvider).valueOrNull;
    final apps = ref.watch(installedAppsProvider).valueOrNull ?? const <InstalledApp>[];
    return _EntryRow(
      key: const ValueKey('capture-apps'),
      icon: Icons.apps_outlined,
      title: '允许的应用',
      detail: allowed == null ? '正在读取…' : allowedSummary(allowed, {for (final a in apps) a.package: a.label}),
      // 名单没取到就别让点：拿空名单打开，一保存就把原来的全清了。
      onTap: allowed == null ? null : () => _editAllowed(allowed),
    );
  }

  Widget _rulesRow() {
    final count = ref.watch(ledgerProvider).valueOrNull?.rules.length ?? 0;
    return _EntryRow(
      key: const ValueKey('capture-rules'),
      icon: Icons.rule_outlined,
      title: '识别规则',
      detail: count == 0 ? '指定某个商户固定归到哪个类别、板块' : '$count 条，比自动识别优先',
      onTap: () => context.push('/settings/rules'),
    );
  }

  Widget? _miuiRow(CapturePlatform platform) {
    final device = ref.watch(deviceInfoProvider).valueOrNull;
    if (device == null || !device.isMiui) return null;
    return _EntryRow(
      icon: Icons.battery_saver_outlined,
      title: '后台保活（MIUI）',
      detail: '允许「自启动」，省电策略选「无限制」，否则系统会悄悄停掉监听',
      onTap: () async {
        final opened = await platform.openAutoStartSettings();
        if (opened == 'app_details') _toast('没找到 MIUI 的自启动页，已打开应用详情');
      },
    );
  }

  /// 装好之后基本不动的参数，折成一行；摘要就是现在的设置。
  Widget _advanced(bool supported) {
    final theme = Theme.of(context);
    final settings = ref.watch(settingsProvider);
    final ledger = ref.watch(ledgerProvider).valueOrNull;
    final isAdmin = ref.watch(sessionProvider)?.me.isAdmin ?? false;
    final capture = settings.valueOrNull?.capture ?? const CaptureSettings();
    final threshold = _threshold ?? capture.autoConfirmThreshold.clamp(0.5, 0.95);
    final canEdit = isAdmin && !_savingSettings;
    final funds = ledger?.activeFunds ?? const <Fund>[];
    final accounts = ledger?.activeAccounts ?? const <Account>[];
    // 一个能用的渠道时没得选；一个都没有时那一行是「先配一个」。
    final channels = usableAiProviders(ref);
    final error = _settingsError;

    return MoreSection(
      key: const ValueKey('capture-advanced'),
      icon: Icons.tune,
      title: '高级',
      summary: settings.hasValue
          ? '可信度 ${(threshold * 100).round()}% 以上直接入账、AI 兜底${_aiTriggerLabels[capture.aiTrigger] ?? '关闭'}'
          : '直接入账的可信度、默认板块和账户、AI 兜底',
      children: [
        if (!isAdmin) _note('只有管理员能改识别设置。', theme.textTheme.bodySmall),
        if (error != null)
          _note(error, theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.error)),
        ListTile(
          title: const Text('可信度多高才直接入账'),
          subtitle: const Text('不到这个数的先进「待确认」'),
          trailing: Text('${(threshold * 100).round()}%', style: theme.textTheme.titleMedium),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
          child: Slider(
            value: threshold,
            min: 0.5,
            max: 0.95,
            divisions: 9,
            label: '${(threshold * 100).round()}%',
            onChanged: canEdit ? (v) => setState(() => _threshold = v) : null,
            onChangeEnd: canEdit
                ? (v) => _patchCapture({'autoConfirmThreshold': double.parse(v.toStringAsFixed(2))})
                : null,
          ),
        ),
        _SelectRow(
          title: '默认板块',
          detail: '拿不准归哪个板块时用它',
          value: funds.any((f) => f.id == capture.defaultFundId) ? capture.defaultFundId : null,
          options: [(null, '自动'), for (final f in funds) (f.id, f.name)],
          onChanged: canEdit ? (v) => _patchCapture({'defaultFundId': v}) : null,
        ),
        _SelectRow(
          title: '默认账户',
          detail: '看不出是哪个账户时用它；没登记过的卡除外',
          value: accounts.any((a) => a.id == capture.defaultAccountId) ? capture.defaultAccountId : null,
          options: [(null, '不指定'), for (final a in accounts) (a.id, a.name)],
          onChanged: canEdit ? (v) => _patchCapture({'defaultAccountId': v}) : null,
        ),
        _SelectRow(
          key: const ValueKey('capture-ai-trigger'),
          title: 'AI 兜底',
          detail: switch (capture.aiTrigger) {
            'manual' => '拿不准时只提示；在通知「修改…」里回「AI」或「再想想」才调用',
            'auto' => '拿不准就问一次 AI；本地识别最近够准时自动跳过',
            _ => '只用规则和本机的识别，不调用 AI',
          },
          value: capture.aiTrigger,
          options: [for (final e in _aiTriggerLabels.entries) (e.key, e.value)],
          onChanged: canEdit ? (v) => _patchCapture({'aiTrigger': v}) : null,
        ),
        if (capture.aiTrigger != 'off') ...[
          SwitchListTile(
            title: const Text('AI 结果可以自动入账'),
            subtitle: const Text('关着时，AI 判断的一律先进「待确认」'),
            value: capture.aiAutoConfirm,
            onChanged: canEdit ? (v) => _patchCapture({'aiAutoConfirm': v}) : null,
          ),
          if (channels != null && channels.length != 1)
            // AiProviderChip 里是 Flexible + Row，塞进 ListTile.trailing 会让 ListTile 去问它的固有宽度、
            // 算出 infinity 触发断言，只能让它当 Row 里的 Flexible。
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding, vertical: 4),
              child: Row(
                children: [
                  const Expanded(child: Text('用哪个 AI 渠道')),
                  const SizedBox(width: 8),
                  Flexible(
                    child: IgnorePointer(
                      ignoring: !canEdit,
                      child: AiProviderChip(
                        providerId: capture.aiProviderId,
                        onChanged: (id) => _patchCapture({'aiProviderId': id}),
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
        ?_accuracyPanel(),
        ..._dryRunSection(ledger),
        if (supported && kDebugMode)
          ListTile(
            title: const Text('发送测试通知'),
            subtitle: const Text('只在调试构建里有：从本机发一条假的支付宝支出通知，走一遍完整管线'),
            trailing: const Icon(Icons.chevron_right, size: 20),
            onTap: _sendTestNotification,
          ),
      ],
    );
  }

  static const Map<String, String> _aiTriggerLabels = {'off': '关闭', 'manual': '手动', 'auto': '自动'};

  Widget _note(String text, TextStyle? style) => Padding(
    padding: const EdgeInsets.fromLTRB(LedgerLayout.pagePadding, 4, LedgerLayout.pagePadding, 4),
    child: Text(text, style: style),
  );

  /// 「高级」里的小标题：上面空得比下面多，归下面那一段。
  Widget _subhead(String text) => Padding(
    padding: const EdgeInsets.fromLTRB(
      LedgerLayout.pagePadding,
      LedgerLayout.groupGap,
      LedgerLayout.pagePadding,
      LedgerLayout.itemGap,
    ),
    child: Text(text, style: Theme.of(context).textTheme.labelLarge),
  );

  /// 「最近这个来源准不准」的只读小面板；一条样本都没有的来源不显示，样本不够的照实说，
  /// 免得拿一个「3 次 3 中」的数字唬人。
  Widget? _accuracyPanel() {
    final theme = Theme.of(context);
    final stats = ref.watch(accuracyStatsProvider).valueOrNull;
    if (stats == null) return null;
    const rows = [
      ('本地规则', AccuracySource.rule),
      ('商户记忆', AccuracySource.memory),
      ('本地模型', AccuracySource.nb),
      ('AI 兜底', AccuracySource.ai),
    ];
    final visible = [
      for (final row in rows)
        if (stats.sampleCountOf(row.$2) > 0) row,
    ];
    if (visible.isEmpty) return null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _subhead('最近识别情况'),
        for (final row in visible)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding, vertical: 2),
            child: Row(
              children: [
                SizedBox(width: 72, child: Text(row.$1, style: theme.textTheme.bodySmall)),
                Expanded(child: Text(_hitRateLabel(stats, row.$2), style: theme.textTheme.bodySmall)),
              ],
            ),
          ),
      ],
    );
  }

  String _hitRateLabel(AccuracyStats stats, AccuracySource source) {
    final count = stats.sampleCountOf(source);
    final rate = stats.hitRateOf(source);
    if (rate == null) return '样本还不够（$count/${AccuracyStats.minSamples}）';
    return '${(rate * 100).round()}% 准 · 最近 $count 次';
  }

  /// 粘一条通知看会记成什么样：改完规则、阈值拿它试，不用真去花一笔钱。
  List<Widget> _dryRunSection(LedgerData? ledger) {
    final result = _dryResult;
    return [
      _subhead('试一条通知'),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            DropdownButtonFormField<_DrySource>(
              value: _drySource,
              decoration: const InputDecoration(labelText: '来源'),
              items: [
                for (final s in _DrySource.all) DropdownMenuItem(value: s, child: Text(s.label)),
              ],
              onChanged: (v) => setState(() => _drySource = v ?? _drySource),
            ),
            const SizedBox(height: LedgerLayout.itemGap),
            TextField(
              controller: _dryText,
              minLines: 2,
              maxLines: 5,
              decoration: const InputDecoration(
                labelText: '通知正文',
                hintText: '粘贴一条支付通知，比如：你有一笔35.00元的支出，来自美团',
              ),
            ),
            const SizedBox(height: LedgerLayout.itemGap),
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton.tonal(
                onPressed: _dryBusy ? null : _runDryRun,
                child: const Text('看看会怎么记'),
              ),
            ),
          ],
        ),
      ),
      if (result != null) ...[
        const SizedBox(height: LedgerLayout.itemGap),
        DryRunResultPanel(result: result, ledger: ledger),
      ],
      const SizedBox(height: LedgerLayout.itemGap),
    ];
  }

  Widget _recentSection() {
    final recent = ref.watch(recentCapturesProvider);
    final apps = ref.watch(installedAppsProvider).valueOrNull ?? const <InstalledApp>[];
    final labels = {for (final a in apps) a.package: a.label};
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SectionHeader(
          '最近捕获',
          actionLabel: (recent.valueOrNull?.isNotEmpty ?? false) ? '清空' : null,
          onAction: () async {
            final store = await ref.read(captureStoreProvider.future);
            await store.clearRecent();
            ref.invalidate(recentCapturesProvider);
          },
        ),
        AsyncValueView(
          value: recent,
          loading: const SkeletonList(rows: 3),
          onRetry: () => ref.invalidate(recentCapturesProvider),
          data: (entries) {
            if (entries.isEmpty) {
              return const EmptyState(
                compact: true,
                title: '还没有捕获记录',
                message: '支付通知一到，记成了什么会列在这里。',
              );
            }
            return Column(
              children: [
                for (final e in entries)
                  CaptureRecentTile(
                    entry: e,
                    appLabel: appLabelFor(e.package, labels),
                    onTap: e.transactionId == null
                        ? null
                        : () => context.push('/transactions/${e.transactionId}'),
                  ),
              ],
            );
          },
        ),
      ],
    );
  }

  /// iOS 没有通知监听，入口是分享扩展 / 快捷指令 / 剪贴板。
  Widget _iosImportSection() {
    final theme = Theme.of(context);
    final outcome = _clipboardOutcome;
    final txId = _clipboardTxId;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SectionHeader('导入'),
        ListTile(
          leading: const Icon(Icons.content_paste_go_outlined),
          title: const Text('从剪贴板导入'),
          subtitle: const Text('先复制支付通知或短信里的文字，再点这里'),
          trailing: _importing
              ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.chevron_right, size: 20),
          onTap: _importing ? null : _importClipboard,
        ),
        if (outcome != null)
          Container(
            margin: const EdgeInsets.fromLTRB(LedgerLayout.pagePadding, 4, LedgerLayout.pagePadding, 8),
            padding: const EdgeInsets.all(LedgerLayout.pagePadding),
            decoration: BoxDecoration(
              color: LedgerColors.of(context).surface2,
              borderRadius: BorderRadius.circular(LedgerShapes.card),
              border: Border.all(color: theme.colorScheme.outlineVariant),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    DecisionChip(outcome.decision.name),
                    const SizedBox(width: 8),
                    Expanded(child: Text(outcome.title, style: theme.textTheme.titleMedium)),
                  ],
                ),
                const SizedBox(height: 4),
                Text(outcome.body, style: theme.textTheme.bodySmall),
                if (txId != null) ...[
                  const SizedBox(height: LedgerLayout.itemGap),
                  Align(
                    alignment: Alignment.centerRight,
                    child: FilledButton.tonal(
                      onPressed: () => context.push('/transactions/$txId'),
                      child: const Text('打开'),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ListTile(
          leading: const Icon(Icons.ios_share_outlined),
          title: const Text('分享扩展与快捷指令'),
          subtitle: Text.rich(
            TextSpan(
              children: [
                const TextSpan(text: '在支付 App 的分享面板里选「发送到家账」，或用快捷指令「记一笔」把文字送进来；配置步骤见 '),
                TextSpan(
                  text: 'docs/ios.md',
                  style: TextStyle(
                    color: theme.colorScheme.primary,
                    decoration: TextDecoration.underline,
                  ),
                ),
              ],
            ),
          ),
          onTap: () => _toast('说明在仓库的 docs/ios.md'),
        ),
      ],
    );
  }
}

/// 「标题 + 一行说明 + ›」的入口行。
class _EntryRow extends StatelessWidget {
  const _EntryRow({super.key, required this.icon, required this.title, required this.detail, required this.onTap});

  final IconData icon;
  final String title;
  final String detail;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => ListTile(
    leading: Icon(icon),
    title: Text(title),
    subtitle: Text(detail),
    trailing: const Icon(Icons.chevron_right, size: 20),
    onTap: onTap,
  );
}

/// 「高级」里的单选：说明在左，现在的值在右边直接换。
class _SelectRow extends StatelessWidget {
  const _SelectRow({
    super.key,
    required this.title,
    required this.detail,
    required this.value,
    required this.options,
    required this.onChanged,
  });

  final String title;
  final String detail;
  final String? value;
  final List<(String?, String)> options;
  final ValueChanged<String?>? onChanged;

  @override
  Widget build(BuildContext context) => ListTile(
    title: Text(title),
    subtitle: Text(detail),
    trailing: DropdownButton<String?>(
      value: value,
      underline: const SizedBox.shrink(),
      items: [for (final (id, label) in options) DropdownMenuItem<String?>(value: id, child: Text(label))],
      onChanged: onChanged,
    ),
  );
}
