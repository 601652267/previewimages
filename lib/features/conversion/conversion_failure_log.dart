import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'conversion_batch.dart';

/// Each batch publishes its own report only after all entries are flushed.
class ConversionFailureLog {
  const ConversionFailureLog({Directory? directory}) : _directory = directory;

  final Directory? _directory;
  static const _pending = '.pending.log';

  Future<Directory> _folder() async =>
      _directory ??
      Directory(p.join((await getApplicationSupportDirectory()).path,
          'conversion-failures'));

  Future<void> save(ConversionBatch batch, {String? batchError}) async {
    final entries = <String>[
      if (batchError != null) '转换中断：$batchError',
      for (final folder in batch.scanErrors) '无法扫描文件夹：$folder',
    ];
    for (final item in batch.items) {
      final reason = switch (item.status) {
        ConversionStatus.failed => item.detail ?? '图片处理失败',
        ConversionStatus.originalKept =>
          'WebP 已保存，原图仍保留：${item.detail ?? "回收失败"}',
        ConversionStatus.recycleUnconfirmed =>
          'WebP 已保存，原图回收结果未确认：${item.detail ?? "请检查回收站"}',
        _ => null,
      };
      if (reason != null) entries.add('${item.source.path}  —  $reason');
    }
    if (entries.isEmpty) return;

    final folder = await _folder();
    await folder.create(recursive: true);
    final now = DateTime.now();
    final name = '${now.microsecondsSinceEpoch}-$pid';
    final staging = File(p.join(folder.path, '$name.tmp'));
    await staging.writeAsString(
      entries.map((entry) => '${now.toIso8601String()}  $entry\n').join(),
      flush: true,
    );
    await staging.rename(p.join(folder.path, '$name$_pending'));
  }

  Future<List<File>> pending() async {
    final folder = await _folder();
    if (!await folder.exists()) return [];
    final files = <File>[];
    await for (final entity in folder.list(followLinks: false)) {
      if (entity is File && entity.path.endsWith(_pending)) files.add(entity);
    }
    return files..sort((a, b) => a.path.compareTo(b.path));
  }

  Future<void> acknowledge(Iterable<File> files) async {
    for (final file in files) {
      if (!file.path.endsWith(_pending)) continue;
      try {
        await file.rename(
            '${file.path.substring(0, file.path.length - _pending.length)}.log');
      } on PathNotFoundException {
        // Another open window already acknowledged this report.
      }
    }
  }
}
