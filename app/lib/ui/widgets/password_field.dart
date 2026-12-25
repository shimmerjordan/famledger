import 'package:flutter/material.dart';

/// 密码、口令、密钥这类不给旁人看的输入框：平时遮着，点右边的小眼睛看一眼 ——
/// 自己看得见打了什么，就不用再输第二遍。
class PasswordField extends StatefulWidget {
  const PasswordField({
    super.key,
    required this.controller,
    this.what = '密码',
    this.labelText,
    this.hintText,
    this.helperText,
    this.errorText,
    this.prefixIcon,
    this.focusNode,
    this.autofocus = false,
    this.autofillHints,
    this.textInputAction,
    this.onSubmitted,
  });

  final TextEditingController controller;

  /// 里面装的是什么，小眼睛的提示里用（「显示密钥」）。
  final String what;
  final String? labelText;
  final String? hintText;
  final String? helperText;
  final String? errorText;
  final Widget? prefixIcon;
  final FocusNode? focusNode;
  final bool autofocus;

  /// 登录密码才给：交给密码管理器存、填。别的口令不给，免得它把登录密码填进来。
  final List<String>? autofillHints;
  final TextInputAction? textInputAction;
  final ValueChanged<String>? onSubmitted;

  @override
  State<PasswordField> createState() => _PasswordFieldState();
}

class _PasswordFieldState extends State<PasswordField> {
  bool _hidden = true;

  @override
  Widget build(BuildContext context) => TextField(
    controller: widget.controller,
    focusNode: widget.focusNode,
    autofocus: widget.autofocus,
    obscureText: _hidden,
    autocorrect: false,
    enableSuggestions: false,
    autofillHints: widget.autofillHints,
    textInputAction: widget.textInputAction,
    onSubmitted: widget.onSubmitted,
    decoration: InputDecoration(
      labelText: widget.labelText,
      hintText: widget.hintText,
      helperText: widget.helperText,
      errorText: widget.errorText,
      prefixIcon: widget.prefixIcon,
      // 按「下一项」要到下一格，不能落在小眼睛上。
      suffixIcon: ExcludeFocusTraversal(
        child: IconButton(
          tooltip: '${_hidden ? '显示' : '隐藏'}${widget.what}',
          icon: Icon(_hidden ? Icons.visibility_outlined : Icons.visibility_off_outlined),
          onPressed: () => setState(() => _hidden = !_hidden),
        ),
      ),
    ),
  );
}
