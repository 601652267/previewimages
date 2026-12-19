import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:path/path.dart' as p;
import 'package:previewimages/features/conversion/conversion_batch.dart';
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

  Future<ConversionBatch> prepare(WebpOptions options,
      {String? verifierOverride}) async {
    final batch = ConversionBatch(
      options: options,
      encoder: WebpEncoder(
          executable: executable,
          verifierExecutable: verifierOverride ?? verifier),
      recycle: (path) async {
        recycled.add(path);
        await File(path).rename('$path.recycled');
      },
    );
    addTearDown(batch.dispose);
    await batch.prepare([root.path, nested.path],
        cancelled: () => false, progress: (_, __, ___) {});
    return batch;
  }

  test(
      'recursive lossless preview is read only, then replaces verified smaller files',
      () async {
    final original = await png('照片01.png');
    final originalPath = await original.resolveSymbolicLinks();
    final originalImage = image.decodePng(await original.readAsBytes())!;
    final batch = await prepare(const WebpOptions(maximumCompression: true));
    final item = batch.items.single;
    expect(item.status, ConversionStatus.ready, reason: item.detail);
    expect(item.savings, greaterThan(0));
    expect(await original.exists(), isTrue);
    expect(await item.destination.exists(), isFalse);
    expect(recycled, isEmpty);

    await batch.apply(progress: (_, __, ___) {});

    expect(item.status, ConversionStatus.replaced, reason: item.detail);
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
    final changed = await png('changed.png');
    final occupied = File(p.join(nested.path, 'conflict.webp'));
    await occupied.writeAsString('existing content');
    final batch = await prepare(const WebpOptions(mode: WebpMode.lossy));
    final webp = File(p.setExtension(originalPath, '.webp'));
    expect(await replaced.exists(), isTrue);
    expect(await webp.exists(), isFalse);
    await changed.writeAsString('changed after preview');
    await batch.apply(progress: (_, __, ___) {});

    final results = {
      for (final item in batch.items) p.basename(item.source.path): item
    };
    expect(results['replace.png']!.status, ConversionStatus.replaced,
        reason: results['replace.png']!.detail);
    expect(results['conflict.png']!.status, ConversionStatus.conflict);
    expect(results['changed.png']!.status, ConversionStatus.failed);
    expect(await changed.readAsString(), 'changed after preview');
    expect(await occupied.readAsString(), 'existing content');
    expect(await replaced.exists(), isFalse);
    expect(await File('$originalPath.recycled').exists(), isTrue);
    expect(image.decodeWebP(await webp.readAsBytes()), isNotNull);
    expect(await conflict.exists(), isTrue);
    expect(recycled, [originalPath]);
  }, skip: requiresEncoder);

  test('lossy preview skips a damaged PNG and continues with the next image',
      () async {
    final damaged = File(p.join(nested.path, 'a-damaged.png'));
    await damaged.writeAsBytes([137, 80, 78, 71, 13, 10, 26, 10]);
    final valid = await png('b-valid.png');
    final batch = await prepare(const WebpOptions(mode: WebpMode.lossy));
    expect(batch.items.first.status, ConversionStatus.failed);
    expect(batch.items.first.detail, contains('编码失败'));
    expect(batch.items.last.status, ConversionStatus.ready,
        reason: batch.items.last.detail);
    await batch.apply(progress: (_, __, ___) {});
    expect(await damaged.exists(), isTrue);
    expect(await valid.exists(), isFalse);
  }, skip: requiresEncoder);

  test('unexpected verifier exit skips the file and keeps the original',
      () async {
    final original = await png('keep.png');
    // The encoder exits with an error when given the verifier's arguments.
    final batch = await prepare(const WebpOptions(mode: WebpMode.lossy),
        verifierOverride: executable);
    final item = batch.items.single;
    expect(item.status, ConversionStatus.failed);
    expect(item.detail, contains('校验进程异常退出'));
    await batch.apply(progress: (_, __, ___) {});
    expect(await original.exists(), isTrue);
    expect(await item.destination.exists(), isFalse);
    expect(recycled, isEmpty);
  }, skip: requiresEncoder);
}
