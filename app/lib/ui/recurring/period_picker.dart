import 'package:flutter/material.dart';

import '../../data/models/models.dart';

/// 多久重复一次。[allowNone] 时多一个「不重复」（回调 null）：记一笔、流水详情里它是默认值。
class RecurringPeriodPicker extends StatelessWidget {
  const RecurringPeriodPicker({
    super.key,
    required this.value,
    required this.onChanged,
    this.allowNone = true,
  });

  final String? value;
  final ValueChanged<String?> onChanged;
  final bool allowNone;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 8,
    children: [
      if (allowNone)
        ChoiceChip(
          key: const ValueKey('repeat-none'),
          label: const Text('不重复'),
          selected: value == null,
          onSelected: (_) => onChanged(null),
        ),
      for (final period in Recurring.periods)
        ChoiceChip(
          key: ValueKey('repeat-$period'),
          label: Text(Recurring.periodLabels[period]!),
          selected: value == period,
          onSelected: (_) => onChanged(period),
        ),
    ],
  );
}
