import 'package:flutter/material.dart';

/// 图表里的一份：名字、金额、颜色，外加可选的图标与上月金额（算环比用）。
class AnalysisSlice {
  const AnalysisSlice({
    required this.id,
    required this.label,
    required this.cents,
    required this.color,
    this.icon,
    this.previousCents,
  });

  final String id;
  final String label;
  final int cents;
  final Color color;

  /// [kCategoryIcons] 里的名字。
  final String? icon;

  /// 上个月同一项的金额；null = 上个月的数据还没来，不显示环比。
  final int? previousCents;
}

/// 图例上的小色块。图表永远配图例，不让颜色单独承载信息（DESIGN.md）。
class ChartSwatch extends StatelessWidget {
  const ChartSwatch(this.color, {super.key, this.size = 10});

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    decoration: BoxDecoration(
      color: color,
      borderRadius: BorderRadius.circular(2),
    ),
  );
}

/// 环比文案：`null` 表示上个月没数据，不硬凑一个百分比。
String? momLabel(int current, int? previous) {
  if (previous == null) return null;
  if (previous == 0) return current == 0 ? null : '上月没花';
  final delta = (current - previous) / previous;
  if (delta.abs() < 0.005) return '环比持平';
  final percent = (delta.abs() * 100).round();
  return delta > 0 ? '环比 +$percent%' : '环比 −$percent%';
}
