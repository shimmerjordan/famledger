import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/update/app_update.dart';

/// 弹更新弹窗。由 [StartupWiring] 在状态走到 prompt 时弹（开屏顺带查、或「关于」页手动查），
/// 弹窗自己盯着状态：下载画进度，装好了（状态回 idle）自己关。
Future<void> showAppUpdateDialog(BuildContext context) => showDialog<void>(
  context: context,
  builder: (_) => const AppUpdateDialog(),
);

class AppUpdateDialog extends ConsumerWidget {
  const AppUpdateDialog({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(appUpdateProvider);
    final info = state.info;
    // 状态回到 idle（稍后 / 忽略 / 安装器接手）就收起弹窗。
    ref.listen(appUpdateProvider, (prev, next) {
      if (next.phase == AppUpdatePhase.idle && prev?.phase != AppUpdatePhase.idle) {
        Navigator.of(context).pop();
      }
    });
    if (info == null) return const SizedBox.shrink();

    final theme = Theme.of(context);
    final busy = state.phase == AppUpdatePhase.downloading || state.phase == AppUpdatePhase.installing;
    final sizeMb = info.size > 0 ? '${(info.size / (1024 * 1024)).toStringAsFixed(1)} MB' : '';

    return AlertDialog(
      title: Text('发现新版本 ${info.version}'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (info.notes.isNotEmpty)
              Flexible(
                child: SingleChildScrollView(
                  child: Text(info.notes, style: theme.textTheme.bodyMedium),
                ),
              ),
            if (state.phase == AppUpdatePhase.downloading) ...[
              const SizedBox(height: 16),
              LinearProgressIndicator(value: state.progress > 0 ? state.progress : null),
              const SizedBox(height: 8),
              Text(
                '正在下载${sizeMb.isEmpty ? '' : '（$sizeMb）'}… ${(state.progress * 100).round()}%',
                style: theme.textTheme.bodySmall,
              ),
            ],
            if (state.phase == AppUpdatePhase.installing) ...[
              const SizedBox(height: 16),
              const LinearProgressIndicator(),
              const SizedBox(height: 8),
              Text('下载完了，正在核对安装包…', style: theme.textTheme.bodySmall),
            ],
            if (state.error != null) ...[
              const SizedBox(height: 12),
              Text(
                state.error!,
                style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: busy ? null : () => ref.read(appUpdateProvider.notifier).skipVersion(),
          child: const Text('忽略此版本'),
        ),
        TextButton(
          onPressed: busy ? null : () => ref.read(appUpdateProvider.notifier).later(),
          child: const Text('稍后'),
        ),
        FilledButton(
          onPressed: busy
              ? null
              : () => ref.read(appUpdateProvider.notifier).downloadAndInstall(),
          child: Text(state.error != null ? '重试' : '更新'),
        ),
      ],
    );
  }
}
