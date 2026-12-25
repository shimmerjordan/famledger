import 'dart:convert';
import 'dart:ui' as ui;

import 'package:famledger/app/providers.dart';
import 'package:famledger/ui/add_tx/add_tx_page.dart';
import 'package:famledger/ui/assets/assets_page.dart';
import 'package:famledger/ui/funds/funds_page.dart';
import 'package:famledger/ui/settings/accounts_page.dart';
import 'package:famledger/ui/settings/members_page.dart';
import 'package:famledger/ui/settings/categories_page.dart';
import 'package:famledger/app/theme_mode.dart';
import 'package:famledger/app/router.dart';
import 'package:famledger/app/shell.dart';
import 'package:famledger/app/theme.dart';
import 'package:famledger/capture/pipeline.dart' show kTransferNote;
import 'package:famledger/data/local/local_store.dart';
import 'package:famledger/data/local/secure_store.dart';
import 'package:famledger/data/models/models.dart';
import 'package:famledger/data/repos/ledger_repo.dart';
import 'package:famledger/data/repos/session_repo.dart';
import 'package:famledger/ui/settings/perk_reminder_page.dart';
import 'package:famledger/ui/transactions/transactions_page.dart';
import 'package:famledger/ui/transactions/tx_detail_page.dart';
import 'package:famledger/ui/transactions/tx_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

Future<ProviderContainer> boot({String? baseUrl, bool loggedIn = false, List<Override> overrides = const []}) async {
  final secure = MemorySecureStore();
  if (baseUrl != null) secure.data[SessionRepo.baseUrlKey] = baseUrl;
  if (loggedIn) {
    secure.data[SessionRepo.sessionKey] = jsonEncode({
      'baseUrl': baseUrl,
      'token': 'tok',
      'deviceId': 'dev',
      'me': {'id': 'm1', 'username': 'mama', 'displayName': '妈妈', 'role': 'admin'},
    });
  }
  final repo = SessionRepo(secure: secure);
  await repo.restore();
  // 这台设备同步过（至少有自己）；一次都没同步下来的样子在 ledger_gate_test。
  final store = MemoryLocalStore();
  await store.write(LedgerRepo.cacheKey, {
    'members': [
      {'id': 'm1', 'username': 'mama', 'displayName': '妈妈', 'role': 'admin'},
    ],
  });
  return ProviderContainer(
    overrides: [
      localStoreProvider.overrideWithValue(store),
      secureStoreProvider.overrideWithValue(secure),
      sessionRepoProvider.overrideWithValue(repo),
      ...overrides,
    ],
  );
}

/// 默认测试窗口是 800×600（= 中等宽度），手机形态要显式调小。
Future<void> pumpApp(
  WidgetTester tester,
  ProviderContainer container, {
  Size size = const Size(390, 844),
}) async {
  addTearDown(container.dispose);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(
        theme: buildTheme(Brightness.light),
        routerConfig: container.read(routerProvider),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('没有会话也没连过服务器 → 连接向导', (tester) async {
    await pumpApp(tester, await boot());
    expect(find.text('连接你的家账服务器'), findsOneWidget);
  });

  testWidgets('没连过服务器，直接打开登录页或首启页 → 还是从连接开始', (tester) async {
    final container = await boot();
    await pumpApp(tester, container);
    for (final path in ['/login', '/setup']) {
      container.read(routerProvider).go(path);
      await tester.pumpAndSettle();
      expect(find.text('连接你的家账服务器'), findsOneWidget, reason: path);
    }
  });

  testWidgets('连过服务器但没登录 → 登录页', (tester) async {
    await pumpApp(tester, await boot(baseUrl: 'https://ledger.example.com'));
    expect(find.text('登录'), findsWidgets);
    expect(find.text('https://ledger.example.com'), findsOneWidget);
  });

  testWidgets('有会话 → 首页，并带五个导航目的地和记一笔 FAB', (tester) async {
    await pumpApp(
      tester,
      await boot(baseUrl: 'https://ledger.example.com', loggedIn: true),
    );
    expect(find.text('首页'), findsWidgets);
    expect(find.byType(NavigationBar), findsOneWidget);
    for (final label in ['账单', '资产', '分析', '我的']) {
      expect(find.descendant(of: find.byType(NavigationBar), matching: find.text(label)), findsOneWidget);
    }
    expect(find.byTooltip('记一笔'), findsOneWidget);
  });

  testWidgets('不是点底栏切过去的（系统返回、首页的「全部」），选中的底色也跟着走', (tester) async {
    final container = await boot(baseUrl: 'https://ledger.example.com', loggedIn: true);
    await pumpApp(tester, container);
    /// 哪几个标签底下画着选中的底色：看图标左边那一块。
    Future<List<String>> lit() async {
      final page = tester.renderObject<RenderRepaintBoundary>(find.byType(RepaintBoundary).first);
      final image = (await tester.runAsync(page.toImage))!;
      final bytes = (await tester.runAsync(() => image.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
      final want = buildTheme(Brightness.light).colorScheme.primaryContainer;
      return [
        for (final d in kShellDestinations)
          if (tester.getCenter(find.descendant(of: find.byType(NavigationBar), matching: find.text(d.label))) case final label
              when Color(0xff000000 | bytes.getUint32(((label.dy.round() - 30) * image.width + label.dx.round() - 24) * 4) >> 8) == want)
            d.label,
      ];
    }

    expect(await lit(), ['首页']);
    for (final (path, label) in [('/assets', '资产'), ('/home', '首页'), ('/transactions', '账单')]) {
      container.read(routerProvider).go(path);
      await tester.pumpAndSettle();
      expect(await lit(), [label]);
    }
  });

  testWidgets('点「记一笔」推出记账页', (tester) async {
    await pumpApp(
      tester,
      await boot(baseUrl: 'https://ledger.example.com', loggedIn: true),
    );
    await tester.tap(find.byTooltip('记一笔'));
    await tester.pumpAndSettle();
    expect(find.text('记一笔'), findsWidgets);
  });

  testWidgets('地址栏里从一笔流水直接换到另一笔：上一笔没存的改动不带过来', (tester) async {
    final container = await boot(
      baseUrl: 'https://ledger.example.com',
      loggedIn: true,
      overrides: [
        txDetailProvider.overrideWith(
          (ref, id) async => Transaction(
            id: id,
            clientId: id,
            type: Transaction.typeExpense,
            amountCents: 5000,
            occurredAt: DateTime(2026, 9, 12, 12, 30),
            status: 'pending',
            note: kTransferNote,
          ),
        ),
      ],
    );
    await pumpApp(tester, container);
    container.read(routerProvider).go('/transactions/a');
    await tester.pumpAndSettle();
    await tester.tap(find.text('转账・拨款'));
    await tester.pumpAndSettle();
    expect(find.text('记成支出'), findsNothing);

    container.read(routerProvider).go('/transactions/b');
    await tester.pumpAndSettle();
    expect(find.text('记成支出'), findsOneWidget, reason: '带过来的话，这一笔会照上一笔选的账户存');
  });

  testWidgets('宽屏用导航轨而不是底部导航', (tester) async {
    await pumpApp(
      tester,
      await boot(baseUrl: 'https://ledger.example.com', loggedIn: true),
      size: const Size(1400, 1000),
    );
    expect(find.byType(NavigationRail), findsOneWidget);
    expect(find.byType(NavigationBar), findsNothing);
  });

  testWidgets('宽屏点进记一笔：整屏页左边还是导航轨，轨首「记一笔」灰掉；点「我的」直接切过去', (tester) async {
    await pumpApp(
      tester,
      await boot(baseUrl: 'https://ledger.example.com', loggedIn: true),
      size: const Size(1400, 1000),
    );
    await tester.tap(find.widgetWithText(FloatingActionButton, '记一笔'));
    await tester.pumpAndSettle();
    expect(find.byType(AddTxPage), findsOneWidget);
    // 外壳的轨在底下、离屏（不算）；整屏页自己带一条，高亮「账单」。
    expect(find.byType(NavigationRail), findsOneWidget);
    expect(tester.widget<NavigationRail>(find.byType(NavigationRail)).selectedIndex, 1);
    expect(
      tester.widget<FloatingActionButton>(find.widgetWithText(FloatingActionButton, '记一笔')).onPressed,
      isNull,
    );

    await tester.tap(find.descendant(of: find.byType(NavigationRail), matching: find.text('我的')));
    await tester.pumpAndSettle();
    expect(find.byType(AddTxPage), findsNothing);
    expect(find.byKey(const ValueKey('settings-pane')), findsOneWidget);
  });

  testWidgets('切到「我的」：家庭、自动化、数据与设备三组；别处有正经入口的不再摆一份', (tester) async {
    await pumpApp(
      tester,
      await boot(baseUrl: 'https://ledger.example.com', loggedIn: true),
    );
    await tester.tap(find.text('我的').last);
    await tester.pumpAndSettle();
    Finder entry(String label) => find.descendant(of: find.byType(ListView).last, matching: find.text(label));
    expect(find.text('妈妈'), findsOneWidget);
    for (final label in ['家庭', '成员', '账户', '财富', '类别', '预算', '币种与汇率', '自动化', '自动记账', '周期账单', 'AI 渠道']) {
      expect(entry(label), findsOneWidget, reason: '「$label」该在「我的」里');
    }
    // 设置页是懒加载列表，靠后的分组要滚到了才会建出来。
    await tester.dragUntilVisible(find.text('关于'), find.byType(ListView).last, const Offset(0, -200));
    expect(entry('服务器与账号'), findsOneWidget);
    expect(entry('关于'), findsOneWidget);
    // 资产是底栏的一项；导入账单在账单页顶栏；识别规则在自动记账里；会员提醒在会员权益的菜单里。
    for (final gone in ['资产', '导入账单', '识别规则', '会员提醒']) {
      expect(entry(gone), findsNothing, reason: '「$gone」不该再在「我的」里');
    }
  });

  testWidgets('宽屏「我的」：左边入口、右边嵌着子页（默认成员），点「类别」右边换成类别页；右上角能切外观', (tester) async {
    final container = await boot(baseUrl: 'https://ledger.example.com', loggedIn: true);
    await pumpApp(tester, container, size: const Size(1400, 1000));
    await tester.tap(find.text('我的').last);
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('settings-pane')), findsOneWidget);
    expect(find.byType(MembersPage), findsOneWidget, reason: '默认嵌着「成员」');
    await tester.tap(find.byKey(const ValueKey('settings-entry-/settings/categories')));
    await tester.pumpAndSettle();
    expect(find.byType(CategoriesPage), findsOneWidget);
    expect(find.byType(MembersPage), findsNothing);
    expect(find.byType(ListTile).evaluate().where((e) => (e.widget as ListTile).selected).length, 1, reason: '选中的入口高亮');
    await tester.tap(find.byKey(const ValueKey('settings-entry-/settings/accounts')));
    await tester.pumpAndSettle();
    expect(find.byType(AccountsPage), findsOneWidget);

    // 外观：顶栏右上角的按钮轮换，「外观」那一行点开直接选；都记进本机。
    expect(container.read(themeModeProvider), ThemeMode.system);
    await tester.tap(find.byKey(const ValueKey('theme-mode')).first);
    await tester.pumpAndSettle();
    expect(container.read(themeModeProvider), ThemeMode.light);
    expect(
      find.descendant(of: find.byKey(const ValueKey('theme-mode-row')), matching: find.text('浅色')),
      findsOneWidget,
      reason: '这一行右边写着现在是哪种',
    );
    await tester.tap(find.byKey(const ValueKey('theme-mode-row')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('深色').last);
    await tester.pumpAndSettle();
    expect(container.read(themeModeProvider), ThemeMode.dark);
    expect(await readThemeMode(container.read(localStoreProvider)), ThemeMode.dark);
  });

  testWidgets('底部「资产」：理财、债务、物品、会员权益四段，没有单独的基金段，默认在理财，还在外壳里', (tester) async {
    await pumpApp(
      tester,
      await boot(baseUrl: 'https://ledger.example.com', loggedIn: true),
    );
    await tester.tap(find.descendant(of: find.byType(NavigationBar), matching: find.text('资产')));
    await tester.pumpAndSettle();
    for (final label in ['理财', '债务', '物品', '会员权益']) {
      expect(find.widgetWithText(Tab, label), findsOneWidget);
    }
    expect(find.widgetWithText(Tab, '基金'), findsNothing);
    expect(tester.widget<TabBar>(find.byType(TabBar)).controller!.index, AssetsPage.investTab);
    expect(find.byType(NavigationBar), findsOneWidget);
  });

  testWidgets('/funds 是「我的 › 财富」那一页；老地址 /assets?tab=funds 也转过去；「我的」里有入口', (tester) async {
    final container = await boot(baseUrl: 'https://ledger.example.com', loggedIn: true);
    await pumpApp(tester, container);
    container.read(routerProvider).go('/assets?tab=funds');
    await tester.pumpAndSettle();
    expect(find.byType(FundsPage), findsOneWidget);

    container.read(routerProvider).go('/settings');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('settings-entry-/funds')));
    await tester.pumpAndSettle();
    expect(find.byType(FundsPage), findsOneWidget);
  });

  // 点通知冷启动、网页刷新：一打开就在子页上，前面没有别的页。
  for (final (route, page, tab) in [
    ('/transactions/new', AddTxPage, '账单'),
    ('/settings/members', MembersPage, '我的'),
  ]) {
    testWidgets('一打开就是 $route：底下垫着「$tab」，左上角返回得去', (tester) async {
      tester.platformDispatcher.defaultRouteNameTestValue = route;
      addTearDown(tester.platformDispatcher.clearDefaultRouteNameTestValue);
      await pumpApp(tester, await boot(baseUrl: 'https://ledger.example.com', loggedIn: true));
      expect(find.byType(page), findsOneWidget);
      expect(find.byType(NavigationBar), findsNothing);

      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.byType(page), findsNothing);
      final bar = tester.widget<NavigationBar>(find.byType(NavigationBar));
      expect(kShellDestinations[bar.selectedIndex].label, tab);
    });
  }

  testWidgets('宽屏从地址栏打开一笔流水，切去首页再切回「账单」：看到的是列表，不是刚才那一笔', (tester) async {
    final container = await boot(baseUrl: 'https://ledger.example.com', loggedIn: true);
    await pumpApp(tester, container, size: const Size(1400, 1000));
    Finder rail(String label) => find.descendant(of: find.byType(NavigationRail), matching: find.text(label));
    container.read(routerProvider).go('/transactions/a');
    await tester.pumpAndSettle();
    expect(find.byType(TxDetailPage), findsOneWidget);

    await tester.tap(rail('首页'));
    await tester.pumpAndSettle();
    await tester.tap(rail('账单'));
    await tester.pumpAndSettle();
    expect(find.byType(TxDetailPage), findsNothing);
    expect(find.byType(TransactionsPage), findsOneWidget);
  });

  testWidgets('资产的子页整屏盖住外壳（底部导航不露），返回回到资产 tab', (tester) async {
    final container = await boot(baseUrl: 'https://ledger.example.com', loggedIn: true);
    await pumpApp(tester, container);
    container.read(routerProvider).go('/assets/platforms');
    await tester.pumpAndSettle();
    expect(find.text('平台管理'), findsWidgets);
    expect(find.byType(NavigationBar), findsNothing);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(find.byType(NavigationBar), findsOneWidget);
    expect(find.widgetWithText(Tab, '会员权益'), findsOneWidget);
  });

  testWidgets('「资产 › 会员权益 › 更多 › 会员提醒」进得去', (tester) async {
    final container = await boot(baseUrl: 'https://ledger.example.com', loggedIn: true);
    await pumpApp(tester, container);
    container.read(routerProvider).go('/assets?tab=perks');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('assets-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('menu-perk-reminders')));
    await tester.pumpAndSettle();
    expect(find.byType(PerkReminderPage), findsOneWidget);
  });

  int tabIndex(WidgetTester tester) => tester.widget<TabBar>(find.byType(TabBar)).controller!.index;

  testWidgets('go 到另一段的子页（导入后「去看看」某张卡）：子页照常打开，返回落在那一段、地址也跟上', (tester) async {
    final container = await boot(baseUrl: 'https://ledger.example.com', loggedIn: true);
    await pumpApp(tester, container);
    final router = container.read(routerProvider);
    router.go('/assets?tab=items');
    await tester.pumpAndSettle();
    router.go('/home');
    await tester.pumpAndSettle();

    router.go('/assets/memberships/m1');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(router.state.uri.path, '/assets/memberships/m1', reason: '切段的地址同步不能把刚打开的子页换掉');
    expect(find.byType(NavigationBar), findsNothing);

    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(tabIndex(tester), AssetsPage.perksTab);
    expect(router.state.uri.toString(), '/assets?tab=perks');
  });

  testWidgets('停在基金段时 go 到理财的表单：表单不被弹掉', (tester) async {
    final container = await boot(baseUrl: 'https://ledger.example.com', loggedIn: true);
    await pumpApp(tester, container);
    final router = container.read(routerProvider);
    router.go('/assets');
    await tester.pumpAndSettle();
    router.go('/assets/holdings/new');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(router.state.uri.path, '/assets/holdings/new');
    expect(find.byType(NavigationBar), findsNothing);
  });

  testWidgets('已经在资产 tab 时再点一次底部「资产」：段不变，地址补回当前段（刷新不会落回第一段）', (tester) async {
    final container = await boot(baseUrl: 'https://ledger.example.com', loggedIn: true);
    await pumpApp(tester, container);
    final router = container.read(routerProvider);
    final bottomAssets = find.descendant(of: find.byType(NavigationBar), matching: find.text('资产'));
    await tester.tap(bottomAssets);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(Tab, '物品'));
    await tester.pumpAndSettle();
    expect(router.state.uri.toString(), '/assets?tab=items');

    await tester.tap(bottomAssets);
    await tester.pumpAndSettle();
    expect(tabIndex(tester), AssetsPage.itemsTab);
    expect(router.state.uri.toString(), '/assets?tab=items');
  });

  testWidgets('手机右下角的按钮跟着页面走：资产页是当前段的新建（切段、再点底栏都对得上），「我的」没有', (tester) async {
    final container = await boot(baseUrl: 'https://ledger.example.com', loggedIn: true);
    await pumpApp(tester, container);
    Finder bottom(String label) => find.descendant(of: find.byType(NavigationBar), matching: find.text(label));
    String? fab() {
      final found = find.byType(FloatingActionButton);
      return found.evaluate().isEmpty ? null : tester.widget<FloatingActionButton>(found).tooltip;
    }

    expect(fab(), '记一笔');
    await tester.tap(bottom('资产'));
    await tester.pumpAndSettle();
    expect(fab(), '添加理财');
    expect(find.widgetWithText(AppBar, '添加理财'), findsNothing, reason: '一屏一个加号，顶栏不再放');

    for (final (tab, tooltip) in [('债务', '记一笔债务'), ('物品', '记一件物品'), ('会员权益', '记一张会员卡')]) {
      await tester.tap(find.widgetWithText(Tab, tab));
      await tester.pumpAndSettle();
      expect(fab(), tooltip, reason: tab);
    }
    await tester.tap(bottom('资产'));
    await tester.pumpAndSettle();
    expect(fab(), '记一张会员卡', reason: '再点一次底栏留在当前段');

    // 分析页的骨架一直在闪（这里没有可取的数），等不到静止，按帧推过按钮的缩放过渡就够。
    Future<void> frames() async {
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    await tester.tap(bottom('分析'));
    await frames();
    expect(fab(), '记一笔');
    await tester.tap(bottom('我的'));
    await frames();
    expect(fab(), isNull);
  });

  testWidgets('资产 tab 里的底部弹层盖在外壳上面（不被右下角的按钮挡住、底栏点不到）', (tester) async {
    final container = await boot(baseUrl: 'https://ledger.example.com', loggedIn: true);
    await pumpApp(tester, container);
    container.read(routerProvider).go('/assets?tab=perks');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('记一张会员卡'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('perks-add-manual')), findsOneWidget);
    expect(
      find.ancestor(of: find.byType(BottomSheet), matching: find.byType(AdaptiveShell)),
      findsNothing,
      reason: '弹层挂在根 navigator 上',
    );
  });
}
