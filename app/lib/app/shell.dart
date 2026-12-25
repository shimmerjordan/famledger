import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../ui/assets/asset_routes.dart';
import '../ui/assets/assets_add.dart';
import '../ui/assets/assets_page.dart';
import 'ledger_gate.dart';
import 'page_frame.dart';
import 'theme.dart';

/// 底部导航/导航轨的五个目的地。
class ShellDestination {
  const ShellDestination({
    required this.path,
    required this.label,
    required this.icon,
    required this.selectedIcon,
  });

  final String path;
  final String label;
  final IconData icon;
  final IconData selectedIcon;
}

const List<ShellDestination> kShellDestinations = [
  ShellDestination(
    path: '/home',
    label: '首页',
    icon: Icons.home_outlined,
    selectedIcon: Icons.home,
  ),
  ShellDestination(
    path: '/transactions',
    label: '账单',
    icon: Icons.receipt_long_outlined,
    selectedIcon: Icons.receipt_long,
  ),
  // 基金（资金模块）、物品、理财、会员权益都在这一个 tab 里（ui/assets/assets_page.dart）。
  ShellDestination(
    path: '/assets',
    label: '资产',
    icon: Icons.savings_outlined,
    selectedIcon: Icons.savings,
  ),
  ShellDestination(
    path: '/analysis',
    label: '分析',
    icon: Icons.insights_outlined,
    selectedIcon: Icons.insights,
  ),
  ShellDestination(
    path: '/settings',
    label: '我的',
    icon: Icons.person_outline,
    selectedIcon: Icons.person,
  ),
];

/// 这个地址（可以带查询参数）落在某个底部 tab 上。去这种地址要用 go 切过去：从整屏页上 push 会
/// 再叠一个外壳（go_router 直接断言）；在外壳里 push 不会叠，但底栏高亮的还是原来那个 tab。
bool isShellLocation(String location) {
  final path = Uri.parse(location).path;
  return kShellDestinations.any((d) => d.path == path);
}

/// 屏宽档位：结构随宽度变，字号不变（DESIGN.md）。
enum WidthClass { compact, medium, expanded }

WidthClass widthClassOf(BuildContext context) =>
    widthClassFor(MediaQuery.sizeOf(context).width);

WidthClass widthClassFor(double width) {
  if (width < LedgerLayout.compact) return WidthClass.compact;
  if (width < LedgerLayout.medium) return WidthClass.medium;
  return WidthClass.expanded;
}

/// 自适应外壳：
/// - < 600：底部 NavigationBar + 右下角跟着页面走的 FAB（[_fab]）
/// - 600–839：NavigationRail（图标）+ 轨首 FAB
/// - ≥ 840：NavigationRail（展开标签）+ 轨首 FAB，内容限宽
///
/// 宽屏右侧栏由各页面自己用 [AdaptiveTwoPane] 排（内容因页而异，
/// 外壳不知道该放什么）。
class AdaptiveShell extends StatelessWidget {
  const AdaptiveShell({super.key, required this.navigationShell, this.location});

  final StatefulNavigationShell navigationShell;

  /// 当前地址：资产页在哪一段写在 `?tab=` 里，手机右下角的按钮跟着它走。
  final Uri? location;

  /// 「我的」不等主数据：连不上时正要去那里看原因、换服务器。
  Widget get _body => LedgerGate(
    enabled: kShellDestinations[navigationShell.currentIndex].path != '/settings',
    child: navigationShell,
  );

  void _go(int index) => navigationShell.goBranch(
    index,
    initialLocation: index == navigationShell.currentIndex,
  );

  void _addTx(BuildContext context) => context.push('/transactions/new');

  /// 手机右下角的按钮做的就是这一页最常做的那件事：首页、账单、分析是「记一笔」，资产页是当前段的
  /// 「新建」，「我的」没有。画在外壳这层 Scaffold 上：提示条弹出来时只有最外层的按钮会让开。
  Widget? _fab(BuildContext context) => switch (kShellDestinations[navigationShell.currentIndex].path) {
    '/settings' => null,
    '/assets' => AssetsAddFab(
      key: const ValueKey('assets-add'),
      tab: requestedAssetsTab(location ?? Uri()) ?? AssetsPage.defaultTab,
    ),
    _ => FloatingActionButton(
      key: const ValueKey('add-tx'),
      onPressed: () => _addTx(context),
      tooltip: '记一笔',
      child: const Icon(Icons.add),
    ),
  };

  @override
  Widget build(BuildContext context) {
    final width = widthClassOf(context);
    if (width == WidthClass.compact) {
      return Scaffold(
        body: _body,
        floatingActionButton: _fab(context),
        bottomNavigationBar: NavigationBar(
          selectedIndex: navigationShell.currentIndex,
          onDestinationSelected: _go,
          indicatorColor: Colors.transparent, // 底色由 _SelectedIcon 画
          destinations: [
            for (final d in kShellDestinations)
              NavigationDestination(
                icon: Icon(d.icon),
                selectedIcon: _SelectedIcon(d.selectedIcon),
                label: d.label,
              ),
          ],
        ),
      );
    }

    // 整屏页（page_frame.dart）画的是同一条轨：从外壳点进表单、详情，左边的导航不动。
    return Scaffold(
      body: Row(
        children: [
          LedgerRail(
            selectedIndex: navigationShell.currentIndex,
            onSelect: _go,
            onAddTx: () => _addTx(context),
          ),
          VerticalDivider(
            width: 1,
            color: Theme.of(context).colorScheme.outlineVariant,
          ),
          Expanded(child: _body),
        ],
      ),
    );
  }
}

/// 底栏里选中的图标，连同底下那块底色。
///
/// 底色本来该 [NavigationBar] 画，但它不是手指点出来的切换（点首页的「全部」、按系统返回）不会重画，
/// 底色停在上一个标签上（Flutter 3.32：底色画在整条底栏上，图标外面却隔着一层 RepaintBoundary）。
class _SelectedIcon extends StatelessWidget {
  const _SelectedIcon(this.icon);

  final IconData icon;

  @override
  Widget build(BuildContext context) => Stack(
    alignment: Alignment.center,
    children: [
      TweenAnimationBuilder<double>(
        tween: Tween(begin: 0.4, end: 1),
        duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 250),
        curve: Curves.easeOutCubic,
        builder: (context, scale, child) => Transform.scale(scaleX: scale, child: child),
        child: DecoratedBox(
          decoration: ShapeDecoration(
            shape: const StadiumBorder(),
            color: NavigationBarTheme.of(context).indicatorColor,
          ),
          child: const SizedBox(width: 64, height: 32),
        ),
      ),
      Icon(icon),
    ],
  );
}

/// 宽屏（≥ 840）双栏：左 8/12 主内容，右 4/12 侧栏；窄屏则把侧栏接在下面。
class AdaptiveTwoPane extends StatelessWidget {
  const AdaptiveTwoPane({
    super.key,
    required this.main,
    this.side,
    this.sideWidth = 360,
  });

  final Widget main;
  final Widget? side;
  final double sideWidth;

  @override
  Widget build(BuildContext context) {
    final side = this.side;
    if (side == null || widthClassOf(context) != WidthClass.expanded) {
      return main;
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(flex: 8, child: main),
        SizedBox(
          width: sideWidth,
          child: Padding(
            padding: const EdgeInsets.only(right: LedgerLayout.widePagePadding),
            child: side,
          ),
        ),
      ],
    );
  }
}
