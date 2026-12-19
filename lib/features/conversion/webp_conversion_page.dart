import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'conversion_batch.dart';
import 'webp_encoder.dart';

class WebpConversionPage extends StatefulWidget {
  const WebpConversionPage({super.key, this.onOutput});

  final void Function(Iterable<ConversionItem>)? onOutput;

  @override
  State<WebpConversionPage> createState() => _WebpConversionPageState();
}

class _WebpConversionPageState extends State<WebpConversionPage> {
  static const _filesChannel = MethodChannel('previewimages/conversion');
  final _roots = <String>[];
  WebpMode _mode = WebpMode.lossless;
  int _quality = 90;
  bool _maximumCompression = false;
  bool _busy = false;
  bool _scanning = false;
  bool _cancel = false;
  bool _applied = false;
  int _done = 0;
  int? _total;
  String? _currentPath;
  ConversionBatch? _batch;

  @override
  void dispose() {
    final batch = _batch;
    if (batch != null) unawaited(batch.dispose());
    super.dispose();
  }

  void _resetPreview() {
    final batch = _batch;
    _batch = null;
    _applied = false;
    if (batch != null) unawaited(batch.dispose());
  }

  Future<void> _addFolder() async {
    setState(() => _busy = true);
    try {
      final folder =
          await FilePicker.getDirectoryPath(dialogTitle: '选择要转换的文件夹');
      if (folder == null || !mounted) return;
      final resolved = await Directory(folder).resolveSymbolicLinks();
      if (!mounted || _roots.contains(resolved)) return;
      setState(() {
        _roots.add(resolved);
        _resetPreview();
      });
    } on Exception {
      if (mounted) _message('无法打开此文件夹');
    } finally {
      if (mounted) setState(() => _busy = false);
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

  Future<void> _prepare() async {
    setState(() {
      _resetPreview();
      _busy = true;
      _scanning = true;
      _cancel = false;
      _done = 0;
      _total = null;
      _currentPath = null;
    });
    final batch = ConversionBatch(
      options: WebpOptions(
        mode: _mode,
        quality: _quality,
        maximumCompression: _maximumCompression,
      ),
      encoder: const WebpEncoder(),
      recycle: (path) => _filesChannel.invokeMethod<void>('recycle', path),
    );
    try {
      await batch.prepare(
        _roots,
        cancelled: () => _cancel || !mounted,
        progress: _updateProgress,
      );
      if (mounted && !_cancel) setState(() => _batch = batch);
    } on Exception catch (error) {
      if (mounted) {
        _message(error is FormatException ? error.message : '无法创建转换预览');
      }
    } finally {
      if (!identical(_batch, batch)) await batch.dispose();
      if (mounted) {
        setState(() {
          _busy = false;
          _scanning = false;
        });
      }
    }
  }

  Future<void> _apply(int count) async {
    final batch = _batch!;
    final lossy = batch.options.mode == WebpMode.lossy;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('替换 $count 张图片？'),
        content: Text(
          lossy
              ? '将以画质 ${batch.options.quality} 生成同名 WebP。有损转换会改变像素，写入并校验成功后，原图将移到回收站。'
              : '将生成同名 WebP，校验成功后把原图移到回收站。',
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认替换'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    setState(() {
      _busy = true;
      _done = 0;
      _total = count;
      _currentPath = null;
    });
    try {
      await batch.apply(progress: _updateProgress);
      widget.onOutput?.call(batch.items.where((item) =>
          item.status == ConversionStatus.replaced ||
          item.status == ConversionStatus.originalKept));
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _applied = true;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final batch = _batch;
    final entries = batch?.items ?? const <ConversionItem>[];
    final ready =
        entries.where((item) => item.status == ConversionStatus.ready).toList();
    final replaced = entries
        .where((item) => item.status == ConversionStatus.replaced)
        .toList();
    final originalsKept = entries
        .where((item) => item.status == ConversionStatus.originalKept)
        .length;
    final savings = (_applied ? replaced : ready)
        .fold<int>(0, (sum, item) => sum + item.savings);
    final supported = Platform.isWindows || Platform.isMacOS;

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
                                        : () => setState(() {
                                              _roots.remove(root);
                                              _resetPreview();
                                            }),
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
                                        setState(() {
                                          _mode = mode;
                                          _resetPreview();
                                        });
                                      },
                              ),
                              if (_mode == WebpMode.lossless) ...[
                                CheckboxListTile(
                                  title: const Text('更小体积（转换较慢）'),
                                  contentPadding: EdgeInsets.zero,
                                  value: _maximumCompression,
                                  onChanged: _busy
                                      ? null
                                      : (value) => setState(() {
                                            _maximumCompression = value!;
                                            _resetPreview();
                                          }),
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
                                      : (value) => setState(() {
                                            _quality = value.round();
                                            _resetPreview();
                                          }),
                                ),
                                const Text('有损转换会改变像素。'),
                              ],
                              const Text('校验通过且文件更小才替换，原图移入回收站。'),
                              const SizedBox(height: 12),
                              if (batch != null && !_busy) ...[
                                Text(_applied
                                    ? '已替换 ${replaced.length} 张 · 跳过 ${entries.length - replaced.length - originalsKept} 张'
                                    : '扫描到 ${entries.length} 张 · 可替换 ${ready.length} 张 · 跳过 ${entries.length - ready.length} 张'),
                                if (_applied && originalsKept > 0)
                                  Text('$originalsKept 张未能移到回收站，两份文件均保留。'),
                                if (_applied && savings > 0)
                                  Text('原目录文件体积减少 ${_size(savings)}'),
                                if (!_applied && savings > 0)
                                  Text('预计减少 ${_size(savings)}'),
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
                                    if (item.sourceBytes != null &&
                                        item.outputBytes != null)
                                      '${_size(item.sourceBytes!)} → ${_size(item.outputBytes!)}',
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
                    if (_busy && (_scanning || _total != null))
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(_total == null
                                ? '正在扫描子文件夹…'
                                : '${_scanning ? '正在试转' : '正在写入'} $_done / $_total'),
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
                      child: Wrap(
                        spacing: 12,
                        runSpacing: 8,
                        children: [
                          if (_scanning)
                            OutlinedButton(
                              onPressed: _cancel
                                  ? null
                                  : () => setState(() => _cancel = true),
                              child: Text(_cancel ? '正在取消…' : '取消预览'),
                            )
                          else
                            OutlinedButton(
                              onPressed:
                                  _busy || _roots.isEmpty ? null : _prepare,
                              child: const Text('扫描并预览'),
                            ),
                          if (batch != null && !_applied)
                            FilledButton(
                              onPressed: _busy || ready.isEmpty
                                  ? null
                                  : () => _apply(ready.length),
                              child: const Text('替换原图'),
                            ),
                        ],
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
      ConversionStatus.ready => '可转换',
      ConversionStatus.notSmaller => '体积未减小',
      ConversionStatus.conflict => '同名冲突',
      ConversionStatus.failed => '已跳过',
      ConversionStatus.replaced => '已替换',
      ConversionStatus.originalKept => '原图仍保留',
    };

String _size(int bytes) {
  if (bytes < 1000) return '$bytes B';
  if (bytes < 1000000) return '${(bytes / 1000).toStringAsFixed(0)} KB';
  return '${(bytes / 1000000).toStringAsFixed(2)} MB';
}
