import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import 'conversion_batch.dart';
import 'conversion_diagnostics.dart';
import 'conversion_failure_log.dart';
import 'conversion_shutdown.dart';
import 'original_recycler.dart';
import 'webp_encoder.dart';

class WebpConversionPage extends StatefulWidget {
  const WebpConversionPage({
    super.key,
    this.onOutput,
    this.failureLog = const ConversionFailureLog(),
  });

  final void Function(Iterable<ConversionItem>)? onOutput;
  final ConversionFailureLog failureLog;

  @override
  State<WebpConversionPage> createState() => _WebpConversionPageState();
}

class _WebpConversionPageState extends State<WebpConversionPage> {
  final _roots = <String>[];
  final _minimumSizeController = TextEditingController(
    text: '${ConversionBatch.defaultMinimumSourceBytes ~/ 1000}',
  );
  WebpMode _mode = WebpMode.lossless;
  int _quality = 90;
  bool _maximumCompression = false;
  bool _recordDiagnostics = false;
  bool _shutdownAfterConversion = false;
  bool _selectingFolder = false;
  bool _readingReports = true;
  bool _converting = false;
  bool _cancel = false;
  int _done = 0;
  int? _total;
  String? _currentPath;
  ConversionBatch? _batch;

  bool get _busy => _readingReports || _selectingFolder || _converting;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _showPreviousFailures();
    });
  }

  Future<void> _showPreviousFailures() async {
    final log = widget.failureLog;
    try {
      final files = await log.pending();
      if (files.isEmpty) return;
      final lines = <String>[];
      for (final file in files) {
        lines.addAll(await file.readAsLines());
      }
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      final read = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => AlertDialog(
          title: Text('之前的转换有 ${lines.length} 项异常'),
          content: SizedBox(
            width: 540,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Flexible(
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: lines.length,
                    separatorBuilder: (_, __) => const Divider(),
                    itemBuilder: (_, index) => SelectableText(lines[index]),
                  ),
                ),
                const SizedBox(height: 12),
                SelectableText('日志目录：${files.first.parent.path}'),
              ],
            ),
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('我知道了'),
            ),
          ],
        ),
      );
      if (read == true) await log.acknowledge(files);
    } on Exception {
      if (mounted) _message('无法读取或标记转换失败日志');
    } finally {
      if (mounted) setState(() => _readingReports = false);
    }
  }

  int? get _minimumSourceBytes {
    final kilobytes = int.tryParse(_minimumSizeController.text, radix: 10);
    if (kilobytes == null ||
        kilobytes < 0 ||
        kilobytes > 0x7fffffffffffffff ~/ 1000) {
      return null;
    }
    return kilobytes * 1000;
  }

  @override
  void dispose() {
    _minimumSizeController.dispose();
    super.dispose();
  }

  Future<void> _addFolder() async {
    setState(() => _selectingFolder = true);
    try {
      final folder =
          await FilePicker.getDirectoryPath(dialogTitle: '选择要转换的文件夹');
      if (folder == null || !mounted) return;
      final resolved = await Directory(folder).resolveSymbolicLinks();
      if (!mounted || _roots.contains(resolved)) return;
      setState(() => _roots.add(resolved));
    } on Exception {
      if (mounted) _message('无法打开此文件夹');
    } finally {
      if (mounted) setState(() => _selectingFolder = false);
    }
  }

  void _message(String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  void _updateProgress(int done, int total, String? path) {
    if (!mounted) return;
    setState(() {
      _done = done;
      _total = total;
      _currentPath = path;
    });
  }

  Future<void> _convert() async {
    final minimumBytes = _minimumSourceBytes;
    if (_busy || _roots.isEmpty || minimumBytes == null) return;
    setState(() {
      _batch = null;
      _converting = true;
      _cancel = false;
      _done = 0;
      _total = null;
      _currentPath = null;
    });
    final failureLog = widget.failureLog;
    final batch = ConversionBatch(
      options: WebpOptions(
        mode: _mode,
        quality: _quality,
        maximumCompression: _maximumCompression,
      ),
      encoder: const WebpEncoder(),
      minimumSourceBytes: minimumBytes,
      recycle: recycleOriginal,
      diagnostics: _recordDiagnostics ? const ConversionDiagnostics() : null,
    );
    var showResults = true;
    String? batchError;
    try {
      await batch.run(
        _roots,
        cancelled: () => _cancel || !mounted,
        progress: _updateProgress,
      );
    } on Exception catch (error) {
      showResults = batch.items.isNotEmpty || batch.scanErrors.isNotEmpty;
      batchError = error is FormatException ? error.message : '无法完成转换';
      if (mounted) _message(batchError);
    } finally {
      try {
        await finishConversion(
          batch,
          failureLog: failureLog,
          batchError: batchError,
          shutdownEnabled: () =>
              mounted && !_cancel && _shutdownAfterConversion,
          shutdown: shutDownWindows,
        );
      } on Exception catch (error) {
        if (mounted) {
          _message(
              error is FormatException ? error.message : '无法启动 Windows 关机程序');
        }
      }
      if (mounted) {
        setState(() {
          _batch = showResults ? batch : null;
          _converting = false;
          _shutdownAfterConversion = false;
        });
        widget.onOutput?.call(batch.items.where((item) => item.hasOutput));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final batch = _batch;
    final entries = batch?.items ?? const <ConversionItem>[];
    final replaced = entries
        .where((item) => item.status == ConversionStatus.replaced)
        .toList();
    final originalsKept = entries
        .where((item) => item.status == ConversionStatus.originalKept)
        .length;
    final recycleUnconfirmed = entries
        .where((item) => item.status == ConversionStatus.recycleUnconfirmed)
        .length;
    final skipped =
        entries.length - replaced.length - originalsKept - recycleUnconfirmed;
    final belowMinimum = entries
        .where((item) => item.status == ConversionStatus.belowMinimum)
        .length;
    final failures =
        entries.where((item) => item.status == ConversionStatus.failed).length;
    final unprocessed = (_total ?? 0) - entries.length;
    final savings = replaced.fold<int>(0, (sum, item) => sum + item.savings);
    final supported = Platform.isWindows || Platform.isMacOS;
    final minimumBytes = _minimumSourceBytes;

    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('转换'),
          leading: IconButton(
            tooltip: MaterialLocalizations.of(context).backButtonTooltip,
            onPressed: _busy ? null : () => Navigator.maybePop(context),
            icon: const BackButtonIcon(),
          ),
        ),
        body: !supported
            ? const Center(child: Text('批量 WebP 转换当前支持 Windows 和 macOS'))
            : SafeArea(
                child: Column(
                  children: [
                    Expanded(
                      child: CustomScrollView(
                        slivers: [
                          SliverPadding(
                            padding: const EdgeInsets.all(16),
                            sliver: SliverList.list(children: [
                              OutlinedButton.icon(
                                onPressed: _busy ? null : _addFolder,
                                icon: const Icon(
                                    Icons.create_new_folder_outlined),
                                label: const Text('添加文件夹'),
                              ),
                              const Padding(
                                padding: EdgeInsets.symmetric(vertical: 8),
                                child: Text('扫描所选文件夹和所有子文件夹中的静态 PNG、JPG。'),
                              ),
                              for (final root in _roots)
                                ListTile(
                                  dense: true,
                                  contentPadding: EdgeInsets.zero,
                                  title: SelectableText(root),
                                  trailing: IconButton(
                                    tooltip: '移除文件夹',
                                    onPressed: _busy
                                        ? null
                                        : () =>
                                            setState(() => _roots.remove(root)),
                                    icon: const Icon(Icons.close),
                                  ),
                                ),
                              const SizedBox(height: 12),
                              DropdownButtonFormField<WebpMode>(
                                value: _mode,
                                decoration: const InputDecoration(
                                    labelText: '转换方式',
                                    border: OutlineInputBorder()),
                                items: const [
                                  DropdownMenuItem(
                                      value: WebpMode.lossless,
                                      child: Text('无损转换')),
                                  DropdownMenuItem(
                                      value: WebpMode.lossy,
                                      child: Text('有损转换')),
                                ],
                                onChanged: _busy
                                    ? null
                                    : (mode) {
                                        if (mode == null) return;
                                        setState(() => _mode = mode);
                                      },
                              ),
                              if (_mode == WebpMode.lossless) ...[
                                CheckboxListTile(
                                  title: const Text('更小体积（转换较慢）'),
                                  contentPadding: EdgeInsets.zero,
                                  value: _maximumCompression,
                                  onChanged: _busy
                                      ? null
                                      : (value) => setState(
                                          () => _maximumCompression = value!),
                                ),
                              ] else ...[
                                Padding(
                                  padding: const EdgeInsets.only(top: 12),
                                  child: Text('画质 $_quality'),
                                ),
                                Slider(
                                  min: 1,
                                  max: 100,
                                  divisions: 99,
                                  value: _quality.toDouble(),
                                  label: '$_quality',
                                  onChanged: _busy
                                      ? null
                                      : (value) => setState(
                                          () => _quality = value.round()),
                                ),
                                const Text('有损转换会改变像素。'),
                              ],
                              Padding(
                                padding:
                                    const EdgeInsets.symmetric(vertical: 12),
                                child: TextField(
                                  controller: _minimumSizeController,
                                  enabled: !_busy,
                                  keyboardType: TextInputType.number,
                                  onChanged: (_) => setState(() {}),
                                  decoration: InputDecoration(
                                    labelText: '最小原图大小',
                                    suffixText: 'KB',
                                    helperText: '小于此值的图片会跳过。填 0 关闭限制。',
                                    errorText: minimumBytes == null
                                        ? '请输入有效的非负整数'
                                        : null,
                                    border: const OutlineInputBorder(),
                                  ),
                                ),
                              ),
                              const Text('校验通过且文件更小才替换，原图移入回收站。'),
                              if (Platform.isWindows)
                                CheckboxListTile(
                                  title: const Text('转换完成后立即关机'),
                                  subtitle: const Text(
                                      '仅本次生效。单张失败会跳过并记录。关机会强制关闭其他应用，请先保存工作。'),
                                  contentPadding: EdgeInsets.zero,
                                  value: _shutdownAfterConversion,
                                  onChanged: _readingReports ||
                                          _selectingFolder ||
                                          _cancel && _converting
                                      ? null
                                      : (value) => setState(() =>
                                          _shutdownAfterConversion = value!),
                                ),
                              if (Platform.isWindows)
                                CheckboxListTile(
                                  title: const Text('记录闪退诊断'),
                                  subtitle: const Text('将文件名和处理步骤记录到本机临时目录。'),
                                  contentPadding: EdgeInsets.zero,
                                  value: _recordDiagnostics,
                                  onChanged: _busy
                                      ? null
                                      : (value) => setState(
                                          () => _recordDiagnostics = value!),
                                ),
                              const SizedBox(height: 12),
                              if (batch != null) ...[
                                Text([
                                  if (_cancel) '已停止',
                                  '已替换 ${replaced.length} 张',
                                  '跳过 $skipped 张',
                                  if (unprocessed > 0) '未处理 $unprocessed 张',
                                ].join(' · ')),
                                if (failures > 0)
                                  Text('$failures 张图片处理失败，已跳过并保留原图。'),
                                if (belowMinimum > 0)
                                  Text(
                                      '$belowMinimum 张小于 ${batch.minimumSourceBytes ~/ 1000} KB，已跳过。'),
                                if (originalsKept > 0)
                                  Text('$originalsKept 张未能移到回收站，两份文件均保留。'),
                                if (recycleUnconfirmed > 0)
                                  Text(
                                      '$recycleUnconfirmed 张原图的回收结果未确认，WebP 已保存。'),
                                if (savings > 0)
                                  Text('原目录文件体积减少 ${_size(savings)}'),
                                for (final path in batch.scanErrors)
                                  Text('无法扫描 $path'),
                              ],
                            ]),
                          ),
                          if (batch != null)
                            SliverList(
                                delegate: SliverChildBuilderDelegate(
                              (context, index) {
                                final item = entries[index];
                                return ListTile(
                                  title: Text(p.basename(item.source.path)),
                                  subtitle: Text([
                                    item.source.path,
                                    if (item.sourceBytes case final bytes?)
                                      item.outputBytes == null
                                          ? '原图 $bytes 字节'
                                          : '${_size(bytes)} → ${_size(item.outputBytes!)}',
                                    if (item.detail != null) item.detail!,
                                  ].join('\n')),
                                  trailing: Text(_status(item.status)),
                                );
                              },
                              childCount: entries.length,
                            )),
                        ],
                      ),
                    ),
                    if (_converting)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(_total == null
                                ? '正在扫描子文件夹…'
                                : '正在转换 $_done / $_total'),
                            if (_currentPath case final path?)
                              Tooltip(
                                message: path,
                                child: Text(
                                  p.basename(path),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            LinearProgressIndicator(
                                value: _total == null || _total == 0
                                    ? null
                                    : _done / _total!),
                          ],
                        ),
                      ),
                    Padding(
                      padding: const EdgeInsets.all(16),
                      child: _converting
                          ? OutlinedButton(
                              onPressed: _cancel
                                  ? null
                                  : () => setState(() => _cancel = true),
                              child: Text(_cancel ? '正在停止…' : '停止转换'),
                            )
                          : FilledButton(
                              onPressed: _busy ||
                                      _roots.isEmpty ||
                                      minimumBytes == null
                                  ? null
                                  : _convert,
                              child: const Text('开始转换并替换'),
                            ),
                    ),
                  ],
                ),
              ),
      ),
    );
  }
}

String _status(ConversionStatus status) => switch (status) {
      ConversionStatus.belowMinimum => '小于下限',
      ConversionStatus.notSmaller => '体积未减小',
      ConversionStatus.conflict => '同名冲突',
      ConversionStatus.failed => '已跳过',
      ConversionStatus.replaced => '已替换',
      ConversionStatus.originalKept => '原图仍保留',
      ConversionStatus.recycleUnconfirmed => '回收未确认',
    };

String _size(int bytes) {
  if (bytes < 1000) return '$bytes B';
  if (bytes < 1000000) return '${(bytes / 1000).toStringAsFixed(0)} KB';
  return '${(bytes / 1000000).toStringAsFixed(2)} MB';
}
