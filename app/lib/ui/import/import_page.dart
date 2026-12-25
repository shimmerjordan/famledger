import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../data/api/api_client.dart';
import '../../data/repos/import_repo.dart';
import '../widgets/widgets.dart';
import 'import_providers.dart';

/// 导入账单的入口：选账单文件是主角，粘贴文字、下载模板各占一行。
class ImportPage extends ConsumerStatefulWidget {
  const ImportPage({super.key});

  @override
  ConsumerState<ImportPage> createState() => _ImportPageState();
}

class _ImportPageState extends ConsumerState<ImportPage> {
  final TextEditingController _password = TextEditingController();
  final FocusNode _passwordFocus = FocusNode();

  /// 选中的文件留在手里：填完密码再读一次、没连上再试一次，都不用重新选。
  PickedImportFile? _file;

  /// 选中的是带密码的压缩包，这会儿在等密码。
  bool _locked = false;
  bool _reading = false;
  String? _passwordError;
  String? _error;
  bool _canRetry = false;

  @override
  void dispose() {
    _password.dispose();
    _passwordFocus.dispose();
    super.dispose();
  }

  void _fail(String message, {bool canRetry = false}) => setState(() {
    _error = message;
    _canRetry = canRetry;
  });

  Future<void> _pick() async {
    setState(() => _error = null);
    final PickedImportFile? file;
    try {
      file = await ref.read(importFilePickerProvider)();
    } catch (e) {
      if (mounted) _fail('打不开文件：${describeError(e)}');
      return;
    }
    if (file == null || !mounted) return;

    final name = file.name;
    final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
    if (!kImportExtensions.contains(ext)) {
      _fail(
        ext == 'pdf'
            ? 'PDF 读不了：申请账单时用途选「用于个人对账」，发来的才是表格'
            : '「$name」读不了，要 csv、xlsx 或 zip',
      );
      return;
    }
    if (!ImportRepo.fits(name, file.bytes.length)) {
      _fail('文件太大了，最多 6MB，拆成几个再导');
      return;
    }
    setState(() {
      _file = file;
      _locked = false;
      _passwordError = null;
      _password.clear();
    });
    await _read();
  }

  Future<void> _read() async {
    final file = _file;
    if (file == null || _reading) return;
    // 密码是从通知里抄来或粘来的，前后常带空格。
    final password = _locked ? _password.text.trim() : null;
    if (password != null && password.isEmpty) {
      setState(() => _passwordError = '先填密码');
      return;
    }

    setState(() {
      _reading = true;
      _error = null;
      _passwordError = null;
    });
    final ImportPreview preview;
    try {
      preview = await ref
          .read(importRepoProvider)
          .preview(filename: file.name, bytes: file.bytes, password: password);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _reading = false;
        final failure = e is ApiException ? e : null;
        switch (failure?.code) {
          case 'zip_password_required':
            _locked = true;
          case 'zip_password_wrong':
            _locked = true;
            _passwordError = describeError(e);
            // 光标还在框里、整段选中：接着打就是重填，不用再点一下。
            _password.selection = TextSelection(baseOffset: 0, extentOffset: _password.text.length);
            _passwordFocus.requestFocus();
          default:
            _error = describeError(e);
            // 4xx 是文件本身的事，原样再发一遍还是这样。
            _canRetry = failure != null && (failure.isNetwork || failure.status >= 500);
        }
      });
      return;
    }
    if (!mounted) return;
    setState(() => _reading = false);
    if (preview.rows.isEmpty) {
      _fail('认出是${preview.sourceLabel}，但里面一笔交易都没有');
      return;
    }
    // 读的时候人已经走到别处去了（比如网页上改了地址），就别把核对页硬叠上去。
    if (ModalRoute.of(context)?.isCurrent == false) return;
    // 读出来了，文件和密码就不再留着；从核对页返回看到的是干净的选文件页。
    setState(() {
      _file = null;
      _locked = false;
      _password.clear();
    });
    ref.read(pendingImportPreviewProvider.notifier).state = preview;
    context.push('/import/preview');
  }

  Future<void> _downloadTemplate() async {
    final uri = ref.read(apiProvider).uri('/import/template.csv');
    var ok = false;
    try {
      ok = await ref.read(importUrlOpenerProvider)(uri);
    } catch (_) {
      ok = false;
    }
    if (!ok && mounted) _fail('打不开下载链接，可以在浏览器里访问 $uri');
  }

  @override
  Widget build(BuildContext context) {
    // 选文件页压在核对页底下，要替核对页把传过去的预览留住。
    ref.watch(pendingImportPreviewProvider);
    final theme = Theme.of(context);
    final wide = LedgerLayout.isExpanded(MediaQuery.sizeOf(context).width);
    const pad = LedgerLayout.pagePadding;
    const inset = EdgeInsets.symmetric(horizontal: pad);
    final error = _error;

    return Scaffold(
      appBar: AppBar(title: const Text('导入账单')),
      body: ReadableListView(
        maxWidth: 720,
        padding: const EdgeInsets.only(top: 8, bottom: 32),
        children: [
          Padding(
            padding: inset,
            child: _locked ? _unlockForm(theme, wide: wide) : _pickForm(theme, wide: wide),
          ),
          if (error != null)
            Padding(
              padding: inset.copyWith(top: LedgerLayout.itemGap),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    error,
                    key: const ValueKey('import-error'),
                    style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.error),
                  ),
                  if (_canRetry) ...[
                    const SizedBox(height: 12),
                    OutlinedButton.icon(
                      key: const ValueKey('import-retry'),
                      onPressed: _reading ? null : _read,
                      icon: const Icon(Icons.refresh, size: 18),
                      label: const Text('再试一次'),
                    ),
                  ],
                ],
              ),
            ),
          const SizedBox(height: LedgerLayout.groupGap),
          ListTile(
            key: const ValueKey('import-paste'),
            contentPadding: inset,
            enabled: !_reading,
            title: const Text('粘贴文字'),
            subtitle: const Text('付款短信、通知，一段记一笔'),
            trailing: const Icon(Icons.chevron_right, size: 20),
            onTap: () => context.push('/import/paste'),
          ),
          ListTile(
            key: const ValueKey('import-template'),
            contentPadding: inset,
            enabled: !_reading,
            title: const Text('下载模板'),
            subtitle: const Text('从别的记账软件搬过来，按模板一行填一笔'),
            trailing: const Icon(Icons.download_outlined, size: 20),
            onTap: _downloadTemplate,
          ),
          MoreSection(
            title: '账单从哪来',
            summary: '支付宝、微信里怎么导出',
            padding: inset,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(pad, 0, pad, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const _HowTo(app: '支付宝', steps: '账单 → 右上角「…」→ 开具交易流水证明 → 用于个人对账'),
                    const _HowTo(app: '微信', steps: '我 → 服务 → 钱包 → 账单 → 常见问题 → 下载账单 → 用于个人对账'),
                    const SizedBox(height: 4),
                    Text(
                      '账单发到邮箱，是个带密码的压缩包：不用解压，直接选它，再填密码。',
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _pickForm(ThemeData theme, {required bool wide}) => Column(
    crossAxisAlignment: wide ? CrossAxisAlignment.start : CrossAxisAlignment.stretch,
    children: [
      FilledButton.icon(
        key: const ValueKey('import-pick'),
        onPressed: _reading ? null : _pick,
        icon: _reading ? const _Spinner() : const Icon(Icons.upload_file_outlined),
        label: Text(_reading ? '正在读…' : '选账单文件'),
      ),
      const SizedBox(height: 8),
      Text(
        '支付宝、微信导出的账单，或按模板填好的表格：csv、xlsx、zip。先核对，再入账。',
        style: theme.textTheme.bodySmall,
      ),
    ],
  );

  Widget _unlockForm(ThemeData theme, {required bool wide}) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text('「${_file?.name ?? '压缩包'}」有密码', style: theme.textTheme.titleMedium),
      const SizedBox(height: LedgerLayout.itemGap),
      TextField(
        key: const ValueKey('import-password'),
        controller: _password,
        // 正在读也不禁用：一禁用光标就丢了，填错还得再点一下。
        focusNode: _passwordFocus,
        autofocus: true,
        // 一次性的解压密码，照着通知抄，看得见才不容易抄错。
        keyboardType: TextInputType.visiblePassword,
        autocorrect: false,
        enableSuggestions: false,
        textInputAction: TextInputAction.done,
        decoration: InputDecoration(
          labelText: '压缩包密码',
          helperText: '在支付宝、微信 App 的消息里，邮件里没有',
          helperMaxLines: 2,
          errorText: _passwordError,
          errorMaxLines: 2,
        ),
        onChanged: (_) {
          if (_passwordError != null) setState(() => _passwordError = null);
        },
        onSubmitted: (_) => _read(),
      ),
      const SizedBox(height: LedgerLayout.itemGap),
      Wrap(
        spacing: 12,
        runSpacing: 8,
        children: [
          FilledButton.icon(
            key: const ValueKey('import-unlock'),
            onPressed: _reading ? null : _read,
            icon: _reading ? const _Spinner() : const Icon(Icons.lock_open_outlined),
            label: Text(_reading ? '正在读…' : '打开账单'),
          ),
          TextButton(
            key: const ValueKey('import-pick'),
            onPressed: _reading ? null : _pick,
            child: const Text('换个文件'),
          ),
        ],
      ),
    ],
  );
}

class _Spinner extends StatelessWidget {
  const _Spinner();

  @override
  Widget build(BuildContext context) =>
      const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2));
}

class _HowTo extends StatelessWidget {
  const _HowTo({required this.app, required this.steps});

  final String app;
  final String steps;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text.rich(
        TextSpan(
          children: [
            TextSpan(text: '$app：', style: theme.textTheme.titleSmall),
            TextSpan(text: steps),
          ],
        ),
        style: theme.textTheme.bodyMedium,
      ),
    );
  }
}
