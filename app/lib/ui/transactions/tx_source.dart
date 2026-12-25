import '../../capture/source_profiles.dart';
import '../../data/models/models.dart';

/// 这笔账从哪儿来的：支付宝、微信、银行短信……认不出是哪个应用就说「通知」「分享」。
///
/// [Transaction.sourceApp] 多半是包名（`com.eg.android.AlipayGphone`），不能直接给人看；存的就是名字的照原样。
String txSourceName(Transaction tx) {
  final app = tx.sourceApp?.trim() ?? '';
  final isUnknown = app.isEmpty || (app.contains('.') && SourceProfile.forPackage(app).id == SourceProfile.generic.id);
  return isUnknown ? tx.sourceLabel : SourceProfile.displayNameOfSource(app);
}
