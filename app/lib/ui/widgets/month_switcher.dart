import 'package:flutter/material.dart';

import '../../app/theme.dart';
import '../../core/dates.dart';

/// 月份切换：‹ 2026年9月 ›，点中间的月份直接挑最近 12 个月里的一个。
/// 未来的月份没有数据，右箭头到当月为止。
class MonthSwitcher extends StatelessWidget {
  const MonthSwitcher({super.key, required this.month, required this.onChanged});

  /// `YYYY-MM`
  final String month;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final current = Dates.currentMonth();
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          tooltip: '上一月',
          onPressed: () => onChanged(Dates.shiftMonth(month, -1)),
          icon: const Icon(Icons.chevron_left),
        ),
        PopupMenuButton<String>(
          tooltip: '选择月份',
          initialValue: month,
          position: PopupMenuPosition.under,
          borderRadius: BorderRadius.circular(LedgerShapes.control),
          onSelected: onChanged,
          itemBuilder: (context) => [
            for (var i = 0; i < 12; i++)
              PopupMenuItem(
                value: Dates.shiftMonth(current, -i),
                child: Text(Dates.monthLabel(Dates.shiftMonth(current, -i))),
              ),
          ],
          child: Container(
            height: 48,
            alignment: Alignment.center,
            // 大字号只放到顶栏标题的那个上限（AppBar 的标题就是 1.34）：放在 actions 里时
            // 没人替它收着，会把标题挤没。
            child: MediaQuery.withClampedTextScaling(
              maxScaleFactor: 1.34,
              child: Text(Dates.monthLabel(month), style: theme.textTheme.titleMedium),
            ),
          ),
        ),
        IconButton(
          tooltip: '下一月',
          onPressed: month.compareTo(current) < 0 ? () => onChanged(Dates.shiftMonth(month, 1)) : null,
          icon: const Icon(Icons.chevron_right),
        ),
      ],
    );
  }
}
