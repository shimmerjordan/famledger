import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/api/api_client.dart';
import '../ui/widgets/widgets.dart';
import 'providers.dart';

/// 主数据一次都没同步下来之前，页面上的「空」不是真的空：刚登录、刚换了服务器，
/// 别一进来就说「还没有板块」「这笔债务已经不在了」。
///
/// 正在同步画骨架；没同步成，一屏只说一次原因和怎么办（连不上的，[LedgerController] 自己隔几秒再试）。
/// 同步过的（哪怕现在断着网）直接放行。
class LedgerGate extends ConsumerWidget {
  const LedgerGate({super.key, this.enabled = true, required this.child});

  /// 不靠主数据的页面不拦（见 [needs]）。
  final bool enabled;
  final Widget child;

  /// 连不上的时候正要去这几页看原因、换地址，拦了就没路走了。
  static const Set<String> _open = {
    '/settings',
    '/settings/server',
    '/settings/about',
    '/settings/backup',
    '/settings/ai',
  };

  /// 这个地址的页面要不要等主数据。
  static bool needs(String location) => !_open.contains(Uri.parse(location).path);

  Future<void> _retry(WidgetRef ref) async {
    try {
      await ref.read(ledgerProvider.notifier).sync();
    } catch (_) {
      // 原因记在 ledgerSyncErrorProvider 里，这一页会照着重画。
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!enabled) return child;
    final neverSynced = ledgerProvider.select((v) => v.valueOrNull?.neverSynced ?? false);
    // 刚通：之前没取到的统计跟着重来。
    ref.listen(neverSynced, (was, blank) {
      if (was == true && !blank) ref.invalidate(statsProvider);
    });
    final blank = ref.watch(neverSynced);
    if (!blank) return child;
    final error = ref.watch(ledgerSyncErrorProvider);
    return Scaffold(
      appBar: AppBar(),
      body: error == null
          ? const SkeletonList(rows: 6)
          : EmptyState(
              icon: Icons.cloud_off_outlined,
              title: '账本还没同步下来',
              message: error is ApiException && error.isNetwork
                  ? '连不上服务器。看看网络和服务器，通了会自己接上。'
                  : '${describeError(error)}。再试一次看看。',
              actionLabel: '重试',
              onAction: () => _retry(ref),
            ),
    );
  }
}
