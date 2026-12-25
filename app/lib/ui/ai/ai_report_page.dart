import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/theme.dart';
import '../../core/dates.dart';
import '../../data/models/models.dart';
import '../../data/repos/ai_repo.dart';
import '../widgets/widgets.dart';
import 'ai_controls.dart';
import 'simple_markdown.dart';

/// AI 月报：打开就是这个月写好的那份；没写过才问要不要写。流式写出来，服务端存着，以前的随时翻。
class AiReportPage extends ConsumerStatefulWidget {
  const AiReportPage({super.key, this.month, this.writeNow = false});

  /// 路由 `extra` 传这个 = 进来就写（见 [writeNow]）。
  static const String write = 'write';

  /// `YYYY-MM`；null = 当月。
  final String? month;

  /// 是从「写一份…的月报」点进来的：这个月还没有就直接开始写；已经有了就给看那份，不重写。
  final bool writeNow;

  @override
  ConsumerState<AiReportPage> createState() => _AiReportPageState();
}

class _AiReportPageState extends ConsumerState<AiReportPage> {
  late String _month = widget.month ?? Dates.currentMonth();
  String? _providerId;
  StreamSubscription<String>? _sub;

  /// 正在写的（或者没写完、没存下来的）那份；存好了就清掉，改从列表里拿。
  String _text = '';
  bool _finished = false;
  String? _error;

  bool get _isStreaming => _sub != null;

  @override
  void initState() {
    super.initState();
    if (widget.writeNow) WidgetsBinding.instance.addPostFrameCallback((_) => _writeIfMissing());
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  Future<void> _writeIfMissing() async {
    final month = _month;
    try {
      final reports = ref.read(aiReportsProvider(month).future);
      final providers = ref.read(aiProvidersProvider.future);
      if ((await reports).isNotEmpty || !(await providers).any((p) => p.enabled)) return;
    } catch (_) {
      return; // 读不到时页面上自己会说，不接着写。
    }
    if (mounted && month == _month) _generate();
  }

  void _generate() {
    if (_isStreaming) return;
    final month = _month;
    setState(() {
      _text = '';
      _finished = false;
      _error = null;
    });
    final stream = ref.read(aiRepoProvider).report(month, providerId: _providerId);
    _sub = stream.listen(
      (delta) => setState(() => _text += delta),
      onError: (Object error) {
        if (!mounted) return;
        setState(() {
          _error = describeError(error);
          _sub = null;
        });
      },
      onDone: () {
        if (!mounted) return;
        setState(() {
          _sub = null;
          _finished = true;
        });
        unawaited(_showSaved(month));
      },
      cancelOnError: true,
    );
  }

  /// 服务端写完就存下了：重取列表，换成存下来的那份（带时间）。没存上就留着手里这份。
  Future<void> _showSaved(String month) async {
    final written = _text.trim();
    ref.invalidate(aiReportsProvider(month));
    try {
      final reports = await ref.read(aiReportsProvider(month).future);
      if (!mounted || month != _month || _isStreaming) return;
      if (reports.isNotEmpty && reports.first.content.trim() == written) setState(() => _text = '');
    } catch (_) {
      // 列表没取回来：手里这份还在屏幕上。
    }
  }

  void _stop() {
    _sub?.cancel();
    setState(() => _sub = null);
  }

  /// 换月份：正在写的是上个月的，必须停掉再清空，
  /// 否则迟到的 delta 会接着写到新月份下面。
  void _changeMonth(String month) {
    if (month == _month) return;
    _sub?.cancel();
    setState(() {
      _sub = null;
      _month = month;
      _text = '';
      _error = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final reports = ref.watch(aiReportsProvider(_month));
    final noChannel = usableAiProviders(ref)?.isEmpty ?? false;
    final items = reports.valueOrNull ?? const <AiReport>[];
    final writing = _isStreaming || _text.isNotEmpty;
    // 手里没有正在写的，就把最新一份摊开；其余的收在下面。
    final latest = writing ? null : items.firstOrNull;
    final older = latest == null ? items : items.skip(1).toList();

    return Scaffold(
      appBar: AppBar(title: const Text('AI 月报')),
      body: ReadableListView(
        padding: const EdgeInsets.only(bottom: 32),
        children: [
          AiContextBar(
            month: _month,
            onMonth: _changeMonth,
            providerId: _providerId,
            onProvider: (id) => setState(() => _providerId = id),
          ),
          if (_error != null)
            InlineError(
              message: _error!,
              onRetry: _generate,
              padding: const EdgeInsets.fromLTRB(LedgerLayout.pagePadding, 8, LedgerLayout.pagePadding, 0),
            ),
          if (_isStreaming)
            _Article(
              status: '正在写…',
              actionLabel: '停止',
              onAction: _stop,
              content: _text,
              caret: true,
            )
          else if (_text.isNotEmpty)
            _Article(
              status: _finished ? '刚写好' : '没写完',
              // 出错时上面已经有「重试」了。
              actionLabel: _error == null ? '重新写' : null,
              onAction: _generate,
              content: _text,
            )
          else if (latest != null)
            _Article(
              status: latest.createdAt == null ? '' : '${Dates.dateTimeLabel(latest.createdAt!.toLocal())} 写的',
              actionLabel: '重新写',
              onAction: noChannel ? null : _generate,
              content: latest.content,
            )
          else if (_error == null)
            AsyncValueView<List<AiReport>>(
              value: reports,
              onRetry: () => ref.invalidate(aiReportsProvider(_month)),
              loading: const SkeletonList(rows: 4),
              data: (_) => noChannel
                  ? const AiNoChannel()
                  : EmptyState(
                      icon: Icons.article_outlined,
                      title: '${Dates.monthLabel(_month)}还没有月报',
                      message: '写好会存着，随时能翻回来看。',
                      actionLabel: '写一份',
                      onAction: _generate,
                    ),
            ),
          if (older.isNotEmpty) ...[
            const SizedBox(height: LedgerLayout.groupGap),
            const SectionHeader('以前写的'),
            for (final report in older) _Older(report: report),
          ],
        ],
      ),
    );
  }
}

/// 摊开的一份月报：一行「什么时候写的 + 能做什么」，下面是正文。
class _Article extends StatelessWidget {
  const _Article({
    required this.status,
    required this.actionLabel,
    required this.onAction,
    required this.content,
    this.caret = false,
  });

  final String status;

  /// null = 没有能做的。
  final String? actionLabel;
  final VoidCallback? onAction;
  final String content;
  final bool caret;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(status, style: Theme.of(context).textTheme.bodySmall),
              ),
            ),
            // 按钮的字和正文右边对齐。
            if (actionLabel != null)
              TextButton(
                onPressed: onAction,
                style: TextButton.styleFrom(padding: EdgeInsets.zero),
                child: Text(actionLabel!),
              ),
          ],
        ),
        SimpleMarkdown(content, caret: caret),
      ],
    ),
  );
}

/// 以前写的一份：折叠着，一行时间 + 一行摘要。
class _Older extends StatelessWidget {
  const _Older({required this.report});

  final AiReport report;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Theme(
      // 展开面板自带的分隔线会在深色下发灰，不要它。
      data: theme.copyWith(dividerColor: Colors.transparent),
      child: ExpansionTile(
        title: Text(
          report.createdAt == null ? Dates.monthLabel(report.month) : Dates.dateTimeLabel(report.createdAt!.toLocal()),
          style: theme.textTheme.titleMedium,
        ),
        subtitle: Text(
          _preview(report.content),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodySmall,
        ),
        childrenPadding: const EdgeInsets.fromLTRB(LedgerLayout.pagePadding, 0, LedgerLayout.pagePadding, 16),
        expandedCrossAxisAlignment: CrossAxisAlignment.start,
        children: [SimpleMarkdown(report.content)],
      ),
    );
  }

  /// 折叠时给一行摘要：去掉 Markdown 记号的第一句话。
  static String _preview(String content) {
    for (final line in content.split('\n')) {
      final text = line
          .replaceAll(RegExp(r'^[#>\-*\s]+'), '')
          .replaceAll('**', '')
          .trim();
      if (text.isNotEmpty) return text;
    }
    return '（空报告）';
  }
}
