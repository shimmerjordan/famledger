import 'package:flutter/material.dart';

import '../../app/theme.dart';

/// 连不上服务器、拿本机那份顶着时，页面顶上的一行。一屏只说这一次：下面各段不再各报各的错。
class OfflineNotice extends StatelessWidget {
  const OfflineNotice({super.key, this.what = '数据', this.onRetry});

  /// 显示的是上次同步的什么：「数据」「账单」。
  final String what;

  /// 桌面没有下拉刷新，得有个能点的「重试」。
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final onSurface = theme.colorScheme.onSurface;
    return Container(
      width: double.infinity,
      color: LedgerColors.of(context).warningContainer,
      padding: onRetry == null
          ? const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding, vertical: 8)
          : const EdgeInsets.only(left: LedgerLayout.pagePadding, right: 4),
      child: Row(
        children: [
          Icon(Icons.cloud_off_outlined, size: 18, color: onSurface),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '连不上服务器，显示的是上次同步的$what',
              style: theme.textTheme.bodySmall?.copyWith(color: onSurface),
            ),
          ),
          if (onRetry != null) TextButton(onPressed: onRetry, child: const Text('重试')),
        ],
      ),
    );
  }
}
