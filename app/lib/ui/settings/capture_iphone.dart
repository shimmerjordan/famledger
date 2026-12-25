import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../core/dates.dart';
import '../../data/api/api_client.dart';
import '../../data/repos/inbox_repo.dart';
import '../../platform/capture_providers.dart';
import '../../platform/file_capture_store.dart';
import '../widgets/widgets.dart';
import 'capture_widgets.dart';

/// iPhone 上的自动记账：系统不让 App 读别的应用的通知，得在「快捷指令」里建一条自动化，把通知送到自己的收件地址。
/// 这里说连没连上、给地址、说怎么设。网页和 iOS 上都是它（在电脑上也能打开，照着在手机上设）。
class IphoneCapture extends ConsumerStatefulWidget {
  const IphoneCapture({super.key});

  @override
  ConsumerState<IphoneCapture> createState() => _IphoneCaptureState();
}

class _IphoneCaptureState extends ConsumerState<IphoneCapture> {
  /// 正在设的时候隔几秒看一眼：手机上一运行，开着的这一页自己就变了。收到过付款通知就不看了。
  late final Timer _watch;

  @override
  void initState() {
    super.initState();
    _watch = Timer.periodic(const Duration(seconds: 5), (_) {
      if (ref.read(inboxProvider).valueOrNull?.items.isEmpty ?? false) ref.invalidate(inboxProvider);
    });
  }

  @override
  void dispose() {
    _watch.cancel();
    super.dispose();
  }

  void _toast(String message) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _copy(Uri address) async {
    try {
      await Clipboard.setData(ClipboardData(text: '$address'));
      _toast('复制好了，到快捷指令里粘贴');
    } catch (_) {
      _toast('没复制成，换个浏览器打开再试');
    }
  }

  Future<void> _rotate() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('换一个收件地址？'),
        content: const Text('旧的马上作废。快捷指令里的网址也要换成新的，不然付款通知送不过来。'),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.of(context).pop(true), child: const Text('换一个')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await ref.read(inboxRepoProvider).rotate();
      ref.invalidate(inboxProvider);
      _toast('换好了，把新地址贴到快捷指令里');
    } catch (e) {
      _toast('没换成：${describeError(e)}');
    }
  }

  @override
  Widget build(BuildContext context) {
    final inbox = ref.watch(inboxProvider);
    final error = inbox.error;
    if (error is ApiException && error.status == 404) {
      return const CaptureStatusTile(title: 'iPhone 还不能自动记账', subtitle: '服务器还是旧版，升级以后就能设', ok: false);
    }
    return AsyncValueView(
      value: inbox,
      loading: const CaptureStatusTile(title: '自动记账', subtitle: '正在检查…', ok: false, pending: true),
      onRetry: () => ref.invalidate(inboxProvider),
      data: (inbox) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [_status(inbox), _address(inbox), _steps(inbox)],
      ),
    );
  }

  Widget _status(Inbox inbox) {
    final last = inbox.usedAt;
    if (last == null) {
      return const CaptureStatusTile(title: 'iPhone 还没连上', subtitle: '照下面设一次，付款通知一到就自己记下来', ok: false);
    }
    if (inbox.isSilent(DateTime.now())) {
      return CaptureStatusTile(
        title: '一个礼拜没动静了',
        subtitle: '上次收到是 ${Dates.dateTimeLabel(last)}。看看快捷指令里那条自动化还开着没有',
        ok: false,
      );
    }
    return inbox.items.isEmpty
        ? const CaptureStatusTile(title: '连上了', subtitle: '付一笔试试，几秒后就会出现在下面', ok: true)
        : CaptureStatusTile(
            title: 'iPhone 正在自动记账',
            subtitle: '最近一次 ${Dates.dateTimeLabel(last)}，拿不准的进「待确认」',
            ok: true,
          );
  }

  Widget _address(Inbox inbox) => ListTile(
    leading: const Icon(Icons.link),
    title: const Text('我的收件地址'),
    subtitle: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('${inbox.address}', maxLines: 1, overflow: TextOverflow.ellipsis),
        if (inbox.isHomeOnly)
          Text(
            '这是家里的地址，出了门送不到。用外网网址打开家账，再来复制',
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
      ],
    ),
    trailing: FilledButton.tonal(onPressed: () => _copy(inbox.address), child: const Text('复制')),
  );

  /// 照 iOS 27 的叫法写（docs/ios.md 有细一些的）。
  static const List<(String, String)> _howTo = [
    ('让通知显示出来', '「设置 › 通知」里，微信、支付宝、银行的「锁屏」或「通知中心」要勾上，「显示预览」选「始终」。只开「横幅」的不算。'),
    ('新建一条自动化', '「快捷指令 › 自动化」里新建，选「我收到通知时」，App 选微信，加一条筛选：标题包含「微信支付」。支付宝、银行、信息也各加一个，放在同一条里。'),
    ('把通知送过来', '加操作「获取 URL 内容」：网址粘贴上面的地址，方法选 POST，请求体选 JSON，加三项文本。app 填通知的「App 名称」，title 填「标题」，body 填「正文」。'),
    ('让它自己跑', '点开每个「我收到通知时」，关掉里面的「通知」；再到快捷指令的「隐私」里打开「锁定时允许运行」。'),
    ('手动运行一次', '问要不要连接时，选「始终允许」。这一页最上面变成「连上了」就好。'),
  ];

  Widget _steps(Inbox inbox) => MoreSection(
    key: const ValueKey('iphone-steps'),
    icon: Icons.format_list_numbered,
    title: '在 iPhone 上怎么设',
    summary: 'iOS 27 起可以，设一次就行',
    initiallyExpanded: inbox.usedAt == null,
    children: [
      for (final (i, (title, body)) in _howTo.indexed) _Step(number: i + 1, title: title, body: body),
      ListTile(
        contentPadding: const EdgeInsets.only(left: 56, right: LedgerLayout.pagePadding),
        title: const Text('换一个收件地址'),
        subtitle: const Text('只能往里送通知，看不到账。给别人看到了就换'),
        trailing: const Icon(Icons.chevron_right, size: 20),
        onTap: _rotate,
      ),
    ],
  );
}

class _Step extends StatelessWidget {
  const _Step({required this.number, required this.title, required this.body});

  final int number;
  final String title;
  final String body;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    // 数字和上下几行的图标、文字和它们的字头对齐。
    return Padding(
      padding: const EdgeInsets.fromLTRB(LedgerLayout.pagePadding, 4, LedgerLayout.pagePadding, LedgerLayout.itemGap),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(width: 24, child: Text('$number', textAlign: TextAlign.center, style: text.labelLarge)),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: text.labelLarge),
                const SizedBox(height: 2),
                Text(body, style: text.bodyMedium),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// iPhone 最近送来了什么、记成了什么；一条都没有就不出现。
class IphoneRecent extends ConsumerWidget {
  const IphoneRecent({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final items = ref.watch(inboxProvider).valueOrNull?.items ?? const <InboxItem>[];
    if (items.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: LedgerLayout.groupGap),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SectionHeader('最近收到'),
          for (final item in items)
            CaptureRecentTile(
              entry: CaptureLogEntry(at: item.at, package: item.app, title: item.title, body: '', decision: item.decision),
              appLabel: appLabelFor(item.app, const {}),
              onTap: item.transactionId == null ? null : () => context.push('/transactions/${item.transactionId}'),
            ),
        ],
      ),
    );
  }
}
