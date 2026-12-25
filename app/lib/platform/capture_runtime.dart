import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../capture/capture_types.dart';
import '../capture/merchant_memory.dart';
import '../capture/parser.dart';
import '../capture/pipeline.dart';
import '../data/api/api_client.dart';
import '../data/local/local_store.dart';
import '../data/local/secure_store.dart';
import '../data/models/models.dart';
import '../data/repos/ledger_repo.dart';
import '../data/repos/merchants_repo.dart';
import '../data/repos/session_repo.dart';
import '../data/repos/settings_repo.dart';
import 'capture_adapters.dart';
import 'file_capture_store.dart';
import 'http_capture_api.dart';
import 'queued_capture_api.dart';

/// headless 引擎里的总装：会话（安全存储）+ 主数据缓存 + 家庭设置 → [CapturePipeline]，
/// 再把原生递过来的通知 / 动作翻译成管线调用，把结果整理成通知能用的 map。
///
/// 没有 UI，不依赖 Riverpod；主引擎在不在都能跑。所有对外方法都不抛异常 ——
/// 原生那头等的是一个 map，抛出去只会让通知永远停在「处理中」。
class CaptureRuntime {
  CaptureRuntime({
    required SecureStore secure,
    required LocalStore cache,
    required LocalCaptureStore store,
    http.Client? httpClient,
    this.apiTimeout = const Duration(seconds: 10),
    this.syncInterval = const Duration(minutes: 5),
    this.autoReplay = true,
    this.onUpdated,
    DateTime Function()? now,
  }) : _secure = secure,
       _cache = cache,
       _store = store,
       _httpClient = httpClient,
       _now = now ?? DateTime.now;

  final SecureStore _secure;
  final LocalStore _cache;
  final LocalCaptureStore _store;
  final http.Client? _httpClient;
  final DateTime Function() _now;

  /// 后台里每个请求的上限：断网时别让一条通知卡 20 秒。
  final Duration apiTimeout;

  /// 主数据 / 设置多久重新拉一次。
  final Duration syncInterval;

  /// 每次成功的接口调用之后自动重放离线队列（测试里关掉，改为显式调 [replayPending]）。
  final bool autoReplay;

  /// 补传以后，这条捕获现在该怎么说（形状同 [handleNotification] 的回应）：它的结果通知还挂着就照着改。
  final void Function(Map<String, dynamic> notice)? onUpdated;

  /// 补传时几笔一起问 AI：一笔一笔等太慢，攒了几十笔一股脑问会被限流。
  static const int askAtOnce = 5;

  /// 一次 `POST /model/learn` 最多带多少条（服务端上限 500）。
  static const int learnBatchSize = 50;

  /// 在途的那次补传；同一时刻只跑一份，别的调用者等它。
  Future<Map<String, dynamic>>? _replaying;

  /// 装配好的一整套（会话 / 客户端 / 主数据 / 设置 / 管线）。要么全有、要么没有 ——
  /// 中间状态从不发布，并发到达的事件不会撞见「客户端有了、主数据还没有」。
  _Assembly? _assembly;

  /// 登录过期了（令牌到点、被服务端打回）：账先记在本地，重新登录以后补传。
  bool _isSignedOut = false;
  static const String _signedOutHint = '登录过期了 · 打开家账重新登录，这笔会自动补上';

  /// 在途的装配 / 备管线：同一时刻只做一份，其他调用者等同一个 Future。
  Future<_Assembly?>? _assembling;
  Future<CapturePipeline?>? _preparing;
  int _modelStamp = 0;

  LocalCaptureStore get store => _store;

  /// 结果通知上该给哪几个按钮。
  ///
  /// 刚记下时一律「正确 / 修改… / 撤销」（自动入账的那笔点「正确」= 显式认可，也要学）；
  /// 用户操作过一次之后只剩「修改… / 撤销」，撤销掉的什么都不剩。
  /// 光说一句「正确」不算数的没有「正确」：「疑似转账」说不清对的是「转账」还是「花掉了」，没写金额的得补个数。
  static List<String> actionsFor(CaptureDecision? decision, {CaptureDraft? draft, bool afterAction = false}) =>
      switch (decision) {
        CaptureDecision.pending when draft != null && (draft.note == kTransferNote || draft.needsAmount) => const ['edit', 'undo'],
        CaptureDecision.pending => const ['confirm', 'edit', 'undo'],
        CaptureDecision.recorded => afterAction ? const ['edit', 'undo'] : const ['confirm', 'edit', 'undo'],
        _ => const <String>[],
      };

  /// 给原生的「出错」回应（形状与正常回应一致）。
  static Map<String, dynamic> errorResponse(String title, String body) => {
    'decision': 'error',
    'title': title,
    'body': body,
    'actions': const <String>[],
  };

  // ------------------------------------------------------------ Native → Dart

  /// `onNotification({id, package, title, text, bigText, ticker, postedAt, when, since, summary, fresh, more})`
  ///
  /// 和先来的那条说的是同一笔时，回应里多一个 `update`：先来的那条现在该怎么说，它的通知还挂着就照着改。
  Future<Map<String, dynamic>> handleNotification(Object? args) async {
    RawNotification raw;
    try {
      raw = RawNotification.fromMap((args as Map).cast<dynamic, dynamic>());
    } catch (e) {
      return errorResponse('通知格式不对', '$e');
    }
    try {
      var pipeline = await _ensurePipeline();
      if (pipeline == null && (raw.isOld || !const NotificationParser().parse(raw).isPayment)) {
        return _notice(const CaptureOutcome(decision: CaptureDecision.ignored, title: '已忽略', body: '不是支付通知'));
      }
      pipeline ??= await _signedOutPipeline();
      if (pipeline == null) {
        await _log(raw.packageName, '家账还没登录', '打开家账登录后才能自动记账', 'error');
        return errorResponse('家账还没登录', '打开家账登录后，才能自动记账');
      }
      final outcome = await pipeline.handle(raw);
      final hint = outcome.offline && _isSignedOut ? _signedOutHint : null;
      if (!outcome.isQuiet) {
        await _store.appendLog(
          CaptureLogEntry(
            at: _now(),
            package: raw.packageName,
            title: outcome.title,
            body: hint ?? outcome.body,
            decision: outcome.decision.name,
            captureId: outcome.captureId,
            transactionId: outcome.transactionId,
            amountCents: outcome.draft?.amountCents,
            type: outcome.draft?.type,
          ),
        );
      }
      final first = outcome.first;
      if (first != null) await _relog(first);
      return {..._notice(outcome), 'body': ?hint, if (first != null) 'update': _notice(first)};
    } catch (e, st) {
      debugPrint('handleNotification failed: $e\n$st');
      await _log(raw.packageName, '自动记账出错', _short(e), 'error');
      return errorResponse('自动记账出错', _short(e));
    }
  }

  static Map<String, dynamic> _notice(CaptureOutcome outcome) => {
    'decision': outcome.decision.name,
    'title': outcome.title,
    'body': outcome.body,
    if (outcome.captureId != null) 'captureId': outcome.captureId,
    if (outcome.transactionId != null) 'transactionId': outcome.transactionId,
    'actions': outcome.captureId == null
        ? const <String>[]
        : actionsFor(outcome.decision, draft: outcome.draft, afterAction: outcome.isActed),
  };

  /// 补传有了结果：还挂着的通知、「最近捕获」里的那一行跟着改。先改通知：人这会儿点了按钮的话，他点的在后面，不会被盖掉。
  Future<void> _tell(CaptureOutcome outcome, String captureId) async {
    if (outcome.decision == CaptureDecision.ignored) return _say(captureId, '已撤销', '这笔自动记账已删除', const []);
    onUpdated?.call({..._notice(outcome), 'captureId': captureId});
    await _relog(outcome, captureId: captureId);
  }

  Future<void> _say(String captureId, String title, String body, List<String> actions) async {
    onUpdated?.call({'captureId': captureId, 'title': title, 'body': body, 'actions': actions});
    await _store.updateLog(captureId, (e) => e.copyWith(title: title, body: body));
  }

  /// 「最近捕获」里的那一行跟着结论改。
  Future<void> _relog(CaptureOutcome outcome, {String? captureId}) => _store.updateLog(
    captureId ?? outcome.captureId!,
    (e) => e.copyWith(
      title: outcome.title,
      body: outcome.body,
      decision: outcome.decision.name,
      transactionId: outcome.transactionId,
      amountCents: outcome.draft?.amountCents,
      type: outcome.draft?.type,
    ),
  );

  /// `onAction({captureId, action: confirm|undo|reply, text?})`
  Future<Map<String, dynamic>> handleAction(Object? args) async {
    final map = args is Map ? args : const <dynamic, dynamic>{};
    final captureId = '${map['captureId'] ?? ''}';
    final action = '${map['action'] ?? ''}';
    final text = map['text']?.toString() ?? '';
    if (captureId.isEmpty) return _actionResponse('缺少 captureId', '', const <String>[]);
    try {
      final pipeline = await _ensurePipeline() ?? await _signedOutPipeline();
      if (pipeline == null) {
        return _actionResponse('家账还没登录', '打开家账登录后再试', const ['confirm', 'edit', 'undo']);
      }
      final CaptureActionResult result;
      switch (action) {
        case 'confirm':
          result = await pipeline.confirm(captureId);
        case 'undo':
          result = await pipeline.undo(captureId);
        case 'reply':
          if (text.trim().isEmpty) {
            return _actionResponse('没有收到修改内容', '回复板块名、类别名、金额或备注', const ['confirm', 'edit', 'undo']);
          }
          result = await pipeline.applyQuickReply(captureId, text.trim());
        default:
          return _actionResponse('未知动作', action, const <String>[]);
      }
      final after = await _store.loadCapture(captureId);
      final decision = after?.decision;
      final actions = after == null ? const <String>[] : actionsFor(decision, draft: after.draft, afterAction: true);
      final body = _isSignedOut && after != null && after.needsRetry ? _signedOutHint : result.body;
      await _store.updateLog(
        captureId,
        (e) => e.copyWith(
          title: result.title,
          body: body,
          decision: action == 'undo' ? 'undone' : (decision?.name ?? e.decision),
          transactionId: after?.transactionId,
        ),
      );
      return _actionResponse(result.title, body, actions, transactionId: after?.transactionId);
    } catch (e, st) {
      debugPrint('handleAction failed: $e\n$st');
      return _actionResponse('操作失败', _short(e), const ['confirm', 'edit', 'undo']);
    }
  }

  /// `onModelSync`：拉共享模型（版本更新才替换本地），顺便补传没送出去的捕获。
  Future<Map<String, dynamic>> syncModel() async {
    try {
      final assembly = await _ensureAssembly();
      if (assembly == null) return {'ok': false, 'reason': 'no_session'};
      final api = HttpCaptureApi(assembly.client);
      final remote = await api.fetchModel();
      final remoteVersion = (remote['version'] as num?)?.toInt() ?? 0;
      final localCategory = await _store.loadModel(kCategoryModelKey);
      final localVersion = (localCategory?['version'] as num?)?.toInt() ?? -1;
      var updated = false;
      if (remoteVersion > localVersion) {
        for (final key in const [kCategoryModelKey, kFundModelKey]) {
          final model = remote[key];
          if (model is! Map) continue;
          final json = Map<String, dynamic>.from(model);
          // 服务端的类别模型还没训出来（种子对不上这家的类别名）就别拿空模型盖掉本地种子，
          // 本地版本号也不动 —— 下次再比。
          if (key == kCategoryModelKey && ((json['totalDocs'] as num?)?.toInt() ?? 0) == 0) continue;
          final local = key == kCategoryModelKey ? localCategory : await _store.loadModel(key);
          // 内容没变（只是别的模型动了版本）就不重写，也不算「更新了」。
          if (local != null && _sameModel(local, json)) continue;
          json['version'] = remoteVersion;
          await _store.saveModel(key, json);
          updated = true;
        }
        if (updated) {
          _modelStamp++;
          _assembly?.pipeline = null;
        }
      }
      final replayed = await replayPending();
      return {'ok': true, 'version': remoteVersion, 'updated': updated, 'replayed': replayed};
    } catch (e) {
      debugPrint('syncModel failed: $e');
      return {'ok': false, 'reason': _short(e)};
    }
  }

  /// 仅调试：`onE2eLogin({baseUrl, username, password})` —— 用和登录页同一套
  /// [SessionRepo] 落会话，adb 端到端脚本不必在屏幕上打字。
  Future<Map<String, dynamic>> e2eLogin(Object? args) async {
    if (!kDebugMode) return {'ok': false, 'reason': 'release build'};
    final map = args is Map ? args : const <dynamic, dynamic>{};
    try {
      final repo = SessionRepo(secure: _secure, httpClient: _httpClient);
      await repo.connect('${map['baseUrl'] ?? ''}');
      final session = await repo.login('${map['username'] ?? ''}', '${map['password'] ?? ''}');
      _reset();
      return {'ok': true, 'member': session.me.username, 'baseUrl': session.baseUrl};
    } catch (e) {
      return {'ok': false, 'reason': _short(e)};
    }
  }

  /// 网络回来了（某次接口调用成功）：下一轮事件循环里重放一次积压队列。
  void _scheduleReplay() {
    if (!autoReplay || _replaying != null) return;
    unawaited(Future<void>(() async {
      await replayPending();
    }));
  }

  /// 重放所有离线积压：
  ///
  /// 1. 建流水没送到的记录 → 没问到 AI 的先问，再用最新草稿 + clientId 幂等重发（[retryPending]）；
  /// 2. `ops.json` 里的 patch / confirm / delete → 按入队顺序逐条推；
  /// 3. `learn_queue.json` → 分批 `POST /model/learn`。
  ///
  /// 策略与管线一致：4xx 是定论 —— 丢掉这条、给记录记 `syncError`；
  /// 断网 / 5xx / 429 / 登录过期是临时故障 —— 停在这条，下次再来。同一时刻只跑一份，
  /// 每一条都和人正在点的按钮排同一条队（[CapturePipeline.inTurn]）。
  Future<Map<String, dynamic>> replayPending() =>
      _replaying ??= _replay().whenComplete(() => _replaying = null);

  Future<Map<String, dynamic>> _replay() async {
    try {
      final assembly = await _ensureAssembly();
      if (assembly == null) return {'ok': false, 'reason': 'no_session'};
      final api = HttpCaptureApi(assembly.client);

      final created = await retryPending();

      var opsDone = 0;
      var opsDropped = 0;
      var stopped = false;
      for (final op in await _store.pendingOps()) {
        switch (await CapturePipeline.inTurn(() => _replayOp(api, op))) {
          case _Replay.done:
            opsDone++;
          case _Replay.dropped:
            opsDropped++;
          case _Replay.gone:
            break;
          case _Replay.stopped:
            stopped = true;
        }
        if (stopped) break;
      }

      var learned = 0;
      var learnDropped = 0;
      if (!stopped) {
        final r = await _replayLearn(api);
        learned = r.$1;
        learnDropped = r.$2;
        stopped = r.$3;
      }
      return {
        'ok': true,
        'created': created,
        'ops': opsDone,
        'opsDropped': opsDropped,
        'learned': learned,
        'learnDropped': learnDropped,
        'stopped': stopped,
      };
    } catch (e) {
      debugPrint('replayPending failed: $e');
      return {'ok': false, 'reason': _short(e)};
    }
  }

  Future<_Replay> _replayOp(HttpCaptureApi api, CaptureOp op) async {
    // 排队的这会儿，人又点了一次：旧的已经替它先推掉了（[QueuedCaptureApi]）。
    if (!(await _store.pendingOps()).any((o) => o.id == op.id)) return _Replay.gone;
    try {
      await QueuedCaptureApi.sendQueuedOp(api, op);
      await _store.removeOp(op.id);
      await _markSynced(op);
      return _Replay.done;
    } on UnsupportedError {
      // 不认识的类型：老版本留下的，丢掉就好，别把记录标成已同步
      debugPrint('replayPending: dropping unknown op type ${op.type}');
      await _store.removeOp(op.id);
      return _Replay.dropped;
    } on CaptureApiException catch (e) {
      if (!e.isClientError) return _Replay.stopped;
      // 定论：这条不会再成功。删除撞上 404 说明早就删掉了，算成功。
      await _store.removeOp(op.id);
      op.type == 'delete' && e.status == 404 ? await _markSynced(op) : await _markSyncError(op, e.message);
      return _Replay.dropped;
    } catch (_) {
      return _Replay.stopped;
    }
  }

  /// 学习样本分批补发。每发成功一批（或一条）就立刻按 id 出队，临时故障中断后再来
  /// 不会重发已经学过的；一批里有一条坏样本服务端会整批 400，这时逐条重发，只丢坏的那条。
  /// 返回 (补发条数, 丢弃条数, 是否因临时故障停下)。
  Future<(int, int, bool)> _replayLearn(HttpCaptureApi api) async {
    var learned = 0;
    var dropped = 0;
    while (true) {
      final queue = await _store.pendingLearn();
      if (queue.isEmpty) break;
      final batch = queue.take(learnBatchSize).toList();
      try {
        await api.learnJson(batch.map((e) => e.sample).toList());
        await _store.removeLearn(batch.map((e) => e.id));
        learned += batch.length;
      } on CaptureApiException catch (e) {
        if (!e.isClientError) return (learned, dropped, true);
        if (batch.length == 1) {
          await _store.removeLearn([batch.single.id]);
          dropped++;
          continue;
        }
        for (final entry in batch) {
          try {
            await api.learnJson([entry.sample]);
            await _store.removeLearn([entry.id]);
            learned++;
          } on CaptureApiException catch (e2) {
            if (!e2.isClientError) return (learned, dropped, true);
            await _store.removeLearn([entry.id]);
            dropped++;
          } catch (_) {
            return (learned, dropped, true);
          }
        }
      } catch (_) {
        return (learned, dropped, true);
      }
      // 保险：这一批的 id 按理都已出队；底账被并发改写导致没删掉时，交给下一次重放，别原地打转。
      final left = (await _store.pendingLearn()).map((e) => e.id).toSet();
      if (batch.any((e) => left.contains(e.id))) return (learned, dropped, true);
    }
    return (learned, dropped, false);
  }

  Future<CaptureRecord?> _recordOf(CaptureOp op) async {
    final captureId = op.captureId.isNotEmpty
        ? op.captureId
        : await _store.captureIdForTransaction(op.transactionId);
    return captureId == null ? null : _store.loadCapture(captureId);
  }

  /// 这条记录的动作都推完了才算同步。
  Future<void> _markSynced(CaptureOp op) async {
    final record = await _recordOf(op);
    if (record == null) return;
    final remaining = await _store.pendingOps();
    if (remaining.any((o) => o.transactionId == op.transactionId)) return;
    final synced = record.copyWith(synced: true, clearSyncError: true);
    await _store.saveCapture(synced);
    final outcome = (await _ensurePipeline())?.outcomeOf(synced, acted: op.payload ?? const {});
    if (outcome != null) await _tell(outcome, record.captureId);
  }

  Future<void> _markSyncError(CaptureOp op, String message) async {
    final record = await _recordOf(op);
    if (record == null) return;
    await _store.saveCapture(record.copyWith(synced: false, syncError: message));
    await _say(record.captureId, '改动未同步', '$message · 点击打开处理', const ['edit', 'undo']);
  }

  /// 把「建流水时没送到」的记录重发一遍（clientId 幂等）。返回补上的条数。
  /// 分几批：一批里没问到 AI 的一起问，再按先后一笔一笔送；送不出去就到此为止。
  Future<int> retryPending() async {
    final waiting = await _store.pendingUploads();
    final pipeline = waiting.isEmpty ? null : await _ensurePipeline();
    if (pipeline == null) return 0;
    var n = 0;
    for (var i = 0; i < waiting.length; i += askAtOnce) {
      final batch = [for (final r in waiting.skip(i).take(askAtOnce)) r.captureId];
      await Future.wait(batch.map(pipeline.askLate));
      for (final captureId in batch) {
        if (CapturePipeline.isDeciding(captureId)) continue;
        final outcome = await pipeline.resendWaiting(captureId);
        if (outcome == null) continue;
        if (outcome.offline) return n; // 断网、服务端暂时不行，下次再来
        await _tell(outcome, captureId);
        if (outcome.first case final first?) await _tell(first, first.captureId!);
        if (outcome.transactionId != null || outcome.decision == CaptureDecision.duplicate) n++;
      }
    }
    return n;
  }

  // ------------------------------------------------------------ 装配

  /// 取装配好的一套；没登录返回 null。并发调用共用同一个在途 Future。
  Future<_Assembly?> _ensureAssembly() {
    final inFlight = _assembling;
    if (inFlight != null) return inFlight;
    final future = _assemble();
    _assembling = future;
    return future.whenComplete(() {
      if (identical(_assembling, future)) _assembling = null;
    });
  }

  Future<_Assembly?> _assemble() async {
    final sessionRepo = SessionRepo(secure: _secure, httpClient: _httpClient);
    final session = await sessionRepo.restore();
    _isSignedOut = session == null;
    if (session == null) {
      _reset();
      return null;
    }
    final current = _assembly;
    if (current != null &&
        current.session.token == session.token &&
        current.session.baseUrl == session.baseUrl) {
      current.session = session; // 成员资料可能变了，令牌没变就不用重建
      return current;
    }

    // 全部就位再发布；中途任何一步失败都不留半成品。
    final client = ApiClient(
      baseUrl: session.baseUrl,
      token: session.token,
      inner: _httpClient,
      timeout: apiTimeout,
    );
    // 令牌被服务端打回（过期 / 吊销）：这里是独立的后台引擎，拿不到主应用的 Riverpod 容器，
    // 只把安全存储里的会话删掉 —— 下一个事件来时 restore() 读不到会话，这套装配自然拆掉，
    // 不再拿这个令牌发请求；主应用下次请求撞上 401、或下次启动 restore() 时自然回登录页。
    client.onUnauthorized = () {
      _isSignedOut = true;
      unawaited(_dropSession(session.token));
    };
    LedgerRepo? ledger;
    try {
      final overlay = _OverlayLocalStore(_cache);
      ledger = LedgerRepo(api: client, store: overlay);
      await ledger.load();
      final settingsRepo = SettingsRepo(api: client, store: overlay);
      final settings = await settingsRepo.cached() ?? const Settings();
      final merchantsRepo = MerchantsRepo(api: client, store: overlay);
      final next = _Assembly(
        session: session,
        client: client,
        ledger: ledger,
        settingsRepo: settingsRepo,
        settings: settings,
        merchantsRepo: merchantsRepo,
        memory: await merchantsRepo.cached() ?? MerchantMemory.empty,
      );
      _reset();
      _assembly = next;
      return next;
    } catch (_) {
      ledger?.dispose();
      if (_httpClient == null) client.close();
      _reset();
      rethrow;
    }
  }

  /// 取可用的管线；并发调用共用同一个在途 Future（主数据同步、种子训练都只做一遍）。
  Future<CapturePipeline?> _ensurePipeline() {
    final inFlight = _preparing;
    if (inFlight != null) return inFlight;
    final future = _preparePipeline();
    _preparing = future;
    return future.whenComplete(() {
      if (identical(_preparing, future)) _preparing = null;
    });
  }

  Future<CapturePipeline?> _preparePipeline() async {
    final a = await _ensureAssembly();
    if (a == null) return null;

    final now = _now();
    final stale = a.lastSync == null || now.difference(a.lastSync!) > syncInterval;
    if (stale || a.ledger.snapshot.isEmpty) {
      try {
        await a.ledger.sync();
        a.lastSync = now;
      } catch (_) {
        // 离线：用缓存
      }
      try {
        a.settings = await a.settingsRepo.fetch();
      } catch (_) {
        a.settings = await a.settingsRepo.cached() ?? a.settings;
      }
      try {
        a.memory = await a.merchantsRepo.fetch();
      } catch (_) {
        // 老服务端没有这个接口，或者离线：手上那份接着用
      }
    }

    final snapshot = a.ledger.snapshot;
    final fingerprint = [
      a.session.token.hashCode,
      a.session.me.id,
      a.ledger.epoch,
      snapshot.seq,
      jsonEncode(a.settings.capture.toJson()),
      a.memory.fingerprint,
      _modelStamp,
    ].join('|');
    if (a.pipeline == null || fingerprint != a.fingerprint) {
      a.pipeline = await buildPipeline(
        store: _store,
        api: QueuedCaptureApi(
          HttpCaptureApi(
            a.client,
            aiEnabled: a.settings.capture.aiTrigger != 'off',
            providerId: a.settings.capture.aiProviderId,
          ),
          _store,
          onSuccess: _scheduleReplay,
          now: _now,
        ),
        ledger: snapshot,
        settings: a.settings.capture,
        memberId: a.session.me.id,
        memory: a.memory,
        now: _now,
      );
      a.fingerprint = fingerprint;
    }
    return a.pipeline;
  }

  /// 登录过期了：拿手机里存着的主数据照样归类，记在本地，重新登录以后和断网时记的一起补传。
  /// 一个月不登就到期，这期间付的钱不能就这么没了。自己退出登录的，主数据跟着清掉了，回 null：不记。
  Future<CapturePipeline?> _signedOutPipeline() async {
    final cache = _OverlayLocalStore(_cache);
    final offline = ApiClient(baseUrl: ''); // 只读缓存，用不上
    final ledger = LedgerRepo(api: offline, store: cache);
    try {
      await ledger.load();
      if (ledger.snapshot.isEmpty) return null;
      final settings = await SettingsRepo(api: offline, store: cache).cached() ?? const Settings();
      return await buildPipeline(
        store: _store,
        api: QueuedCaptureApi(HttpCaptureApi(null), _store, now: _now),
        ledger: ledger.snapshot,
        settings: settings.capture,
        memberId: '', // 谁登回来就算谁的，服务端填
        memory: await MerchantsRepo(api: offline, store: cache).cached(),
        now: _now,
      );
    } finally {
      ledger.dispose();
      offline.close();
    }
  }

  void _reset() {
    final old = _assembly;
    _assembly = null;
    if (old == null) return;
    old.ledger.dispose();
    if (_httpClient == null) old.client.close();
  }

  /// 删安全存储里的会话；删不掉也不能让后台管线崩 —— 下次启动 restore() 还会再判一次。
  /// 这当口人已经重新登录了（存着的换成了别的令牌），就不能把新的也踢掉。
  Future<void> _dropSession(String token) async {
    try {
      final repo = SessionRepo(secure: _secure, httpClient: _httpClient);
      if ((await repo.restore())?.token == token) await repo.dropSession();
    } catch (e) {
      debugPrint('capture: 删过期会话失败 $e');
    }
  }

  /// 两份模型内容是否一样（版本号不算）。
  static bool _sameModel(Map<String, dynamic> a, Map<String, dynamic> b) =>
      a['totalDocs'] == b['totalDocs'] &&
      a['vocab'] == b['vocab'] &&
      jsonEncode(a['classes'] ?? const {}) == jsonEncode(b['classes'] ?? const {});

  Future<void> _log(String package, String title, String body, String decision) =>
      _store.appendLog(
        CaptureLogEntry(at: _now(), package: package, title: title, body: body, decision: decision),
      );

  static Map<String, dynamic> _actionResponse(
    String title,
    String body,
    List<String> actions, {
    String? transactionId,
  }) => {
    'title': title,
    'body': body,
    'actions': actions,
    if (transactionId != null) 'transactionId': transactionId,
  };

  static String _short(Object e) {
    final s = e is CaptureNetworkException
        ? e.message
        : e is CaptureApiException
        ? e.message
        : e is ApiException
        ? e.message
        : '$e';
    return s.length > 120 ? '${s.substring(0, 120)}…' : s;
  }
}

/// 离线队列里的一条推得怎么样：推成了、丢掉了、轮到时已经没了、断网先停下。
enum _Replay { done, dropped, gone, stopped }

/// 一次登录对应的一整套运行时对象。字段可变，但整个对象只在全部就位后才挂到运行时上。
class _Assembly {
  _Assembly({
    required this.session,
    required this.client,
    required this.ledger,
    required this.settingsRepo,
    required this.settings,
    required this.merchantsRepo,
    required this.memory,
  });

  Session session;
  final ApiClient client;
  final LedgerRepo ledger;
  final SettingsRepo settingsRepo;
  Settings settings;
  final MerchantsRepo merchantsRepo;
  MerchantMemory memory;
  DateTime? lastSync;
  CapturePipeline? pipeline;
  String? fingerprint;
}

/// 读走主引擎写好的缓存文件，写只落在内存：headless 与主引擎各写同一份 JSON
/// 会互相覆盖，后台这边索性不写盘。
class _OverlayLocalStore implements LocalStore {
  _OverlayLocalStore(this._base);

  final LocalStore _base;
  final Map<String, String> _memory = {};

  @override
  Future<T?> read<T>(String key) async {
    final raw = _memory[key];
    if (raw != null) {
      final value = jsonDecode(raw);
      return value is T ? value : null;
    }
    return _base.read<T>(key);
  }

  @override
  Future<void> write(String key, Object json) async {
    _memory[key] = jsonEncode(json);
  }

  @override
  Future<void> remove(String key) async => _memory.remove(key);

  @override
  Future<void> clear() async => _memory.clear();
}
