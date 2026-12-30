import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'conversion_diagnostics.dart';
import 'webp_encoder.dart';

enum ConversionStatus {
  belowMinimum,
  notSmaller,
  conflict,
  failed,
  replaced,
  originalKept,
  recycleUnconfirmed,
}

class ConversionItem {
  ConversionItem(this.source, this.destination);

  final File source;
  final File destination;
  late ConversionStatus status;
  String? detail;
  int? sourceBytes;
  int? outputBytes;
  int get savings => (sourceBytes ?? 0) - (outputBytes ?? 0);

  bool get hasOutput =>
      status == ConversionStatus.replaced ||
      status == ConversionStatus.originalKept ||
      status == ConversionStatus.recycleUnconfirmed;
}

/// Scans for conflicts before converting and replacing files one at a time.
class ConversionBatch {
  ConversionBatch({
    required this.options,
    required this.encoder,
    required Future<void> Function(String path) recycle,
    this.minimumSourceBytes = defaultMinimumSourceBytes,
    this.diagnostics,
  })  : assert(minimumSourceBytes >= 0),
        _recycle = recycle;

  static const defaultMinimumSourceBytes = 300000;
  final WebpOptions options;
  final WebpEncoder encoder;
  final int minimumSourceBytes;
  final ConversionDiagnostics? diagnostics;
  final Future<void> Function(String path) _recycle;
  final items = <ConversionItem>[];
  final scanErrors = <String>[];
  bool _completed = false;

  bool get canShutDown =>
      _completed &&
      scanErrors.isEmpty &&
      items.any((item) =>
          item.status == ConversionStatus.replaced ||
          item.status == ConversionStatus.notSmaller) &&
      !items.any((item) =>
          item.status == ConversionStatus.failed ||
          item.status == ConversionStatus.originalKept ||
          item.status == ConversionStatus.recycleUnconfirmed);

  static const _inputExtensions = {'.png', '.jpg', '.jpeg'};

  Future<void> run(
    Iterable<String> roots, {
    required bool Function() cancelled,
    required void Function(int done, int total, String? path) progress,
  }) async {
    _completed = false;
    final log = diagnostics;
    if (log != null) {
      await log.record('check-tools', {
        'mode': options.mode.name,
        if (options.mode == WebpMode.lossy) 'quality': options.quality,
        'minimumSourceBytes': minimumSourceBytes,
      });
    }
    await encoder.checkAvailable();
    if (log != null) await log.record('scan-folders');
    final candidates = await _scan(roots, cancelled);
    if (candidates.isEmpty || cancelled()) {
      if (log != null) {
        await log.record('finished', {'stopped': cancelled(), 'processed': 0});
      }
      return;
    }

    candidates.sort((a, b) => a.source.path.compareTo(b.source.path));
    final destinations = <String, int>{};
    for (final item in candidates) {
      destinations.update(_key(item.destination.path), (count) => count + 1,
          ifAbsent: () => 1);
    }

    if (log != null) await log.record('create-workspace');
    final temporary =
        await Directory.systemTemp.createTemp('previewimages-webp-');
    try {
      for (var index = 0; index < candidates.length && !cancelled(); index++) {
        final item = candidates[index];
        progress(index, candidates.length, item.source.path);
        if (log != null) {
          await log.record('file', {
            'file': p.basename(item.source.path),
            'index': index + 1,
            'total': candidates.length,
          });
        }
        if (destinations[_key(item.destination.path)]! > 1) {
          item.status = ConversionStatus.conflict;
          item.detail = '多个原图对应同一个 WebP 文件名';
        } else {
          await _convertItem(item, temporary, index);
        }
        items.add(item);
        if (log != null) {
          await log.record('file-result', {
            'status': item.status.name,
            if (item.detail != null) 'detail': item.detail,
          });
        }
      }
      progress(items.length, candidates.length, null);
    } finally {
      if (log != null) await log.record('cleanup');
      try {
        await temporary.delete(recursive: true);
      } on FileSystemException {
        // A locked temporary file must not discard the results.
      }
    }
    if (log != null) {
      await log.record('finished', {
        'stopped': cancelled(),
        'processed': items.length,
        'total': candidates.length,
      });
    }
    _completed = !cancelled() && items.length == candidates.length;
  }

  Future<List<ConversionItem>> _scan(
      Iterable<String> roots, bool Function() cancelled) async {
    final candidates = <ConversionItem>[];
    final pending = roots.toList();
    final visited = <String>{};
    while (pending.isNotEmpty && !cancelled()) {
      final path = pending.removeLast();
      try {
        final directory =
            Directory(await Directory(path).resolveSymbolicLinks());
        if (!visited.add(_key(directory.path))) continue;
        await for (final entity in directory.list(followLinks: false)) {
          if (cancelled()) return candidates;
          if (entity is Directory) {
            pending.add(entity.path);
          } else if (entity is File &&
              _inputExtensions
                  .contains(p.extension(entity.path).toLowerCase())) {
            final destination = File('${p.withoutExtension(entity.path)}.webp');
            candidates.add(ConversionItem(entity, destination));
          }
        }
      } on FileSystemException {
        scanErrors.add(path);
      }
    }

    return candidates;
  }

  Future<void> _convertItem(
      ConversionItem item, Directory temporary, int index) async {
    final source = File(p.join(temporary.path,
        'source-$index${p.extension(item.source.path).toLowerCase()}'));
    final converted = File(p.join(temporary.path, 'output-$index.webp'));
    final log = diagnostics;
    try {
      if (await _occupied(item.destination)) {
        item.status = ConversionStatus.conflict;
        item.detail = '已有同名 WebP';
        return;
      }
      if (await FileSystemEntity.type(item.source.path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw const FormatException('原图已移动或不再是普通文件');
      }
      if (minimumSourceBytes > 0 &&
          _skipBelowMinimum(item, await item.source.length())) {
        return;
      }
      await item.source.copy(source.path);
      if (_skipBelowMinimum(item, await source.length())) return;
      final sourceDigest = await _digest(source);
      if (log != null) await log.record('encode', {'bytes': item.sourceBytes});
      await encoder.encode(source, converted, options);
      if (log != null) await log.record('verify');
      await encoder.verify(source, converted, options);
      item.outputBytes = await converted.length();
      if (item.savings <= 0) {
        item.status = ConversionStatus.notSmaller;
      } else {
        await _replaceItem(item, converted, sourceDigest);
      }
    } on Exception catch (error) {
      item.status = ConversionStatus.failed;
      item.detail = _describe(error);
    } finally {
      if (log != null) await log.record('cleanup-file');
      await _deleteFileIfPossible(source);
      await _deleteFileIfPossible(converted);
    }
  }

  bool _skipBelowMinimum(ConversionItem item, int bytes) {
    item.sourceBytes = bytes;
    if (bytes >= minimumSourceBytes) return false;
    item.status = ConversionStatus.belowMinimum;
    return true;
  }

  Future<void> _replaceItem(
      ConversionItem item, File converted, Digest sourceDigest) async {
    final log = diagnostics;
    if (log != null) await log.record('write');
    await _checkSource(item.source, sourceDigest);
    if (await _occupied(item.destination)) {
      item.status = ConversionStatus.conflict;
      item.detail = '已有同名 WebP';
      return;
    }
    // Exclusive creation also protects against a competing conversion process.
    await item.destination.create(exclusive: true);
    try {
      final expectedDigest = await _digest(converted);
      final output = await item.destination.open(mode: FileMode.write);
      try {
        await for (final bytes in converted.openRead()) {
          await output.writeFrom(bytes);
        }
        await output.flush();
      } finally {
        await output.close();
      }
      if (await _digest(item.destination) != expectedDigest) {
        throw const FormatException('输出文件校验失败');
      }
    } on Exception {
      await _deleteFileIfPossible(item.destination);
      rethrow;
    }

    try {
      await _checkSource(item.source, sourceDigest);
      if (log != null) await log.record('recycle');
      await _recycle(item.source.path);
      item.status = ConversionStatus.replaced;
    } on Exception catch (error) {
      item.status = await _sourceStillPresent(item.source)
          ? ConversionStatus.originalKept
          : ConversionStatus.recycleUnconfirmed;
      item.detail = error is FormatException ? error.message : '无法将原图移到回收站';
    }
  }

  Future<bool> _sourceStillPresent(File source) async {
    try {
      return await FileSystemEntity.type(source.path, followLinks: false) ==
          FileSystemEntityType.file;
    } on FileSystemException {
      return false;
    }
  }

  Future<void> _checkSource(File source, Digest expectedDigest) async {
    if (await FileSystemEntity.type(source.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await _digest(source) != expectedDigest) {
      throw const FormatException('原图已变更，保留现有文件');
    }
  }

  static Future<bool> _occupied(File file) async =>
      await FileSystemEntity.type(file.path, followLinks: false) !=
      FileSystemEntityType.notFound;

  static Future<Digest> _digest(File file) =>
      sha256.bind(file.openRead()).first;
  static String _key(String path) =>
      Platform.isWindows || Platform.isMacOS ? path.toLowerCase() : path;

  static String _describe(Exception error) =>
      error is FormatException ? error.message : '无法处理或保存此文件';

  static Future<void> _deleteFileIfPossible(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      // A locked file should not stop processing the rest of the batch.
    }
  }
}
