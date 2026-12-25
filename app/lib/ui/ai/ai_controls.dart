import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../core/dates.dart';
import '../../data/models/models.dart';
import '../../data/repos/ai_repo.dart';
import '../widgets/widgets.dart';

/// 能用的 AI 渠道；还没取回来、取不到都是 null——那是「不知道」，别当成一个都没有。
List<AiProvider>? usableAiProviders(WidgetRef ref) =>
    ref.watch(aiProvidersProvider).valueOrNull?.where((p) => p.enabled).toList();

/// 对话、月报顶上那一行：说的是哪个月；能用的渠道不止一个时才多一个渠道选择。
class AiContextBar extends ConsumerWidget {
  const AiContextBar({
    super.key,
    required this.month,
    required this.onMonth,
    required this.providerId,
    required this.onProvider,
  });

  final String month;
  final ValueChanged<String> onMonth;
  final String? providerId;
  final ValueChanged<String?> onProvider;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
    child: Row(
      children: [
        AiMonthChip(month: month, onChanged: onMonth),
        if ((usableAiProviders(ref)?.length ?? 0) > 1) ...[
          const SizedBox(width: 8),
          Flexible(child: AiProviderChip(providerId: providerId, onChanged: onProvider)),
        ],
      ],
    ),
  );
}

/// 一个能用的渠道都没有：对话、月报整页换成这一句，不摆按了也没用的按钮和输入框。
class AiNoChannel extends ConsumerWidget {
  const AiNoChannel({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // 渠道只有管理员能加。
    final admin = ref.watch(sessionProvider)?.me.isAdmin ?? false;
    return EmptyState(
      icon: Icons.auto_awesome_outlined,
      title: '还没有 AI 渠道',
      message: admin ? '加一个，就能问账、写月报。' : '让管理员在「AI 渠道」里加一个，就能问账、写月报。',
      actionLabel: admin ? '添加渠道' : null,
      onAction: admin ? () => context.push('/settings/ai') : null,
    );
  }
}

/// 对话/月报共用的月份芯片：点开选最近 12 个月。
class AiMonthChip extends StatelessWidget {
  const AiMonthChip({super.key, required this.month, required this.onChanged});

  final String month;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final now = Dates.currentMonth();
    return PopupMenuButton<String>(
      tooltip: '选择月份',
      onSelected: onChanged,
      itemBuilder: (context) => [
        for (var i = 0; i < 12; i++)
          PopupMenuItem(
            value: Dates.shiftMonth(now, -i),
            child: Text(Dates.monthLabel(Dates.shiftMonth(now, -i))),
          ),
      ],
      child: _ChipSurface(
        icon: Icons.calendar_month_outlined,
        label: Dates.monthLabel(month),
      ),
    );
  }
}

/// AI 渠道选择：默认那个会标出来；一个都没配就引到设置页去配。
class AiProviderChip extends ConsumerWidget {
  const AiProviderChip({
    super.key,
    required this.providerId,
    required this.onChanged,
  });

  /// null = 用服务端的默认渠道。
  final String? providerId;
  final ValueChanged<String?> onChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final providers = ref.watch(aiProvidersProvider);
    return providers.when(
      loading: () => const _ChipSurface(
        icon: Icons.smart_toy_outlined,
        label: '渠道加载中',
        muted: true,
      ),
      error: (error, _) => InkWell(
        onTap: () => context.push('/settings/ai'),
        borderRadius: BorderRadius.circular(LedgerShapes.chip),
        child: const _ChipSurface(
          icon: Icons.smart_toy_outlined,
          label: '渠道读不到',
          muted: true,
        ),
      ),
      data: (list) {
        final enabled = list.where((p) => p.enabled).toList();
        if (enabled.isEmpty) {
          return InkWell(
            onTap: () => context.push('/settings/ai'),
            borderRadius: BorderRadius.circular(LedgerShapes.chip),
            child: const _ChipSurface(
              icon: Icons.add,
              label: '先配一个 AI 渠道',
            ),
          );
        }
        final current = providerId == null
            ? defaultProviderOf(enabled)
            : enabled.where((p) => p.id == providerId).firstOrNull ??
                  defaultProviderOf(enabled);
        return PopupMenuButton<String>(
          tooltip: '选择 AI 渠道',
          onSelected: onChanged,
          itemBuilder: (context) => [
            for (final p in enabled)
              PopupMenuItem(
                value: p.id,
                child: Row(
                  children: [
                    Expanded(child: Text(p.isDefault ? '${p.name}（默认）' : p.name)),
                    if (p.id == current?.id)
                      const Icon(Icons.check, size: 18),
                  ],
                ),
              ),
          ],
          child: _ChipSurface(
            icon: Icons.smart_toy_outlined,
            label: current?.name ?? '默认渠道',
          ),
        );
      },
    );
  }
}

/// 芯片的外观（8 圆角 + 1px 边线），外面套 48dp 的点击区。
class _ChipSurface extends StatelessWidget {
  const _ChipSurface({required this.icon, required this.label, this.muted = false});

  final IconData icon;
  final String label;
  final bool muted;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = muted
        ? theme.colorScheme.onSurfaceVariant
        : theme.colorScheme.onSurface;
    return Container(
      height: 48,
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(LedgerShapes.chip),
          border: Border.all(color: theme.colorScheme.outline),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 16, color: color),
            const SizedBox(width: 6),
            // 渠道名可能很长，宽度不够就省略号，别让整行溢出。
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium?.copyWith(color: color),
              ),
            ),
            Icon(Icons.arrow_drop_down, size: 18, color: color),
          ],
        ),
      ),
    );
  }
}
