import 'package:famledger/app/system_bars.dart';
import 'package:famledger/app/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late MediaQueryData inside;
  late Size page;

  /// 一部 400×800 的手机，四周的系统栏、键盘占掉这么多。回这时候系统栏的样子。
  Future<SystemUiOverlayStyle?> pump(
    WidgetTester tester, {
    EdgeInsets bars = EdgeInsets.zero,
    double keyboard = 0,
    ThemeData? theme,
  }) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(400, 800)
      ..viewPadding = FakeViewPadding(left: bars.left, top: bars.top, right: bars.right, bottom: bars.bottom)
      ..padding = FakeViewPadding(
        left: bars.left,
        top: bars.top,
        right: bars.right,
        bottom: keyboard > 0 ? 0 : bars.bottom,
      )
      ..viewInsets = FakeViewPadding(bottom: keyboard);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: theme ?? lightTheme,
        builder: (_, child) => SystemBars(child: child!),
        home: LayoutBuilder(
          builder: (context, box) {
            inside = MediaQuery.of(context);
            page = box.biggest;
            return const SizedBox.expand();
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    final region = find.byType(AnnotatedRegion<SystemUiOverlayStyle>);
    return region.evaluate().isEmpty ? null : tester.widget<AnnotatedRegion<SystemUiOverlayStyle>>(region.first).value;
  }

  final android = TargetPlatformVariant.only(TargetPlatform.android);

  testWidgets('手势导航：内容一直铺到底，细线画在上面', (tester) async {
    final bars = await pump(tester, bars: const EdgeInsets.only(top: 30, bottom: 24));
    expect(page, const Size(400, 800));
    expect(inside.viewPadding, const EdgeInsets.only(top: 30, bottom: 24), reason: '页面还得知道底下有一道');
    expect(bars!.systemNavigationBarColor, Colors.transparent);
    expect(bars.systemNavigationBarContrastEnforced, isFalse);
    expect(bars.systemNavigationBarIconBrightness, Brightness.dark);
    expect(bars.statusBarIconBrightness, Brightness.dark);
  }, variant: android);

  testWidgets('三键导航：那一条留出来，按钮不压在内容上', (tester) async {
    await pump(tester, bars: const EdgeInsets.only(top: 30, bottom: 48));
    expect(page, const Size(400, 752));
    expect(inside.size, page);
    expect(inside.viewPadding, const EdgeInsets.only(top: 30), reason: '已经让开了，底栏、弹层别再让一遍');
    expect(inside.padding, const EdgeInsets.only(top: 30));
  }, variant: android);

  testWidgets('三键导航时弹出键盘：键盘的高度里已经算着那一条，不能让两遍', (tester) async {
    await pump(tester, bars: const EdgeInsets.only(top: 30, bottom: 48), keyboard: 348);
    expect(page.height - inside.viewInsets.bottom, 800 - 348);
  }, variant: android);

  testWidgets('横过来：导航条、挖孔在两边，也留出来', (tester) async {
    await pump(tester, bars: const EdgeInsets.only(left: 30, top: 24, right: 48));
    expect(page.width, 400 - 78);
    expect(inside.size.width, page.width);
    expect(inside.viewPadding, const EdgeInsets.only(top: 24));
  }, variant: android);

  testWidgets('深色：图标是浅的', (tester) async {
    final bars = await pump(tester, bars: const EdgeInsets.only(bottom: 24), theme: darkTheme);
    expect(bars!.systemNavigationBarIconBrightness, Brightness.light);
    expect(bars.statusBarIconBrightness, Brightness.light);
  }, variant: android);

  testWidgets('铺不满全屏的老系统：导航条不去动它，黑底上的深色图标看不见', (tester) async {
    final bars = await pump(tester, bars: const EdgeInsets.only(top: 24));
    expect(bars!.systemNavigationBarColor, isNull);
    expect(bars.systemNavigationBarIconBrightness, isNull);
    expect(page, const Size(400, 800));
  }, variant: android);

  testWidgets('iPhone 不归这里管', (tester) async {
    expect(await pump(tester, bars: const EdgeInsets.only(top: 47, bottom: 34)), isNull);
    expect(inside.viewPadding, const EdgeInsets.only(top: 47, bottom: 34));
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}
