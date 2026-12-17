import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:path/path.dart' as p;
import 'package:previewimages/features/conversion/conversion_batch.dart';
import 'package:previewimages/features/conversion/webp_encoder.dart';

void main() {
  final executable = Platform.environment['PREVIEWIMAGES_TEST_CWEBP'];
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

  Future<ConversionBatch> prepare(WebpOptions options) async {
    final batch = ConversionBatch(
      options: options,
      encoder: WebpEncoder(executable: executable),
      recycle: (path) async {
        recycled.add(path);
        await File(path).rename('$path.recycled');
      },
    );
    addTearDown(batch.dispose);
    await batch.prepare([root.path, nested.path],
        cancelled: () => false, progress: (_, __) {});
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

    await batch.apply(progress: (_, __) {});

    expect(item.status, ConversionStatus.replaced, reason: item.detail);
    expect(recycled, [originalPath]);
    expect(item.destination.path, p.setExtension(originalPath, '.webp'));
    final output = image.decodeWebP(await item.destination.readAsBytes())!;
    expect(output.getBytes(order: image.ChannelOrder.rgba),
        originalImage.getBytes(order: image.ChannelOrder.rgba));
  },
      skip: executable == null
          ? 'Set PREVIEWIMAGES_TEST_CWEBP to run the encoder integration'
          : false);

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
    await batch.apply(progress: (_, __) {});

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
  },
      skip: executable == null
          ? 'Set PREVIEWIMAGES_TEST_CWEBP to run the encoder integration'
          : false);
}
