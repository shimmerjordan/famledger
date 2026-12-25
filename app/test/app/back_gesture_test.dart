import 'package:famledger/app/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// 安卓系统递过来的返回手势（`flutter/backgesture`）。
Future<void> gesture(WidgetTester tester, String method, [double? progress]) async {
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    'flutter/backgesture',
    const StandardMethodCodec().encodeMethodCall(
      MethodCall(method, progress == null ? null : {'touchOffset': [5.0, 300.0], 'progress': progress, 'swipeEdge': 0}),
    ),
    (_) {},
  );
  await tester.pump();
}

void main() {
  Future<void> openSecond(WidgetTester tester, Widget second, {bool disableAnimations = false}) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light).copyWith(platform: TargetPlatform.android),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: disableAnimations),
          child: child!,
        ),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => second)),
              child: const Text('第一页'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('第一页'));
    await tester.pumpAndSettle();
    expect(find.text('第一页'), findsNothing);
  }

  testWidgets('返回手势：手指划到一半看得见下面那页，划回去就不返回，松手才返回', (tester) async {
    await openSecond(tester, const Scaffold(body: Text('第二页')));

    await gesture(tester, 'startBackGesture', 0);
    await gesture(tester, 'updateBackGestureProgress', 0.5);
    expect(find.text('第一页'), findsOneWidget, reason: '松手前先露出要回到哪');
    expect(find.text('第二页'), findsOneWidget);

    await gesture(tester, 'cancelBackGesture');
    await tester.pumpAndSettle();
    expect(find.text('第一页'), findsNothing);
    expect(find.text('第二页'), findsOneWidget);

    await gesture(tester, 'startBackGesture', 0);
    await gesture(tester, 'updateBackGestureProgress', 0.6);
    await gesture(tester, 'commitBackGesture');
    await tester.pumpAndSettle();
    expect(find.text('第一页'), findsOneWidget);
    expect(find.text('第二页'), findsNothing);
  });

  testWidgets('有没存的内容：不跟手，松手再问', (tester) async {
    var asked = 0;
    await openSecond(
      tester,
      PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) => asked++,
        child: const Scaffold(body: Text('第二页')),
      ),
    );
    await gesture(tester, 'startBackGesture', 0);
    await gesture(tester, 'updateBackGestureProgress', 0.5);
    expect(find.text('第一页'), findsNothing);
    expect(asked, 0);
    await gesture(tester, 'commitBackGesture');
    await tester.pumpAndSettle();
    expect(asked, 1);
    expect(find.text('第二页'), findsOneWidget);
  });

  testWidgets('关了动画：照样能返回，只是不跟手', (tester) async {
    await openSecond(tester, const Scaffold(body: Text('第二页')), disableAnimations: true);
    await gesture(tester, 'startBackGesture', 0);
    await gesture(tester, 'commitBackGesture');
    await tester.pumpAndSettle();
    expect(find.text('第一页'), findsOneWidget);
  });
}
