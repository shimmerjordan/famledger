import 'package:flutter/material.dart';

/// 英雄数字底下的一小格：小字名目在上、值在下。
class LabeledCell extends StatelessWidget {
  const LabeledCell(this.label, this.child, {super.key});

  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: [
      Text(label, style: Theme.of(context).textTheme.bodySmall),
      const SizedBox(height: 2),
      child,
    ],
  );
}
