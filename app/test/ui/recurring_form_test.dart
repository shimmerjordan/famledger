import 'package:famledger/app/providers.dart';
import 'package:famledger/app/theme.dart';
import 'package:famledger/core/dates.dart';
import 'package:famledger/data/api/api_client.dart';
import 'package:famledger/data/local/local_store.dart';
import 'package:famledger/data/local/secure_store.dart';
import 'package:famledger/data/models/models.dart';
import 'package:famledger/data/repos/ledger_repo.dart';
import 'package:famledger/data/repos/recurring_repo.dart';
import 'package:famledger/data/repos/session_repo.dart';
import 'package:famledger/ui/recurring/recurring_form.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'add_tx_test.dart' show FakeLedger;
import 'assets_harness.dart' show settle, tapVisible;

const LedgerData _ledger = LedgerData(
  funds: [
    Fund(id: 'f1', name: '家庭公共', color: '#c36a4f', isDefault: true),
    Fund(id: 'f2', name: '旅行', color: '#4f7ac3'),
  ],
  accounts: [Account(id: 'a1', name: '招行卡', kind: 'bank'), Account(id: 'a2', name: '微信', kind: 'wechat')],
  categories: [
    Category(id: 'c1', name: '居家', icon: 'home'),
    Category(id: 'c9', name: '工资', icon: 'payments', kind: 'income'),
  ],
);

const Recurring _mortgage = Recurring(
  id: 'r1',
  name: '房贷',
  amountCents: 520000,
  accountId: 'a1',
  fundId: 'f1',
  categoryId: 'c1',
  nextOn: '2027-01-05',
);

/// 记下每次写了什么；[error] 不为空时写操作都失败。[sameAs] = 已经有一条叫这个名字的，不带 `allowSame` 就拦下。
class _Repo implements RecurringRepo {
  _Repo({this.error, this.sameAs = const {}});

  final Object? error;
  final Set<String> sameAs;
  Map<Symbol, dynamic>? created;
  Map<String, dynamic>? patch;
  final List<String> deleted = [];

  @override
  Future<Recurring> update(String id, Map<String, dynamic> patch) async {
    if (error != null) throw error!;
    this.patch = patch;
    return _mortgage;
  }

  @override
  Future<void> delete(String id) async => deleted.add(id);

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #create) {
      if (error != null) return Future<Recurring>.error(error!);
      final name = invocation.namedArguments[#name];
      if (sameAs.contains(name) && invocation.namedArguments[#allowSame] != true) {
        return Future<Recurring>.error(ApiException(409, 'recurring_exists', '已经有一条「$name」了'));
      }
      created = Map.of(invocation.namedArguments);
      return Future.value(
        Recurring(
          id: 'r9',
          name: created![#name] as String,
          amountCents: created![#amountCents] as int,
          period: created![#period] as String,
          nextOn: created![#nextOn] as String,
        ),
      );
    }
    return super.noSuchMethod(invocation);
  }
}

Future<void> _open(WidgetTester tester, _Repo repo, {Recurring? existing}) async {
  tester.view.physicalSize = const Size(390, 1600);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        localStoreProvider.overrideWithValue(MemoryLocalStore()),
        secureStoreProvider.overrideWithValue(MemorySecureStore()),
        sessionRepoProvider.overrideWithValue(SessionRepo(secure: MemorySecureStore())),
        ledgerProvider.overrideWith(() => FakeLedger(_ledger)),
        recurringRepoProvider.overrideWithValue(repo),
      ],
      child: MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(
          body: Consumer(
            builder: (context, ref, _) {
              // 主数据先到位：真实页面里弹层总是从已经加载好的页上打开。
              ref.watch(ledgerProvider);
              return TextButton(
                onPressed: () => showRecurringForm(context, existing: existing),
                child: const Text('打开'),
              );
            },
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.tap(find.text('打开'));
  await settle(tester);
}

Finder _key(String key) => find.byKey(ValueKey(key));
Finder get _submit => find.widgetWithText(FilledButton, '保存');

void main() {
  testWidgets('新建：填个名字和金额就能存，板块用默认的，从今天起每月一次', (tester) async {
    final repo = _Repo();
    await _open(tester, repo);

    await tester.enterText(_key('recurring-name'), '房贷');
    await tester.enterText(_key('recurring-amount'), '5200');
    await tapVisible(tester, _submit);

    final body = repo.created!;
    final today = DateTime.now();
    expect(body[#name], '房贷');
    expect(body[#type], 'expense');
    expect(body[#amountCents], 520000);
    expect(body[#amountVaries], isFalse);
    expect(body[#period], Recurring.month);
    expect(body[#nextOn], Dates.isoDate(today));
    expect(body[#fundId], 'f1');
    expect(body[#toFundId], isNull);
    expect(body[#clientId], isNotEmpty);
    expect(find.text('新建周期账单'), findsNothing, reason: '存好就收起来');
    expect(find.text('以后每月 ${today.day} 号自动记一笔'), findsOneWidget);
  });

  testWidgets('漏填的写清楚缺什么，不发请求', (tester) async {
    final repo = _Repo();
    await _open(tester, repo);

    await tapVisible(tester, _submit);
    expect(find.text('起个名字，例如「房贷」'), findsOneWidget);

    await tester.enterText(_key('recurring-name'), '电费');
    await tapVisible(tester, _submit);
    expect(find.text('金额填得不对，例如 5200'), findsOneWidget);

    // 每次不一样的可以先不填金额。
    await tapVisible(tester, _key('recurring-varies'));
    await tapVisible(tester, _submit);
    expect(repo.created![#amountVaries], isTrue);
    expect(repo.created![#amountCents], 0);
  });

  testWidgets('转账要填一对；只填一头不让存', (tester) async {
    final repo = _Repo();
    await _open(tester, repo);

    await tester.enterText(_key('recurring-name'), '每月存旅行');
    await tester.enterText(_key('recurring-amount'), '2000');
    await tapVisible(tester, find.text('转账・拨款'));
    expect(_key('recurring-category'), findsNothing, reason: '转账没有类别');
    await tapVisible(tester, _submit);
    expect(find.text('转账至少要填一对：账户→账户，或板块→板块'), findsOneWidget);
    expect(repo.created, isNull);

    await tapVisible(tester, _key('recurring-fund'));
    await tapVisible(tester, find.text('家庭公共').last);
    await tapVisible(tester, _key('recurring-to-fund'));
    await tapVisible(tester, find.text('旅行').last);
    await tapVisible(tester, _submit);
    expect(repo.created![#type], 'transfer');
    expect(repo.created![#fundId], 'f1');
    expect(repo.created![#toFundId], 'f2');
  });

  testWidgets('支出改成转账：板块不留半对，账户是转出的那头；改回来还是原样', (tester) async {
    final repo = _Repo();
    await _open(tester, repo, existing: _mortgage);

    await tapVisible(tester, find.text('转账・拨款'));
    await tapVisible(tester, _submit);
    expect(find.text('账户只填了一边：两边都填，或者都留空'), findsOneWidget);

    await tapVisible(tester, find.text('支出'));
    await tapVisible(tester, find.text('转账・拨款'));
    await tapVisible(tester, _key('recurring-to-account'));
    await tapVisible(tester, find.text('微信').last);
    await tapVisible(tester, _submit);
    expect(repo.patch, {'type': 'transfer', 'fundId': null, 'toAccountId': 'a2', 'categoryId': null});
  });

  testWidgets('编辑：只发改过的字段（没动日期就不会重排「下一次」）', (tester) async {
    final repo = _Repo();
    await _open(tester, repo, existing: _mortgage);

    expect(find.text('编辑周期账单'), findsOneWidget);
    expect(find.text('每月 5 号自动记'), findsOneWidget);
    await tester.enterText(_key('recurring-amount'), '5100');
    await tapVisible(tester, _submit);

    expect(repo.patch, {'amountCents': 510000});
  });

  testWidgets('停用：关掉「到日子自动记」只发 enabled', (tester) async {
    final repo = _Repo();
    await _open(tester, repo, existing: _mortgage);

    await tapVisible(tester, _key('recurring-enabled'));
    await tapVisible(tester, _submit);

    expect(repo.patch, {'enabled': false});
  });

  testWidgets('删除：先说清楚已经记下的流水留着', (tester) async {
    final repo = _Repo();
    await _open(tester, repo, existing: _mortgage);

    await tapVisible(tester, find.text('删除'));
    expect(find.text('删掉「房贷」？'), findsOneWidget);
    expect(find.text('以后不再自动记；已经记下的流水都留着。'), findsOneWidget);
    await tapVisible(tester, find.text('删掉'));

    expect(repo.deleted, ['r1']);
    expect(find.text('编辑周期账单'), findsNothing);
  });

  testWidgets('已经有一条一样的：先拦下，原样再点一次才照建；改过内容的重新问', (tester) async {
    final repo = _Repo(sameAs: {'房贷', '学费'});
    await _open(tester, repo);
    await tester.enterText(_key('recurring-name'), '房贷');
    await tester.enterText(_key('recurring-amount'), '5200');
    await tapVisible(tester, _submit);
    expect(find.text('已经有一条「房贷」了。真是两笔就再点一次保存'), findsOneWidget);
    expect(repo.created, isNull);

    await tester.enterText(_key('recurring-name'), '学费');
    await tapVisible(tester, _submit);
    expect(find.text('已经有一条「学费」了。真是两笔就再点一次保存'), findsOneWidget);
    expect(repo.created, isNull);

    await tapVisible(tester, _submit);
    expect(repo.created?[#name], '学费');
    expect(find.text('新建周期账单'), findsNothing);
  });

  testWidgets('没存成：弹层留着，按钮上面写原因', (tester) async {
    final repo = _Repo(error: const ApiException(0, 'network', '连不上服务器'));
    await _open(tester, repo);

    await tester.enterText(_key('recurring-name'), '房贷');
    await tester.enterText(_key('recurring-amount'), '5200');
    await tapVisible(tester, _submit);

    expect(find.text('新建周期账单'), findsOneWidget);
    expect(find.textContaining('连不上服务器'), findsOneWidget);
  });
}
