import 'package:famledger/app/theme.dart';
import 'package:famledger/ui/settings/settings_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'assets_harness.dart';

Future<void> _pump(WidgetTester tester, String role) async {
  tester.view.physicalSize = const Size(400, 1600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final container = bootAssets(AssetsBackend(), session: await sessionAs(role));
  addTearDown(container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(theme: lightTheme, home: const SettingsPage()),
    ),
  );
  await settle(tester);
}

void main() {
  final backup = find.byKey(const ValueKey('settings-entry-/settings/backup'));

  testWidgets('管理员看得到「备份与恢复」', (tester) async {
    await _pump(tester, 'admin');
    expect(backup, findsOneWidget);
  });

  testWidgets('成员配不了备份：不摆一个点进去什么都做不了的入口', (tester) async {
    await _pump(tester, 'member');
    expect(backup, findsNothing);
    expect(find.byKey(const ValueKey('settings-entry-/settings/server')), findsOneWidget);
  });
}
