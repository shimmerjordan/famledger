/// 一个多月以前的钱，账户余额里早就算着了：各处「同时记一笔」默认关着、底下说一声，亲手打开就照记。
library;

import 'package:famledger/ui/assets/asset_widgets.dart';
import 'package:famledger/ui/assets/record_target.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'assets_harness.dart';

/// 点开日期，翻回两个月前的 1 号。
Future<void> _twoMonthsBack(WidgetTester tester) async {
  await tapVisible(tester, find.byType(DayButton).first);
  for (var i = 0; i < 2; i++) {
    await tester.tap(find.byTooltip('Previous month'));
    await settle(tester);
  }
  await tester.tap(find.descendant(of: find.byType(DatePickerDialog), matching: find.text('1')));
  await tester.pump();
  await tester.tap(find.text('OK'));
  await settle(tester);
}

Future<void> _type(WidgetTester tester, String key, String text) async {
  await tester.enterText(find.byKey(ValueKey(key)), text);
  await tester.pump();
}

Future<void> _save(WidgetTester tester, String label) =>
    tapVisible(tester, find.widgetWithText(FilledButton, label).last);

bool _on(WidgetTester tester, String key) => tester.widget<SwitchListTile>(find.byKey(ValueKey(key))).value;

void main() {
  test('开关：31 天以内默认记，再早默认不记；亲手拨过、挑过账户的听人的', () {
    final now = DateTime(2026, 9, 23, 10);
    final recent = DateTime(2026, 8, 23), old = DateTime(2026, 8, 22);
    expect((RecordSwitch().on(recent, now), RecordSwitch().offByAge(recent, now)), (true, false));
    expect((RecordSwitch().on(old, now), RecordSwitch().offByAge(old, now)), (false, true));
    final picked = RecordSwitch()..pick(true);
    expect((picked.on(old, now), picked.offByAge(old, now)), (true, false));
    expect((RecordSwitch()..pick(false)).on(recent, now), isFalse);
    expect((RecordSwitch()..want()).on(old, now), isTrue, reason: '挑了账户就是要记');
    expect(
      (RecordSwitch()
            ..pick(false)
            ..want())
          .on(recent, now),
      isFalse,
      reason: '亲手关过的，不因为后来碰了账户又打开',
    );
  });

  for (final record in [false, true]) {
    final how = record ? '亲手打开的照记' : '默认不再记';

    testWidgets('以前买的东西：$how', (tester) async {
      final backend = AssetsBackend();
      await pumpAssetsAt(tester, bootAssets(backend), '/assets/items/new');
      await _type(tester, 'asset-name', '老冰箱');
      await _type(tester, 'asset-price', '3000');
      expect(find.text(longPastHint), findsNothing);
      await _twoMonthsBack(tester);
      expect((_on(tester, 'asset-record'), find.text(longPastHint).evaluate().length), (false, 1));
      if (record) await tapVisible(tester, find.byKey(const ValueKey('asset-record')));
      await _save(tester, '记好了');
      final body = backend.lastBody('POST', '/assets');
      expect((body['purchasedOn'], body.containsKey('recordTransaction')), ('2026-07-01', record));
    });

    testWidgets('以前卖掉的东西：$how', (tester) async {
      final backend = AssetsBackend(assets: [assetJson('a1', purchasedOn: '2025-01-01')]);
      await pumpAssetsAt(tester, bootAssets(backend), '/assets/items/a1');
      await tapVisible(tester, find.widgetWithText(OutlinedButton, '卖出'));
      await _type(tester, 'sell-price', '800');
      await _twoMonthsBack(tester);
      expect((_on(tester, 'sell-record'), find.text(longPastHint).evaluate().length), (false, 1));
      if (record) await tapVisible(tester, find.byKey(const ValueKey('sell-record')));
      await _save(tester, '卖出');
      final body = backend.lastBody('POST', '/assets/a1/sell');
      expect((body['endedOn'], body.containsKey('recordTransaction')), ('2026-07-01', record));
    });

    testWidgets('以前买的理财：$how', (tester) async {
      final backend = AssetsBackend();
      await pumpAssetsAt(tester, bootAssets(backend), '/assets/holdings/new');
      await _type(tester, 'holding-name', '老仓位');
      await pickKind(tester, 'stock');
      await _type(tester, 'holding-quantity', '100');
      await _type(tester, 'holding-cost', '5000');
      await _twoMonthsBack(tester);
      expect((_on(tester, 'holding-record'), find.textContaining(longPastHint).evaluate().length), (false, 1));
      if (record) {
        await tapVisible(tester, find.byKey(const ValueKey('holding-record')));
        await tapVisible(tester, find.byKey(const ValueKey('from-account-bank')));
      }
      await _save(tester, '记好了');
      expect(backend.lastBody('POST', '/holdings').containsKey('recordTransaction'), record);
    });

    testWidgets('以前借出去的钱：$how', (tester) async {
      final backend = AssetsBackend();
      await pumpAssetsAt(tester, bootAssets(backend), '/assets/debts/new');
      await _type(tester, 'debt-counterparty', '张三');
      await _type(tester, 'debt-amount', '5000');
      await _twoMonthsBack(tester);
      expect(find.text('账户不动，只记个数。以前的旧账选这个'), findsOneWidget);
      if (record) {
        await tapVisible(tester, find.text('记一笔'));
        await tapVisible(tester, find.byKey(const ValueKey('debt-account-bank')));
      }
      await _save(tester, '记好了');
      expect(backend.lastBody('POST', '/debts').containsKey('recordTransaction'), record);
    });
  }
}
