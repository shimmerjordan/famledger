import 'package:flutter/material.dart';

import '../../core/dates.dart';

/// 日期、时间各一个按钮，点开系统选择器；改日期不动时间，改时间不动日期。
class DateTimeButtons extends StatelessWidget {
  const DateTimeButtons({super.key, required this.value, required this.onChanged});

  final DateTime value;
  final ValueChanged<DateTime> onChanged;

  Future<void> _pickDate(BuildContext context) async {
    final picked = await showDatePicker(
      context: context,
      initialDate: value,
      firstDate: DateTime(2000),
      lastDate: DateTime(value.year + 5),
    );
    if (picked == null) return;
    onChanged(DateTime(picked.year, picked.month, picked.day, value.hour, value.minute));
  }

  Future<void> _pickTime(BuildContext context) async {
    final picked = await showTimePicker(context: context, initialTime: TimeOfDay.fromDateTime(value));
    if (picked == null) return;
    onChanged(DateTime(value.year, value.month, value.day, picked.hour, picked.minute));
  }

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(
        child: OutlinedButton.icon(
          onPressed: () => _pickDate(context),
          icon: const Icon(Icons.today_outlined, size: 18),
          label: Text(Dates.dayLabel(value)),
        ),
      ),
      const SizedBox(width: 8),
      Expanded(
        child: OutlinedButton.icon(
          onPressed: () => _pickTime(context),
          icon: const Icon(Icons.schedule_outlined, size: 18),
          label: Text(Dates.timeLabel(value)),
        ),
      ),
    ],
  );
}
