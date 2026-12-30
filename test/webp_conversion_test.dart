import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:path/path.dart' as p;
import 'package:previewimages/features/conversion/conversion_batch.dart';
import 'package:previewimages/features/conversion/conversion_diagnostics.dart';
import 'package:previewimages/features/conversion/webp_encoder.dart';

void main() {
  final executable = Platform.environment['PREVIEWIMAGES_TEST_CWEBP'];
  final verifier = Platform.environment['PREVIEWIMAGES_TEST_WEBP_VERIFIER'];
  final requiresEncoder = executable == null
      ? 'Set PREVIEWIMAGES_TEST_CWEBP to run the encoder integration'
      : false;
  late Directory root;
  late Directory nested;
  late List<String> recycled;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('previewimages-test-');
    nested =
        await Directory(p.join(root.path, 'a1', '子目录')).create(recursive: true);
    recycled = [];
  });

  tearDown(() async => root.delete(recursive: true));

  Future<File> png(String name, {bool tiny = false}) async {
    final size = tiny ? 1 : 120;
    final pixels = image.Image(width: size, height: size, numChannels: 4);
    if (!tiny) {
      for (final pixel in pixels) {
        pixel.setRgba(pixel.x, pixel.y, (pixel.x + pixel.y) % 256,
            pixel.x < 10 ? 0 : 255);
      }
    }
    return File(p.join(nested.path, name))
        .writeAsBytes(image.encodePng(pixels, level: tiny ? 6 : 0));
  }

  Future<ConversionBatch> convert(
    WebpOptions options, {
    WebpEncoder? encoder,
    String? verifierOverride,
    bool stopAfterFirstReplacement = false,
    ConversionDiagnostics? diagnostics,
    Future<void> Function(String path)? recycle,
    int minimumSourceBytes = 0,
  }) async {
    final batch = ConversionBatch(
      options: options,
      diagnostics: diagnostics,
      minimumSourceBytes: minimumSourceBytes,
      encoder: encoder ??
          WebpEncoder(
              executable: executable,
              verifierExecutable: verifierOverride ?? verifier),
      recycle: (path) async {
        final webp = File(p.setExtension(path, '.webp'));
        expect(image.decodeWebP(await webp.readAsBytes()), isNotNull);
        recycled.add(path);
        if (recycle == null) {
          await File(path).rename('$path.recycled');
        } else {
          await recycle(path);
        }
      },
    );
    await batch.run([root.path, nested.path],
        cancelled: () => stopAfterFirstReplacement && recycled.isNotEmpty,
        progress: (_, __, ___) {});
    return batch;
  }

  test('the default skips images below 300 KB before encoding', () async {
    final encoder = _RecordingEncoder();
    final batch = ConversionBatch(
      options: const WebpOptions(mode: WebpMode.lossy),
      encoder: encoder,
      recycle: (_) async => fail('No test input should reach the Recycle Bin'),
    );
    final files = [
      for (final (name, bytes) in [
        ('a.png', 299999),
        ('b.jpg', 300000),
        ('c.jpeg', 300001),
      ])
        await File(p.join(nested.path, name))
            .writeAsBytes(List<int>.filled(bytes, 0)),
    ];
    await batch
        .run([root.path], cancelled: () => false, progress: (_, __, ___) {});

    expect(encoder.attemptedSizes, [300000, 300001]);
    expect(batch.items.first.status, ConversionStatus.belowMinimum);
    expect(batch.items.first.sourceBytes, 299999);
    expect(batch.items.first.outputBytes, isNull);
    for (final file in files) {
      expect(await file.exists(), isTrue);
      expect(await File(p.setExtension(file.path, '.webp')).exists(), isFalse);
    }
  });

  test('a custom size limit applies in lossless mode and zero disables it',
      () async {
    await File(p.join(nested.path, 'small.png')).writeAsBytes([0]);
    final encoder = _RecordingEncoder();
    final filtered = await convert(const WebpOptions(),
        encoder: encoder, minimumSourceBytes: 1000);
    expect(filtered.items.single.status, ConversionStatus.belowMinimum);
    expect(filtered.canShutDown, isFalse);
    expect(encoder.attemptedSizes, isEmpty);

    await convert(const WebpOptions(), encoder: encoder, minimumSourceBytes: 0);
    expect(encoder.attemptedSizes, [1]);
  });

  test('recursive lossless conversion replaces verified smaller files directly',
      () async {
    final original = await png('照片01.png');
    final originalPath = await original.resolveSymbolicLinks();
    final originalImage = image.decodePng(await original.readAsBytes())!;
    final batch = await convert(const WebpOptions(maximumCompression: true));
    final item = batch.items.single;
    expect(item.status, ConversionStatus.replaced, reason: item.detail);
    expect(batch.canShutDown, isTrue);
    expect(item.savings, greaterThan(0));
    expect(await original.exists(), isFalse);
    expect(recycled, [originalPath]);
    expect(item.destination.path, p.setExtension(originalPath, '.webp'));
    final output = image.decodeWebP(await item.destination.readAsBytes())!;
    expect(output.getBytes(order: image.ChannelOrder.rgba),
        originalImage.getBytes(order: image.ChannelOrder.rgba));
  }, skip: requiresEncoder);

  test(
      'lossy replacement recycles only eligible originals after saving the WebP',
      () async {
    final replaced = await png('replace.png');
    final originalPath = await replaced.resolveSymbolicLinks();
    final conflict = await png('conflict.png');
    final tiny = await png('tiny.png', tiny: true);
    final duplicatePng = await png('duplicate.png');
    final duplicateJpg = await png('duplicate.jpg');
    final occupied = File(p.join(nested.path, 'conflict.webp'));
    await occupied.writeAsString('existing content');
    final batch = await convert(const WebpOptions(mode: WebpMode.lossy));
    final webp = File(p.setExtension(originalPath, '.webp'));
    final results = {
      for (final item in batch.items) p.basename(item.source.path): item
    };
    expect(results['replace.png']!.status, ConversionStatus.replaced,
        reason: results['replace.png']!.detail);
    expect(results['conflict.png']!.status, ConversionStatus.conflict);
    expect(results['tiny.png']!.status, ConversionStatus.notSmaller);
    expect(results['duplicate.png']!.status, ConversionStatus.conflict);
    expect(results['duplicate.jpg']!.status, ConversionStatus.conflict);
    expect(await tiny.exists(), isTrue);
    expect(await duplicatePng.exists(), isTrue);
    expect(await duplicateJpg.exists(), isTrue);
    expect(await occupied.readAsString(), 'existing content');
    expect(await replaced.exists(), isFalse);
    expect(await File('$originalPath.recycled').exists(), isTrue);
    expect(image.decodeWebP(await webp.readAsBytes()), isNotNull);
    expect(await conflict.exists(), isTrue);
    expect(recycled, [originalPath]);
  }, skip: requiresEncoder);

  test('lossy conversion skips a damaged PNG and continues with the next image',
      () async {
    final damaged = File(p.join(nested.path, 'a-damaged.png'));
    await damaged.writeAsBytes([137, 80, 78, 71, 13, 10, 26, 10]);
    final valid = await png('b-valid.png');
    final batch = await convert(const WebpOptions(mode: WebpMode.lossy));
    expect(batch.items.first.status, ConversionStatus.failed);
    expect(batch.canShutDown, isFalse);
    expect(batch.items.first.detail, contains('编码失败'));
    expect(batch.items.last.status, ConversionStatus.replaced,
        reason: batch.items.last.detail);
    expect(await damaged.exists(), isTrue);
    expect(await valid.exists(), isFalse);
  }, skip: requiresEncoder);

  test('unexpected verifier exit skips the file and keeps the original',
      () async {
    final original = await png('keep.png');
    // The encoder exits with an error when given the verifier's arguments.
    final batch = await convert(const WebpOptions(mode: WebpMode.lossy),
        verifierOverride: executable);
    final item = batch.items.single;
    expect(item.status, ConversionStatus.failed);
    expect(item.detail, contains('校验进程异常退出'));
    expect(await original.exists(), isTrue);
    expect(await item.destination.exists(), isFalse);
    expect(recycled, isEmpty);
  }, skip: requiresEncoder);

  test('a file changed during conversion is preserved', () async {
    final original = await png('changed.png');
    final batch = await convert(
      const WebpOptions(mode: WebpMode.lossy),
      encoder: _ChangingEncoder(
        original,
        executable: executable,
        verifierExecutable: verifier,
      ),
    );
    final item = batch.items.single;
    expect(item.status, ConversionStatus.failed);
    expect(item.detail, contains('原图已变更'));
    expect(await original.readAsString(), 'changed during conversion');
    expect(await item.destination.exists(), isFalse);
    expect(recycled, isEmpty);
  }, skip: requiresEncoder);

  test('stopping keeps completed replacements and leaves remaining files alone',
      () async {
    final first = await png('a.png');
    final second = await png('b.png');
    final batch = await convert(const WebpOptions(mode: WebpMode.lossy),
        stopAfterFirstReplacement: true);

    expect(batch.items.single.status, ConversionStatus.replaced);
    expect(batch.canShutDown, isFalse);
    expect(await first.exists(), isFalse);
    expect(await second.exists(), isTrue);
    expect(await File(p.setExtension(second.path, '.webp')).exists(), isFalse);
  }, skip: requiresEncoder);

  test('a failed recycle keeps verified WebPs and the batch continues',
      () async {
    final kept = await png('a-kept.png');
    final moved = await png('b-moved.png');
    final next = await png('c-next.png');
    final batch = await convert(
      const WebpOptions(mode: WebpMode.lossy),
      recycle: (path) async {
        final name = p.basename(path);
        if (name != 'a-kept.png') await File(path).rename('$path.recycled');
        if (name != 'c-next.png') {
          throw const FormatException('回收站进程异常退出');
        }
      },
    );

    expect(batch.items.map((item) => item.status), [
      ConversionStatus.originalKept,
      ConversionStatus.recycleUnconfirmed,
      ConversionStatus.replaced,
    ]);
    expect(batch.canShutDown, isFalse);
    expect(batch.items.take(2).map((item) => item.detail),
        everyElement(contains('回收站进程异常退出')));
    for (final item in batch.items) {
      expect(item.hasOutput, isTrue);
      expect(await item.destination.exists(), isTrue);
    }
    expect(await kept.exists(), isTrue);
    expect(await moved.exists(), isFalse);
    expect(await next.exists(), isFalse);
  }, skip: requiresEncoder);

  test('diagnostics record conversion phases with the basename only', () async {
    final original = await png('卡图.png');
    final log = File(p.join(root.path, 'conversion.log'));
    final batch = await convert(const WebpOptions(mode: WebpMode.lossy),
        diagnostics: ConversionDiagnostics(file: log));
    final lines = (await log.readAsLines())
        .map((line) => jsonDecode(line) as Map<String, dynamic>)
        .toList();

    expect(batch.items.single.status, ConversionStatus.replaced);
    expect(lines.map((line) => line['stage']), [
      'check-tools',
      'scan-folders',
      'create-workspace',
      'file',
      'encode',
      'verify',
      'write',
      'recycle',
      'cleanup-file',
      'file-result',
      'cleanup',
      'finished',
    ]);
    expect(lines.singleWhere((line) => line['stage'] == 'file')['file'],
        p.basename(original.path));
    expect(await log.readAsString(), isNot(contains(original.parent.path)));
  }, skip: requiresEncoder);
}

class _RecordingEncoder extends WebpEncoder {
  final attemptedSizes = <int>[];

  @override
  Future<void> checkAvailable() async {}

  @override
  Future<void> encode(File source, File output, WebpOptions options) async {
    attemptedSizes.add(await source.length());
    throw const FormatException('Test encoder stops before writing output');
  }
}

class _ChangingEncoder extends WebpEncoder {
  const _ChangingEncoder(this.original,
      {super.executable, super.verifierExecutable});

  final File original;

  @override
  Future<void> encode(File source, File output, WebpOptions options) async {
    await super.encode(source, output, options);
    await original.writeAsString('changed during conversion');
  }
}
