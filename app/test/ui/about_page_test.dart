import 'package:famledger/app/theme.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:famledger/ui/settings/about_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';

void _package(String version, String build) => PackageInfo.setMockInitialValues(
  appName: 'famledger',
  packageName: 'com.famledger.famledger',
  version: version,
  buildNumber: build,
  buildSignature: '',
);

Future<void> _pump(WidgetTester tester, {Size size = const Size(400, 900), double textScale = 1}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
    child: MaterialApp(
      theme: lightTheme,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: const AboutPage(),
    ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('版本号照包里的写，流水线的编号跟在后面', (tester) async {
    _package('1.3.1', '208');
    await _pump(tester);
    expect(find.text('版本 1.3.1（208）'), findsOneWidget);
  });

  testWidgets('网页和随手打的包构建号都是 1：不写', (tester) async {
    _package('1.3.1', '1');
    await _pump(tester);
    expect(find.text('版本 1.3.1'), findsOneWidget);
  });

  testWidgets('读不到版本就不写，不编一个', (tester) async {
    _package('', '');
    await _pump(tester);
    expect(find.text('家账'), findsOneWidget);
    expect(find.textContaining('版本'), findsNothing);
  });

  testWidgets('「开源许可」点开列出用到的组件', (tester) async {
    _package('1.3.1', '1');
    await _pump(tester);
    await tester.tap(find.text('开源许可'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(LicensePage), findsOneWidget);
    expect(find.text('1.3.1'), findsOneWidget);
  });

  testWidgets('窄屏大字号不溢出', (tester) async {
    _package('1.3.1', '208');
    await _pump(tester, size: const Size(320, 700), textScale: 2);
    expect(tester.takeException(), isNull);
  });
}
