import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'webp_encoder.dart';

enum ConversionStatus {
  ready,
  notSmaller,
  conflict,
  failed,
  replaced,
  originalKept,
}

class ConversionItem {
  ConversionItem(this.source, this.destination);

  final File source;
  final File destination;
  ConversionStatus status = ConversionStatus.ready;
  String? detail;
  int? sourceBytes;
  int? outputBytes;
  File? _converted;
  Digest? _sourceDigest;

  int get savings => (sourceBytes ?? 0) - (outputBytes ?? 0);
}

/// Holds preview results in a temporary directory until the user confirms.
class ConversionBatch {
  ConversionBatch({
    required this.options,
    required this.encoder,
    required Future<void> Function(String path) recycle,
  }) : _recycle = recycle;

  final WebpOptions options;
  final WebpEncoder encoder;
  final Future<void> Function(String path) _recycle;
  final items = <ConversionItem>[];
  final scanErrors = <String>[];
  Directory? _temporary;

  static const _inputExtensions = {'.png', '.jpg', '.jpeg'};

  Future<void> prepare(
    Iterable<String> roots, {
    required bool Function() cancelled,
    required void Function(int done, int total, String? path) progress,
  }) async {
    await encoder.checkAvailable();
    final pending = roots.toList();
    final visited = <String>{};
    while (pending.isNotEmpty && !cancelled()) {
      final path = pending.removeLast();
      try {
        final directory =
            Directory(await Directory(path).resolveSymbolicLinks());
        if (!visited.add(_key(directory.path))) continue;
        await for (final entity in directory.list(followLinks: false)) {
          if (cancelled()) return;
          if (entity is Directory) {
            pending.add(entity.path);
          } else if (entity is File &&
              _inputExtensions
                  .contains(p.extension(entity.path).toLowerCase())) {
            final destination = File('${p.withoutExtension(entity.path)}.webp');
            items.add(ConversionItem(entity, destination));
          }
        }
      } on FileSystemException {
        scanErrors.add(path);
      }
    }

    if (items.isEmpty || cancelled()) return;
    items.sort((a, b) => a.source.path.compareTo(b.source.path));
    final destinations = <String, int>{};
    for (final item in items) {
      destinations.update(_key(item.destination.path), (count) => count + 1,
          ifAbsent: () => 1);
    }
    _temporary = await Directory.systemTemp.createTemp('previewimages-webp-');
    for (var index = 0; index < items.length && !cancelled(); index++) {
      final item = items[index];
      progress(index, items.length, item.source.path);
      if (destinations[_key(item.destination.path)]! > 1) {
        item.status = ConversionStatus.conflict;
        item.detail = '多个原图对应同一个 WebP 文件名';
        continue;
      }
      await _prepareItem(item, index);
    }
    if (!cancelled()) progress(items.length, items.length, null);
  }

  Future<void> _prepareItem(ConversionItem item, int index) async {
    final source = File(p.join(_temporary!.path,
        'source-$index${p.extension(item.source.path).toLowerCase()}'));
    final converted = File(p.join(_temporary!.path, 'preview-$index.webp'));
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
      await item.source.copy(source.path);
      item.sourceBytes = await source.length();
      item._sourceDigest = await _digest(source);
      await encoder.encode(source, converted, options);
      item.outputBytes = await converted.length();
      if (item.savings <= 0) {
        item.status = ConversionStatus.notSmaller;
      } else {
        item._converted = converted;
      }
    } on Exception catch (error) {
      item.status = ConversionStatus.failed;
      item.detail = _describe(error);
    } finally {
      await _deleteTemporary(source);
      if (item._converted == null) await _deleteTemporary(converted);
    }
  }

  Future<void> apply(
      {required void Function(int done, int total, String? path)
          progress}) async {
    final ready =
        items.where((item) => item.status == ConversionStatus.ready).toList();
    for (var index = 0; index < ready.length; index++) {
      final item = ready[index];
      progress(index, ready.length, item.source.path);
      await _applyItem(item);
    }
    progress(ready.length, ready.length, null);
  }

  Future<void> _applyItem(ConversionItem item) async {
    try {
      await _checkSource(item);
      if (await _occupied(item.destination)) {
        item.status = ConversionStatus.conflict;
        item.detail = '已有同名 WebP';
        return;
      }
      // Exclusive creation also protects against a competing conversion process.
      await item.destination.create(exclusive: true);
      try {
        final converted = item._converted!;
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
        await _deleteTemporary(item.destination);
        rethrow;
      }

      try {
        await _checkSource(item);
        await _recycle(item.source.path);
        item.status = ConversionStatus.replaced;
      } on Exception catch (error) {
        item.status = ConversionStatus.originalKept;
        item.detail = error is FormatException ? error.message : '无法将原图移到回收站';
      }
    } on Exception catch (error) {
      item.status = ConversionStatus.failed;
      item.detail = _describe(error);
    } finally {
      final converted = item._converted;
      item._converted = null;
      if (converted != null) await _deleteTemporary(converted);
    }
  }

  Future<void> _checkSource(ConversionItem item) async {
    if (await FileSystemEntity.type(item.source.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await _digest(item.source) != item._sourceDigest) {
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

  static Future<void> _deleteTemporary(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      // The batch directory is removed again when the page discards it.
    }
  }

  Future<void> dispose() async {
    final temporary = _temporary;
    _temporary = null;
    if (temporary == null) return;
    try {
      await temporary.delete(recursive: true);
    } on FileSystemException {
      // A locked temporary file must not prevent leaving the page.
    }
  }
}
