import 'dart:async';

import '../../capture/classifier.dart';
import '../../capture/merchant_memory.dart' show isNoticeLabel;
import '../../capture/pipeline.dart' show LearnSample, kTransferNote;
import '../../data/models/models.dart';
import '../../data/repos/transactions_repo.dart';

/// 人亲手定下的类别 / 板块，拿去教全家共用的识别模型：下次同类的自动记账就照这个来。
///
/// 只教改过的那一项（没动过的传 null）。没有商户也没有备注的学不到东西，转账不靠模型分类，都跳过。
/// 教不成不打扰人：账已经记好了，断网时由队列补发。
///
/// 收仓库而不是 `ref`：存完这一下页面可能已经关了，那时 `ref` 不能再用。
void teachModel(TransactionsRepo repo, Iterable<Transaction> txs, {String? categoryId, String? fundId}) {
  final samples = learnSamplesOf(txs, categoryId: categoryId, fundId: fundId);
  if (samples.isEmpty) return;
  unawaited(_send(repo, samples));
}

Future<void> _send(TransactionsRepo repo, List<Map<String, dynamic>> samples) async {
  for (var i = 0; i < samples.length; i += _batch) {
    try {
      await repo.learn(samples.sublist(i, i + _batch > samples.length ? samples.length : i + _batch));
    } catch (_) {
      return;
    }
  }
}

/// `POST /model/learn` 一次最多收这么多条。
const int _batch = 500;

/// 服务端对商户名的长度上限（超了整批 400）。
const int _maxMerchant = 100;

/// 流水 → 训练样本。文本与自动记账喂给模型的那一份同口径：有商户只用商户，没有才用备注。
List<Map<String, dynamic>> learnSamplesOf(
  Iterable<Transaction> txs, {
  String? categoryId,
  String? fundId,
}) {
  if (categoryId == null && fundId == null) return const [];
  return [
    for (final tx in txs)
      if (!tx.isTransfer && _textOf(tx).isNotEmpty)
        LearnSample(
          text: _textOf(tx),
          features: CaptureFeatures(
            merchant: _clip(_shopOf(tx)),
            direction: tx.type,
            amountCents: tx.amountCents,
            hour: tx.occurredAt.hour,
            weekday: tx.occurredAt.weekday,
            memberId: tx.memberId ?? '',
          ),
          categoryId: categoryId,
          fundId: fundId,
        ).toJson(),
  ];
}

/// 「交易提醒」「支付宝」不是哪家店：教了它，以后走支付宝的每一笔都跟着归过去。
String _shopOf(Transaction tx) => isNoticeLabel(tx.merchant) ? '' : tx.merchant!.trim();

String _textOf(Transaction tx) {
  final shop = _shopOf(tx);
  final note = tx.note?.trim() ?? '';
  return shop.isNotEmpty || note == kTransferNote ? shop : note;
}

String _clip(String text) =>
    text.runes.length <= _maxMerchant ? text : String.fromCharCodes(text.runes.take(_maxMerchant));
