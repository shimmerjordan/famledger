import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../data/models/models.dart';
import '../perk_import/perk_import_providers.dart';
import '../settings/account_form.dart';
import 'assets_page.dart';

/// 资产页各段的「新建」：按钮上的字、全称（tooltip、读屏）、点了做什么。
///
/// 手机上它是外壳右下角那颗按钮（[AssetsAddFab]，app/shell.dart），有导航轨的宽度在资产页顶栏
/// （[AssetsAddButton]）：一屏只有一个加号，加的就是眼前这一段的东西。
({String label, String tooltip, VoidCallback run}) _addFor(BuildContext context, int tab) => switch (tab) {
  AssetsPage.investTab => (label: '添加理财', tooltip: '添加理财', run: () => showInvestAddSheet(context)),
  AssetsPage.debtsTab => (label: '记债务', tooltip: '记一笔债务', run: () => context.push('/assets/debts/new')),
  AssetsPage.perksTab => (label: '记会员卡', tooltip: '记一张会员卡', run: () => showPerkAddSheet(context)),
  _ => (label: '记物品', tooltip: '记一件物品', run: () => context.push('/assets/items/new')),
};

/// 顶栏里的「新建」（≥ 600 宽）。
class AssetsAddButton extends StatelessWidget {
  const AssetsAddButton({super.key, required this.tab});

  final int tab;

  @override
  Widget build(BuildContext context) {
    final add = _addFor(context, tab);
    return Tooltip(
      message: add.tooltip,
      child: TextButton.icon(onPressed: add.run, icon: const Icon(Icons.add, size: 20), label: Text(add.label)),
    );
  }
}

/// 右下角的「新建」（手机）。带着字：别的页这个位置是「记一笔」，光一个加号分不清。
class AssetsAddFab extends StatelessWidget {
  const AssetsAddFab({super.key, required this.tab});

  final int tab;

  @override
  Widget build(BuildContext context) {
    final add = _addFor(context, tab);
    return FloatingActionButton.extended(
      // 从别的 tab 切过来时它和「记一笔」会同时在场一小会儿，两个都用默认 Hero 标签的话这时打开子页会撞上。
      heroTag: null,
      onPressed: add.run,
      tooltip: add.tooltip,
      icon: const Icon(Icons.add),
      label: Text(add.label),
    );
  }
}

/// 会员权益段的「新建」（spec §6）：先给智能导入（粘贴权益说明，AI 拆成卡和权益），再给手动记一张。
Future<void> showPerkAddSheet(BuildContext context) => showModalBottomSheet<void>(
  useRootNavigator: true,
  context: context,
  showDragHandle: true,
  useSafeArea: true,
  builder: (sheet) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      ListTile(
        key: const ValueKey('perks-add-ai'),
        leading: const Icon(Icons.auto_awesome_outlined),
        title: const Text('智能导入'),
        subtitle: const Text('粘贴 88VIP、PLUS 这类权益说明，AI 帮你拆成卡和权益，导入前能逐条改'),
        onTap: () {
          Navigator.of(sheet).pop();
          context.push(perkImportLocation(want: ImportWant.virtual));
        },
      ),
      ListTile(
        key: const ValueKey('perks-add-manual'),
        leading: const Icon(Icons.edit_outlined),
        title: const Text('手动记一张'),
        onTap: () {
          Navigator.of(sheet).pop();
          context.push('/assets/memberships/new');
        },
      ),
      const SizedBox(height: 16),
    ],
  ),
);

/// 理财段的「新建」：记一笔理财（基金、定期、活期……逐笔记），或新建一个股票账户（股票按整户市值记）。
Future<void> showInvestAddSheet(BuildContext context) => showModalBottomSheet<void>(
  useRootNavigator: true,
  context: context,
  showDragHandle: true,
  useSafeArea: true,
  builder: (sheet) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      ListTile(
        key: const ValueKey('invest-add-holding'),
        leading: const Icon(Icons.savings_outlined),
        title: const Text('记一笔理财'),
        subtitle: const Text('基金、定期、活期、保险存单……一笔一笔记'),
        onTap: () {
          Navigator.of(sheet).pop();
          context.push('/assets/holdings/new');
        },
      ),
      ListTile(
        key: const ValueKey('invest-add-stock'),
        leading: const Icon(Icons.show_chart),
        title: const Text('新建股票账户'),
        subtitle: const Text('股票不逐只记：整户记一个市值，转进转出记转账'),
        onTap: () {
          Navigator.of(sheet).pop();
          showAccountForm(context, initialKind: Account.kindStock);
        },
      ),
      const SizedBox(height: 16),
    ],
  ),
);
