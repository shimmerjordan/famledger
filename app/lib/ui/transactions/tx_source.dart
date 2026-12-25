import '../../capture/source_profiles.dart';
import '../../data/models/models.dart';

/// 这笔账从哪儿来的：支付宝、微信、银行短信……认不出是哪个应用就说「通知」「分享」。
///
/// [Transaction.sourceApp] 存的是包名（`com.eg.android.AlipayGphone`），不能直接给人看；早先存了名字的照原样。
String txSourceName(Transaction tx) {
  final app = tx.sourceApp?.trim() ?? '';
  if (app.isEmpty) return tx.sourceLabel;
  final known = SourceProfile.forPackage(app);
  if (known.id != SourceProfile.generic.id) return known.displayName;
  return app.contains('.') ? tx.sourceLabel : app;
}
