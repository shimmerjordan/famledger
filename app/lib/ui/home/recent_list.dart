import 'package:flutter/material.dart';

import '../../data/models/models.dart';
import '../../data/repos/ledger_repo.dart';
import '../transactions/tx_tile.dart';
import '../widgets/widgets.dart';

/// 首页「最近流水」：就是账单页那一行，只是不分组、不翻页。
class RecentList extends StatelessWidget {
  const RecentList({
    super.key,
    required this.items,
    required this.onTap,
    required this.onAdd,
    required this.onImport,
    this.ledger,
  });

  final List<Transaction> items;
  final LedgerData? ledger;
  final void Function(Transaction tx) onTap;
  final VoidCallback onAdd;
  final VoidCallback onImport;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) {
      return EmptyState(
        title: '这个月还没有流水',
        message: '记一笔，或者把支付宝、微信的账单文件一次导进来。',
        icon: Icons.receipt_long_outlined,
        actionLabel: '记一笔',
        onAction: onAdd,
        secondaryLabel: '导入账单',
        onSecondary: onImport,
      );
    }
    return Column(
      children: [
        for (final tx in items)
          TxTile(tx: tx, ledger: ledger, dated: true, onTap: () => onTap(tx)),
      ],
    );
  }
}
