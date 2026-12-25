import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../core/dates.dart';
import '../../data/models/models.dart';
import '../widgets/widgets.dart';

/// 「币种与汇率」：基准币、常驻显示哪几种、现在的汇率。
///
/// - 基准币（[Settings.currency]）：预算、图表和「换算」都折成它；各条目仍按自己的币种存，改它不动已记的账。
/// - 常驻显示（[UiSettings.displayCurrencies]）：合计按币种分开写，这几种有数就一直显示，其余收进「+N 种」。
/// - 汇率由服务端自己抓（6 小时一次，见 server/src/modules/fx.js）。换了基准币、添了还没有汇率的币种，
///   这里接着就让它抓一次，不用人再去点「刷新」。
///
/// 改设置和汇率都要管理员，成员只能看。
class CurrencyPage extends ConsumerStatefulWidget {
  const CurrencyPage({super.key});

  @override
  ConsumerState<CurrencyPage> createState() => _CurrencyPageState();
}

/// 页面上的三块：哪一块没做成，话就写在哪一块底下。
enum _Part { base, display, rates }

class _CurrencyPageState extends ConsumerState<CurrencyPage> {
  /// 存完还要接着抓汇率，那时人可能已经走了：先拿好，不经过 `ref`。
  late final ProviderContainer _container = ProviderScope.containerOf(context, listen: false);

  /// 刚点的、还在存的值：先照着显示，没存成再退回去。
  String? _base;
  List<String>? _display;
  bool _savingDisplay = false;

  bool _refreshing = false;
  bool _showAll = false;

  /// 这次进来点过的币种：取消了也留在原处，点错了还能点回来。
  final Set<String> _touched = {};

  /// 上次抓的时候没抓到的。
  List<String> _failed = const [];
  (_Part, String)? _error;

  void _update(VoidCallback change) {
    if (mounted) setState(change);
  }

  void _fail(_Part part, String message) => _update(() => _error = (part, message));

  // ------------------------------------------------------------ 动作

  Future<void> _setBase(String code) async {
    setState(() {
      _base = code;
      _error = null;
    });
    try {
      await _container.read(settingsProvider.notifier).patch({'currency': code});
    } catch (e) {
      _fail(_Part.base, '没改成：${describeError(e)}');
      return;
    } finally {
      _update(() => _base = null);
    }
    // 汇率是一对一对存的，换了基准币要重抓一遍。
    await _refreshRates();
  }

  Future<void> _toggleDisplay(String code, bool on) async {
    final List<String> current = _display ?? _container.read(displayCurrenciesProvider);
    final next = [
      for (final c in current)
        if (c.toUpperCase() != code) c,
      if (on) code,
    ];
    if (next.isEmpty) {
      _fail(_Part.display, '至少留一个。');
      return;
    }
    setState(() {
      _touched.add(code);
      _display = next;
      _error = null;
    });
    // 连着点几个：正在存的那次回来，会接着存最后的样子。
    if (_savingDisplay) return;
    _savingDisplay = true;
    try {
      List<String> sent;
      do {
        sent = _display!;
        await _container.read(settingsProvider.notifier).patch({
          'ui': {'displayCurrencies': sent},
        });
      } while (!identical(sent, _display));
      final fx = _container.read(fxRatesProvider);
      if (sent.any((c) => c.toUpperCase() != fx.base && !fx.rates.containsKey(c.toUpperCase()))) {
        await _refreshRates();
      }
    } catch (e) {
      _fail(_Part.display, '没改成：${describeError(e)}');
    } finally {
      _savingDisplay = false;
      _update(() => _display = null);
    }
  }

  Future<void> _refreshRates() async {
    _update(() {
      _refreshing = true;
      _failed = const [];
      _error = null;
    });
    try {
      final res = await _container.read(apiProvider).post('/fx/refresh', const {});
      final failed = [for (final f in (res['failed'] as List?) ?? const []) '${(f as Map)['currency']}'];
      _update(() => _failed = failed);
    } catch (e) {
      _fail(_Part.rates, '没刷新成：${describeError(e)}');
    }
    // 总览里带着服务端算合计用的同一份汇率，重拉一次，这里和各页的「换算」就都是新的。
    _container.invalidate(statsProvider);
    if (!mounted) return;
    await _container.read(statsProvider(Dates.currentMonth()).future).then<void>((_) {}, onError: (_) {});
    _update(() => _refreshing = false);
  }

  Future<void> _editRate(String currency, FxRates fx) async {
    final choice = await showDialog<_RateChoice>(
      context: context,
      builder: (_) => _RateDialog(
        currency: currency,
        base: fx.base,
        rateE6: fx.rates[currency],
        manual: fx.manual.contains(currency),
      ),
    );
    if (choice == null || !mounted) return;
    setState(() => _error = null);
    try {
      final api = _container.read(apiProvider);
      final rateE6 = choice.rateE6;
      if (rateE6 == null) {
        await api.delete('/fx/rates/$currency');
      } else {
        await api.put('/fx/rates/$currency', {'rateE6': rateE6});
      }
      _container.invalidate(statsProvider);
    } catch (e) {
      _fail(_Part.rates, '没改成：${describeError(e)}');
    }
  }

  // ------------------------------------------------------------ 界面

  @override
  Widget build(BuildContext context) {
    final isAdmin = ref.watch(sessionProvider)?.me.isAdmin ?? false;
    return Scaffold(
      appBar: AppBar(title: const Text('币种与汇率')),
      body: AsyncValueView<Settings>(
        value: ref.watch(settingsProvider),
        onRetry: () => ref.invalidate(settingsProvider),
        loading: const SkeletonList(rows: 4),
        data: (settings) {
          final overview = ref.watch(statsProvider(Dates.currentMonth()));
          final base = (_base ?? settings.currency).toUpperCase();
          final display = [for (final c in _display ?? ref.watch(displayCurrenciesProvider)) c.toUpperCase()];
          return ReadableListView(
            maxWidth: 720,
            padding: const EdgeInsets.only(top: 8, bottom: 40),
            children: [
              if (!isAdmin) const _Note('只有管理员能改。'),
              _baseRow(base, isAdmin),
              ..._errorAt(_Part.base),
              const SizedBox(height: LedgerLayout.groupGap),
              const SectionHeader('常驻显示的币种', padding: _headerPadding),
              const _Note('合计里这几种有数就一直显示，其余收进「+N 种」。'),
              const SizedBox(height: 12),
              _displayChips(display, base: base, fx: overview.valueOrNull?.fx, isAdmin: isAdmin),
              ..._errorAt(_Part.display),
              const SizedBox(height: LedgerLayout.groupGap),
              AsyncValueView(
                value: overview,
                onRetry: () => ref.invalidate(statsProvider),
                loading: const SkeletonList(rows: 2),
                data: (o) => _rates(o.fx, isAdmin),
              ),
              ..._errorAt(_Part.rates),
            ],
          );
        },
      ),
    );
  }

  static const _headerPadding = EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding);

  List<Widget> _errorAt(_Part part) => [
    if (_error case (final at, final message) when at == part)
      InlineError(message: message, padding: const EdgeInsets.fromLTRB(16, 12, 16, 0)),
  ];

  Widget _baseRow(String base, bool isAdmin) {
    const known = [...kCommonCurrencies, ...kMoreCurrencies];
    return ListTile(
      title: const Text('基准币'),
      subtitle: const Text('预算、图表和「换算」都折成它，不动已记的账'),
      trailing: isAdmin
          ? DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                key: const ValueKey('base-currency'),
                value: base,
                borderRadius: BorderRadius.circular(LedgerShapes.control),
                items: [
                  for (final c in [...known, if (!known.contains(base)) base])
                    DropdownMenuItem(value: c, child: Text(currencyName(c))),
                ],
                // 正在存的时候先不接：换两次就要抓两遍汇率。
                onChanged: _base != null || _refreshing
                    ? null
                    : (c) {
                        if (c != null && c != base) _setBase(c);
                      },
              ),
            )
          : Text(currencyName(base), style: Theme.of(context).textTheme.bodyLarge),
    );
  }

  Widget _displayChips(List<String> display, {required String base, required FxRates? fx, required bool isAdmin}) {
    const known = [...kCommonCurrencies, ...kMoreCurrencies];
    if (!isAdmin) {
      return _Note(display.map(currencyName).join('、'), strong: true);
    }
    // 平时只列用得着的：选上的、账本里有的、刚点过的；其余点「更多币种」再列出来。
    final near = {...display, base, ...?fx?.rates.keys, ...?fx?.missing, ..._touched};
    final shown = [
      for (final c in known)
        if (_showAll || near.contains(c)) c,
      for (final c in near)
        if (!known.contains(c)) c,
    ];
    return Padding(
      padding: _headerPadding,
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final c in shown)
            FilterChip(
              key: ValueKey('display-$c'),
              label: Text(currencyName(c)),
              selected: display.contains(c),
              onSelected: (on) => _toggleDisplay(c, on),
            ),
          if (!_showAll && shown.length < known.length)
            ActionChip(
              key: const ValueKey('display-more'),
              avatar: const Icon(Icons.expand_more, size: 18),
              label: const Text('更多币种'),
              onPressed: () => setState(() => _showAll = true),
            ),
        ],
      ),
    );
  }

  Widget _rates(FxRates fx, bool isAdmin) {
    final asOf = fx.asOf == null ? null : DateTime.tryParse(fx.asOf!);
    final codes = fx.rates.keys.toList()..sort();
    final foreign = codes.isNotEmpty || fx.missing.isNotEmpty;
    // 没抓到、但手里有旧价的才用说；一次都没抓到过的在下面自己有一行。
    final stale = _failed.where((c) => fx.rates.containsKey(c) && !fx.manual.contains(c));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(
          '汇率',
          padding: _headerPadding,
          trailing: isAdmin && foreign
              ? TextButton(
                  key: const ValueKey('rates-refresh'),
                  onPressed: _refreshing ? null : _refreshRates,
                  child: const Text('刷新'),
                )
              : null,
        ),
        _Note(
          _refreshing
              ? '正在取最新汇率…'
              : !foreign
              ? '现在只用到${currencyName(fx.base)}，用到外币时会自动取汇率。'
              : asOf == null
              ? '每 6 小时自动更新'
              : '每 6 小时自动更新 · 上次 ${Dates.dateTimeLabel(asOf.toLocal())}',
        ),
        if (stale.isNotEmpty) _Note('${stale.map(currencyName).join('、')}这次没抓到，先用旧的。'),
        for (final c in codes)
          _RateRow(
            currency: c,
            value: '${rateText(fx.rates[c]!)} ${currencyName(fx.base)}',
            note: fx.manual.contains(c) ? '手填的，不跟着更新' : null,
            onTap: isAdmin ? () => _editRate(c, fx) : null,
          ),
        for (final c in fx.missing)
          _RateRow(
            currency: c,
            value: '没抓到',
            missing: true,
            note: isAdmin ? '合计里先按 0 算，点一下手填' : '合计里先按 0 算',
            onTap: isAdmin ? () => _editRate(c, fx) : null,
          ),
      ],
    );
  }
}

/// 「1 单位外币 = 多少基准币」。服务端存的是反过来的（1 基准币 = rateE6 / 1e6 外币），人习惯看这个方向。
/// 小于 1 的留四位有效数字：韩元、日元写成「0.0052」就差了一大截。
String rateText(int rateE6) {
  final per = 1e6 / rateE6;
  if (per >= 100) return per.toStringAsFixed(2);
  return per >= 1 ? per.toStringAsFixed(4) : per.toStringAsPrecision(4);
}

/// 一行汇率：「1 美元」……「7.1000 人民币」。
class _RateRow extends StatelessWidget {
  const _RateRow({required this.currency, required this.value, this.note, this.missing = false, this.onTap});

  final String currency;
  final String value;
  final String? note;
  final bool missing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      // 只有一行时，别把上面那句「每 6 小时自动更新」也念进这个按钮。
      container: true,
      child: ListTile(
        key: ValueKey('rate-$currency'),
        // 不用 trailing：大字号时「7.1000 人民币」能占满整行，放在标题里才会自己折行。
        title: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Flexible(child: Text('1 ${currencyName(currency)}')),
            const SizedBox(width: 16),
            Flexible(
              child: Text(
                value,
                textAlign: TextAlign.end,
                style: theme.textTheme.bodyLarge?.copyWith(
                  color: missing ? theme.colorScheme.error : null,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
        ),
        subtitle: note == null ? null : Text(note!),
        onTap: onTap,
      ),
    );
  }
}

class _Note extends StatelessWidget {
  const _Note(this.text, {this.strong = false});

  final String text;

  /// 是内容不是说明：用正文字号。
  final bool strong;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
      child: Text(this.text, style: strong ? text.bodyLarge : text.bodySmall),
    );
  }
}

/// 手填的结果；[rateE6] 为 null = 恢复自动。
class _RateChoice {
  const _RateChoice(this.rateE6);

  final int? rateE6;
}

/// 手填一个汇率（「1 美元 = 7.10 人民币」这样填），或者恢复自动。
class _RateDialog extends StatefulWidget {
  const _RateDialog({required this.currency, required this.base, required this.rateE6, required this.manual});

  final String currency;
  final String base;
  final int? rateE6;
  final bool manual;

  @override
  State<_RateDialog> createState() => _RateDialogState();
}

class _RateDialogState extends State<_RateDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.rateE6 == null ? '' : rateText(widget.rateE6!),
  );
  bool _invalid = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final per = double.tryParse(_controller.text.trim().replaceAll(',', ''));
    final rateE6 = per == null || !per.isFinite || per <= 0 ? 0 : (1e6 / per).round();
    if (rateE6 < 1) {
      setState(() => _invalid = true);
      return;
    }
    Navigator.of(context).pop(_RateChoice(rateE6));
  }

  @override
  Widget build(BuildContext context) {
    final name = currencyName(widget.currency);
    return AlertDialog(
      scrollable: true,
      title: Text('$name的汇率'),
      content: TextField(
        key: const ValueKey('rate-input'),
        controller: _controller,
        autofocus: true,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        onChanged: (_) {
          if (_invalid) setState(() => _invalid = false);
        },
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(
          prefixText: '1 $name = ',
          suffixText: currencyName(widget.base),
          errorText: _invalid ? '汇率填个正数，例如 7.10' : null,
          helperText: '手填的不会被自动更新改掉。',
          helperMaxLines: 2,
        ),
      ),
      actions: [
        if (widget.manual)
          TextButton(
            key: const ValueKey('rate-auto'),
            onPressed: () => Navigator.of(context).pop(const _RateChoice(null)),
            child: const Text('恢复自动'),
          ),
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('取消')),
        FilledButton(key: const ValueKey('rate-save'), onPressed: _submit, child: const Text('用这个')),
      ],
    );
  }
}
