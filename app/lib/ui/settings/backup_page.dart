import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../core/dates.dart';
import '../../data/models/models.dart';
import '../../data/repos/backup_repo.dart';
import '../import/import_providers.dart';
import '../widgets/widgets.dart';

/// 网盘上的备份先列这么几份，再往前的点「再看」。
const int _kShownItems = 5;

/// 备份与恢复。没配过就是一张表单，存完当场备第一份；配好了先说备得怎么样，设置折在「备份设置」里。
class BackupPage extends ConsumerStatefulWidget {
  const BackupPage({super.key});

  @override
  ConsumerState<BackupPage> createState() => _BackupPageState();
}

class _BackupPageState extends ConsumerState<BackupPage> {
  final TextEditingController _url = TextEditingController();
  final TextEditingController _username = TextEditingController();
  final TextEditingController _password = TextEditingController();
  final TextEditingController _remoteDir = TextEditingController();
  final TextEditingController _passphrase = TextEditingController();
  final TextEditingController _keep = TextEditingController(text: '14');

  final ScrollController _scroll = ScrollController();

  /// 服务器上现在的配置，表单照它填的；null = 还没拿到。
  BackupConfig? _config;
  bool _scheduleEnabled = false;
  int _hour = 3;
  bool _encryptionEnabled = false;

  bool _saving = false;
  bool _testing = false;
  bool _running = false;
  bool _exporting = false;
  bool _importing = false;
  String? _restoring;

  String? _formError;
  String? _saveNote;
  String? _testMessage;
  bool _testOk = false;
  String? _runError;
  String? _restoreNote;
  String? _restoreError;
  String? _exportNote;
  String? _exportError;
  String? _importError;
  bool _allItems = false;

  @override
  void initState() {
    super.initState();
    // 「到底备上了没有」得是现在的，不能是首页早先拉回来的那份。
    Future.microtask(() {
      if (mounted) ref.invalidate(backupStatusProvider);
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    _url.dispose();
    _username.dispose();
    _password.dispose();
    _remoteDir.dispose();
    _passphrase.dispose();
    _keep.dispose();
    super.dispose();
  }

  void _seed(BackupConfig config) {
    _config = config;
    _url.text = config.webdav.url;
    _username.text = config.webdav.username;
    _remoteDir.text = config.webdav.remoteDir;
    _password.clear();
    _passphrase.clear();
    // 来填网盘地址就是想备份：没配过时「每天自动备份」先开着，不要的自己关。
    _scheduleEnabled = config.schedule.enabled || config.webdav.url.isEmpty;
    _hour = config.schedule.hour;
    _keep.text = '${config.schedule.keep}';
    _encryptionEnabled = config.encryption.enabled;
  }

  /// 只在第一次拿到配置时回填表单，别把用户正在改的内容覆盖掉。
  void _seedOnce(BackupConfig config) {
    if (_config == null) _seed(config);
  }

  /// 存完要不要马上备一份：连到哪儿改了，或者上一次没备成，都当场试，别等半夜到点才知道不行。
  bool _backsUpOnSave(BackupStatus? status) {
    final saved = _config?.webdav ?? const WebdavConfig();
    final url = _url.text.trim();
    if (url.isEmpty) return false;
    return url != saved.url ||
        _username.text.trim() != saved.username ||
        _remoteDir.text.trim() != saved.remoteDir ||
        _password.text.isNotEmpty ||
        (status != null && !status.running && status.lastRun?.ok != true);
  }

  /// 备份、恢复的结果都写在最上面，从下面点的要带人回去看。
  void _toTop() {
    if (!_scroll.hasClients) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _scroll.jumpTo(0);
    } else {
      _scroll.animateTo(0, duration: const Duration(milliseconds: 250), curve: Easing.emphasizedDecelerate);
    }
  }

  Future<void> _save() async {
    if (_url.text.trim().isEmpty && (_config?.webdav.url.isEmpty ?? true)) {
      setState(() => _formError = '先填网盘的 WebDAV 地址。');
      return;
    }
    final keep = int.tryParse(_keep.text.trim());
    if (keep == null || keep < 1) {
      setState(() => _formError = '保留份数要是个大于 0 的整数。');
      return;
    }
    if (_encryptionEnabled &&
        _passphrase.text.isEmpty &&
        !(_config?.encryption.hasPassphrase ?? false)) {
      setState(() => _formError = '开启加密必须先设一个密语（至少 8 个字符）。');
      return;
    }
    setState(() {
      _saving = true;
      _formError = null;
      _saveNote = null;
      _testMessage = null;
    });
    final backUp = _backsUpOnSave(ref.read(backupStatusProvider).valueOrNull);
    try {
      final updated = await ref.read(backupRepoProvider).saveConfig(
        url: _url.text.trim(),
        username: _username.text.trim(),
        password: _password.text,
        remoteDir: _remoteDir.text.trim(),
        scheduleEnabled: _scheduleEnabled,
        hour: _hour,
        keep: keep,
        encryptionEnabled: _encryptionEnabled,
        passphrase: _passphrase.text,
      );
      if (!mounted) return;
      setState(() {
        _seed(updated);
        _saving = false;
        _saveNote = backUp ? null : '已保存';
      });
      ref.invalidate(backupConfigProvider);
      ref.invalidate(backupStatusProvider);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _formError = describeError(e);
        });
      }
      return;
    }
    if (backUp) await _runNow();
  }

  /// 测的是表单里现在填的值（没存也行）；口令框留空时，
  /// 只有地址还在同一台服务器上才沿用已保存的口令（见 [BackupRepo.test]）。
  Future<void> _test() async {
    setState(() {
      _testing = true;
      _testMessage = null;
    });
    try {
      final result = await ref.read(backupRepoProvider).test(
        url: _url.text.trim(),
        username: _username.text.trim(),
        password: _password.text,
        remoteDir: _remoteDir.text.trim(),
      );
      if (!mounted) return;
      setState(() {
        _testOk = result.ok;
        _testMessage = result.message.isEmpty
            ? (result.ok ? '连上了。' : '没连上，服务端没说原因。')
            : result.message;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _testOk = false;
          _testMessage = describeError(e);
        });
      }
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _runNow() async {
    setState(() {
      _running = true;
      _runError = null;
      _restoreNote = null;
      _restoreError = null;
    });
    _toTop();
    try {
      await ref.read(backupRepoProvider).run();
      if (!mounted) return;
      ref.invalidate(backupListProvider);
      // 备好了就是最上面那行的时间变新，不另外再说一遍。
      await _reloadStatus();
    } catch (e) {
      if (!mounted) return;
      // 为什么没备成，服务器记在状态里，最上面那行会说；它没记到的（没连上、正忙着）才由这里说。
      final status = await _reloadStatus();
      if (mounted && status?.lastRun?.ok != false) setState(() => _runError = describeError(e));
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  /// 重新问一遍备得怎么样；问不到给 null。
  Future<BackupStatus?> _reloadStatus() async {
    ref.invalidate(backupStatusProvider);
    try {
      return await ref.read(backupStatusProvider.future);
    } catch (_) {
      return null;
    }
  }

  Future<void> _export() async {
    setState(() {
      _exporting = true;
      _exportNote = null;
      _exportError = null;
    });
    try {
      final repo = ref.read(backupRepoProvider);
      final snapshot = await repo.export();
      await repo.shareExport(snapshot);
      if (!mounted) return;
      setState(() {
        _exportNote = '已导出 ${snapshot.filename} · ${formatBytes(snapshot.size)}。里面有服务器密钥，搬完记得删掉';
      });
    } catch (e) {
      if (mounted) setState(() => _exportError = describeError(e));
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _import() async {
    final file = await ref.read(packageFilePickerProvider)();
    if (file == null || !mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('换掉现在的全部数据？'),
        content: Text(
          '服务器上的整本账换成「${file.name}」里的那份，账号和密码也跟着换。\n\n'
          '换之前服务器先把现在的数据库另存成 pre-restore-*.db 放在数据目录里。\n\n'
          '导完要重新登录。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('确认导入'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _importing = true;
      _importError = null;
    });
    final session = ref.read(sessionProvider.notifier);
    final notice = ref.read(sessionNoticeProvider.notifier);
    try {
      await ref.read(backupRepoProvider).importAll(file.bytes);
    } catch (e) {
      if (mounted) {
        setState(() {
          _importing = false;
          _importError = describeError(e);
        });
      }
      return;
    }
    // 数据整个换了（账号多半也换了）：清掉本机缓存，回登录页重新登。
    await session.logout();
    notice.state = '数据导入好了，用导出那台服务器上的账号密码登录';
  }

  Future<void> _restore(BackupItem item) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('用「${_whenOf(item)}」这份备份换掉现在的数据？'),
        content: Text(
          '服务器上的数据库会换成这份备份，那之后记的账会消失。\n\n'
          '换之前服务器先把现在的数据库另存成 pre-restore-*.db 放在数据目录里，'
          '恢复错了还能找回来。\n\n'
          '备份文件：${item.name}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('确认恢复'),
          ),
        ],
      ),
    );
    if (ok != true) return;

    setState(() {
      _restoring = item.name;
      _runError = null;
      _restoreNote = null;
      _restoreError = null;
    });
    try {
      final result = await ref.read(backupRepoProvider).restore(item.name);
      if (!mounted) return;
      setState(() {
        _restoreNote = '已恢复到「${_whenOf(item)}」那份'
            '${result.preRestoreCopy.isEmpty ? '' : '，原来的数据留在 ${result.preRestoreCopy}'}';
      });
      _toTop();
      ref.invalidate(backupStatusProvider);
      ref.invalidate(backupListProvider);
      // 备份配置就住在被换掉的那个库的 meta 表里，得按恢复出来的库重填表单。
      // 光把 _config 置空不够：`AsyncValueView` 的 skipLoadingOnRefresh 会先拿旧值再回调一次 data，
      // 那一次就把「只回填一次」的名额用掉了 —— 所以这里自己等新配置到手再填。
      ref.invalidate(backupConfigProvider);
      try {
        final fresh = await ref.read(backupConfigProvider.future);
        if (mounted) setState(() => _seed(fresh));
      } catch (_) {
        // 配置没拉回来不影响「恢复成功」这件事，页面上还有重试。
      }
      // 服务端数据库整个换了，本地缓存必须全量重来。
      try {
        await ref.read(ledgerProvider.notifier).sync(full: true);
      } catch (_) {
        // 同步失败不影响「恢复成功」这件事，下拉刷新会再试。
      }
    } catch (e) {
      if (mounted) {
        setState(() => _restoreError = describeError(e));
        _toTop();
      }
    } finally {
      if (mounted) setState(() => _restoring = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isAdmin = ref.watch(sessionProvider)?.me.isAdmin ?? false;
    if (!isAdmin) {
      return Scaffold(
        appBar: AppBar(title: const Text('备份与恢复')),
        body: const EmptyState(
          icon: Icons.lock_outline,
          title: '只有管理员能配置备份',
          message: '找家里的管理员去「我的 → 备份与恢复」里设。',
        ),
      );
    }

    return Scaffold(
      appBar: AppBar(title: const Text('备份与恢复')),
      body: AsyncValueView<BackupConfig>(
        value: ref.watch(backupConfigProvider),
        onRetry: () => ref.invalidate(backupConfigProvider),
        loading: const SkeletonList(rows: 4),
        data: (data) {
          _seedOnce(data);
          final config = _config!;
          final status = ref.watch(backupStatusProvider);
          return ReadableListView(
            maxWidth: 720,
            controller: _scroll,
            padding: const EdgeInsets.only(top: 8, bottom: 40),
            children: config.webdav.url.isEmpty
                ? _setup(config, status.valueOrNull)
                : _overview(config, status),
          );
        },
      ),
    );
  }

  bool get _busy => _saving || _running || _importing || _restoring != null;

  static Widget _inset(Widget child) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
    child: child,
  );

  // —— 还没配 ——

  List<Widget> _setup(BackupConfig config, BackupStatus? status) => [
    ..._notices(),
    _inset(
      Text(
        '每天把整本账存一份到自己的网盘，坚果云、群晖、Nextcloud 这类支持 WebDAV 的都行。',
        style: Theme.of(context).textTheme.bodyMedium,
      ),
    ),
    const SizedBox(height: 20),
    ..._connectionFields(config),
    const SizedBox(height: 8),
    ListenableBuilder(
      listenable: _keep,
      builder: (context, _) => MoreSection(
        key: const ValueKey('backup-more'),
        summary: _summary(
          enabled: _scheduleEnabled,
          hour: _hour,
          keep: _keep.text.trim(),
          encrypted: _encryptionEnabled,
        ),
        children: _optionFields(config),
      ),
    ),
    const SizedBox(height: 16),
    _saveRow(status),
    const SizedBox(height: LedgerLayout.groupGap),
    ..._moveRows(),
  ];

  // —— 配好了 ——

  List<Widget> _overview(BackupConfig config, AsyncValue<BackupStatus> status) {
    final wide = LedgerLayout.isExpanded(MediaQuery.sizeOf(context).width);
    // 一次都没成过，多半是地址、口令没填对：设置直接摊开。
    final broken = switch (status.valueOrNull) {
      final s? => s.lastRun?.ok == false && s.history.every((r) => r.ok != true),
      null => false,
    };
    final button = FilledButton.tonal(
      onPressed: _busy ? null : _runNow,
      child: const Text('立即备份'),
    );
    return [
      AsyncValueView<BackupStatus>(
        value: status,
        onRetry: () => ref.invalidate(backupStatusProvider),
        loading: const SkeletonList(rows: 1),
        data: _statusRow,
      ),
      if (_running) _inset(const Padding(padding: EdgeInsets.only(bottom: 12), child: LinearProgressIndicator())),
      ..._notices(),
      _inset(wide ? Align(alignment: Alignment.centerLeft, child: button) : button),
      const SizedBox(height: LedgerLayout.itemGap),
      MoreSection(
        key: ValueKey('backup-settings-$broken'),
        icon: Icons.tune,
        title: '备份设置',
        summary: _summary(
          host: Uri.tryParse(config.webdav.url)?.host,
          enabled: config.schedule.enabled,
          hour: config.schedule.hour,
          keep: '${config.schedule.keep}',
          encrypted: config.encryption.enabled,
        ),
        initiallyExpanded: broken,
        children: [
          const SizedBox(height: 8),
          ..._connectionFields(config),
          const SizedBox(height: 20),
          ..._optionFields(config),
          const SizedBox(height: 16),
          _saveRow(status.valueOrNull),
          const SizedBox(height: LedgerLayout.itemGap),
        ],
      ),
      ..._moveRows(),
      ..._listSection(status.valueOrNull?.lastRun),
    ];
  }

  static String _summary({
    String? host,
    required bool enabled,
    required int hour,
    required String keep,
    required bool encrypted,
  }) => [
    if (host != null && host.isNotEmpty) host,
    enabled ? '每天 ${_clock(hour)}' : '不自动备份',
    '保留 $keep 份',
    encrypted ? '加密' : '不加密',
  ].join(' · ');

  static String _clock(int hour) => '${hour.toString().padLeft(2, '0')}:00';

  /// 最上面一行：备上了没有、下次什么时候。没备成就说原因，和上一次成功是哪天。
  Widget _statusRow(BackupStatus status) {
    final theme = Theme.of(context);
    final last = status.lastRun;
    final running = _running || status.running;
    final failed = !running && last?.ok == false;
    final next = status.nextRun;
    final at = last?.at;
    final when = at == null ? '' : Dates.dateTimeLabel(at.toLocal());
    final after = next == null ? '没开每天自动备份' : '下次：${Dates.dateTimeLabel(next.toLocal())}';
    final (icon, title, lines) = switch (last) {
      _ when running => (Icons.cloud_upload_outlined, '正在备份…', const <String>[]),
      null => (Icons.cloud_queue, '还没备份过', [after]),
      BackupRun(ok: true, :final bytes) => (
        Icons.cloud_done_outlined,
        '上次备份：$when',
        [
          [if (bytes != null) formatBytes(bytes), after].join(' · '),
        ],
      ),
      BackupRun(ok: false, :final message) => (
        Icons.cloud_off_outlined,
        '$when 没备份成',
        [
          // 标题已经说了没成，服务器那句「定时备份失败：」不再念一遍。
          if (message != null) message.replaceFirst(RegExp('^(定时|手动)备份失败：'), ''),
          switch (status.history.where((r) => r.ok == true).firstOrNull?.at) {
            final ok? => '上次成功：${Dates.dateTimeLabel(ok.toLocal())} · $after',
            null => after,
          },
        ],
      ),
      _ => (Icons.cloud_queue, '$when 那次没备完', [after]),
    };
    final color = failed ? theme.colorScheme.error : null;
    return Semantics(
      liveRegion: true,
      child: ListTile(
        key: const ValueKey('backup-status'),
        contentPadding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
        leading: Icon(icon, color: color),
        title: Text(title, style: theme.textTheme.titleMedium?.copyWith(color: color)),
        subtitle: lines.isEmpty ? null : Text(lines.join('\n'), style: theme.textTheme.bodySmall),
      ),
    );
  }

  List<Widget> _notices() {
    final theme = Theme.of(context);
    Widget line(String text, Color color) => _inset(
      Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Text(text, style: theme.textTheme.bodyMedium?.copyWith(color: color)),
      ),
    );
    return [
      if (_runError case final text?) line(text, theme.colorScheme.error),
      if (_restoreError case final text?) line(text, theme.colorScheme.error),
      if (_restoreNote case final text?) line(text, LedgerColors.of(context).income),
    ];
  }

  // —— 设置 ——

  List<Widget> _connectionFields(BackupConfig config) => [
    _inset(
      TextField(
        controller: _url,
        keyboardType: TextInputType.url,
        autocorrect: false,
        decoration: const InputDecoration(
          labelText: '地址',
          hintText: 'https://dav.jianguoyun.com/dav/',
        ),
      ),
    ),
    const SizedBox(height: LedgerLayout.itemGap),
    _inset(
      TextField(
        controller: _username,
        autocorrect: false,
        decoration: const InputDecoration(labelText: '用户名'),
      ),
    ),
    const SizedBox(height: LedgerLayout.itemGap),
    _inset(
      PasswordField(
        controller: _password,
        what: '口令',
        labelText: '口令',
        helperText: config.webdav.hasPassword ? '已保存，不填则保持不变' : '网盘给的应用密码或授权码，不是登录密码',
      ),
    ),
  ];

  List<Widget> _optionFields(BackupConfig config) => [
    const SizedBox(height: 4),
    _inset(
      TextField(
        controller: _remoteDir,
        autocorrect: false,
        decoration: const InputDecoration(
          labelText: '网盘里的目录',
          hintText: '/famledger',
        ),
      ),
    ),
    const SizedBox(height: 8),
    SwitchListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
      value: _scheduleEnabled,
      onChanged: (v) => setState(() => _scheduleEnabled = v),
      title: const Text('每天自动备份'),
      subtitle: const Text('服务器到点自己跑，手机不用开着'),
    ),
    const SizedBox(height: 12),
    _inset(
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_scheduleEnabled) ...[
            Expanded(
              child: DropdownButtonFormField<int>(
                isExpanded: true,
                value: _hour,
                decoration: const InputDecoration(labelText: '时间'),
                items: [
                  for (var h = 0; h < 24; h++) DropdownMenuItem(value: h, child: Text(_clock(h))),
                ],
                onChanged: (v) => setState(() => _hour = v ?? _hour),
              ),
            ),
            const SizedBox(width: LedgerLayout.itemGap),
          ],
          Expanded(
            child: TextField(
              controller: _keep,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: const InputDecoration(
                labelText: '保留份数',
                helperText: '多出来的旧备份自动删',
              ),
            ),
          ),
        ],
      ),
    ),
    const SizedBox(height: 12),
    SwitchListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
      value: _encryptionEnabled,
      onChanged: (v) => setState(() => _encryptionEnabled = v),
      title: const Text('加密备份文件'),
      subtitle: const Text('放在网盘上别人打不开；密语自己记好，丢了谁也恢复不了'),
    ),
    if (_encryptionEnabled) ...[
      const SizedBox(height: 12),
      _inset(
        PasswordField(
          controller: _passphrase,
          what: '密语',
          labelText: '密语',
          helperText: config.encryption.hasPassphrase ? '已保存，不填则保持不变' : '至少 8 个字符',
        ),
      ),
    ],
  ];

  Widget _saveRow(BackupStatus? status) {
    final theme = Theme.of(context);
    final income = LedgerColors.of(context).income;
    return _inset(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_formError != null) ...[
            Text(_formError!, style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.error)),
            const SizedBox(height: 8),
          ],
          Wrap(
            spacing: 12,
            runSpacing: 8,
            children: [
              FilledButton(
                key: const ValueKey('backup-save'),
                onPressed: _busy ? null : _save,
                // 按下去会不会接着备份，看填了什么；字得跟着变。
                child: ListenableBuilder(
                  listenable: Listenable.merge([_url, _username, _password, _remoteDir]),
                  builder: (context, _) => Text(
                    _saving
                        ? '保存中…'
                        : _backsUpOnSave(status) || _config!.webdav.url.isEmpty
                        ? '保存并备份'
                        : '保存设置',
                  ),
                ),
              ),
              OutlinedButton(
                onPressed: _testing || _busy ? null : _test,
                child: Text(_testing ? '测试中…' : '测试连接'),
              ),
            ],
          ),
          if (_saveNote != null) ...[
            const SizedBox(height: 8),
            Text(_saveNote!, style: theme.textTheme.bodySmall?.copyWith(color: income)),
          ],
          if (_testMessage != null) ...[
            const SizedBox(height: 8),
            Text(
              _testMessage!,
              style: theme.textTheme.bodySmall?.copyWith(color: _testOk ? income : theme.colorScheme.error),
            ),
          ],
        ],
      ),
    );
  }

  /// 换服务器：整本账导成一个文件，到新服务器上导进去。
  List<Widget> _moveRows() => [_exportRow(), _importRow()];

  Widget _importRow() {
    final theme = Theme.of(context);
    return ListTile(
      key: const ValueKey('backup-import'),
      contentPadding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
      leading: const Icon(Icons.upload_outlined),
      title: const Text('导入全部数据'),
      subtitle: Text(
        _importError ?? (_importing ? '正在导入…' : '用导出的文件换掉现在的数据'),
        style: theme.textTheme.bodySmall?.copyWith(color: _importError == null ? null : theme.colorScheme.error),
      ),
      onTap: () {
        if (!_busy && !_exporting) _import();
      },
    );
  }

  Widget _exportRow() {
    final theme = Theme.of(context);
    final (text, color) = switch ((_exportError, _exportNote)) {
      (final error?, _) => (error, theme.colorScheme.error),
      (_, final note?) => (note, LedgerColors.of(context).income),
      _ => (_exporting ? '正在导出…' : '整本账和服务器密钥打成一个文件，换服务器时用', null),
    };
    return ListTile(
      key: const ValueKey('backup-export'),
      contentPadding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
      leading: const Icon(Icons.download_outlined),
      title: const Text('导出全部数据'),
      subtitle: Text(text, style: theme.textTheme.bodySmall?.copyWith(color: color)),
      onTap: () {
        if (!_exporting && !_importing) _export();
      },
    );
  }

  // —— 网盘上的备份 ——

  static String _whenOf(BackupItem item) => switch (item.modifiedAt) {
    final at? => Dates.dateTimeLabel(at.toLocal()),
    null => item.name,
  };

  List<Widget> _listSection(BackupRun? lastRun) {
    final theme = Theme.of(context);
    final items = ref.watch(backupListProvider);
    // 上次没备成、列表也因为同一个原因拉不下来：状态行已经说过，这里不再念一遍。
    if (items.error case final error?
        when lastRun?.ok == false && (lastRun?.message?.contains(describeError(error)) ?? false)) {
      return const [];
    }
    return [
      const SizedBox(height: 12),
      const SectionHeader('网盘上的备份'),
      AsyncValueView<List<BackupItem>>(
        value: items,
        onRetry: () => ref.invalidate(backupListProvider),
        loading: const SkeletonList(rows: 3),
        data: (list) {
          if (list.isEmpty) return _inset(Text('还没有。', style: theme.textTheme.bodySmall));
          final shown = _allItems ? list : list.take(_kShownItems).toList();
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final item in shown)
                ListTile(
                  // 右边 4 + 文字按钮自己的 12，「恢复」正好落在页边距上。
                  contentPadding: const EdgeInsets.only(left: LedgerLayout.pagePadding, right: 4),
                  title: Text(_whenOf(item)),
                  subtitle: Text(
                    [formatBytes(item.bytes), if (item.encrypted) '已加密'].join(' · '),
                    style: theme.textTheme.bodySmall,
                  ),
                  trailing: TextButton(
                    onPressed: _busy ? null : () => _restore(item),
                    child: Text(_restoring == item.name ? '恢复中…' : '恢复'),
                  ),
                ),
              if (shown.length < list.length)
                Padding(
                  padding: const EdgeInsets.only(left: 4),
                  child: TextButton(
                    onPressed: () => setState(() => _allItems = true),
                    child: Text('再看 ${list.length - shown.length} 份'),
                  ),
                ),
            ],
          );
        },
      ),
    ];
  }
}
