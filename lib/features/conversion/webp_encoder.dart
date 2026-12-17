import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as image;
import 'package:path/path.dart' as p;

enum WebpMode { lossless, lossy }

class WebpOptions {
  const WebpOptions({
    this.mode = WebpMode.lossless,
    this.quality = 90,
    this.maximumCompression = false,
  }) : assert(quality >= 1 && quality <= 100);

  final WebpMode mode;
  final int quality;
  final bool maximumCompression;

  bool get replacesOriginal => mode == WebpMode.lossless;
}

class WebpEncoder {
  const WebpEncoder({this.executable});

  final String? executable;

  String get _command {
    if (executable != null) return executable!;
    final bundled = p.join(p.dirname(Platform.resolvedExecutable), 'webp',
        Platform.isWindows ? 'cwebp.exe' : 'cwebp');
    if (File(bundled).existsSync()) return bundled;
    if (Platform.isMacOS) {
      for (final directory in ['/opt/homebrew/bin', '/usr/local/bin']) {
        final command = p.join(directory, 'cwebp');
        if (File(command).existsSync()) return command;
      }
    }
    return Platform.isWindows ? bundled : '/usr/bin/cwebp';
  }

  Future<void> checkAvailable() async {
    final ProcessResult result;
    try {
      result = await Process.run(_command, ['-version']);
    } on ProcessException {
      throw const FormatException(
          '找不到 WebP 编码器。请使用完整安装包，或在 macOS 上安装 WebP 工具。');
    }
    if (result.exitCode != 0) {
      throw const FormatException('无法启动 WebP 编码器。');
    }
  }

  Future<void> encode(File source, File output, WebpOptions options) async {
    final lossless = options.mode == WebpMode.lossless;
    final result = await Process.run(_command, [
      '-quiet',
      '-metadata',
      'all',
      if (lossless) ...[
        '-lossless',
        '-exact',
        '-m',
        options.maximumCompression ? '6' : '4',
        '-q',
        options.maximumCompression ? '100' : '75',
      ] else ...[
        '-q',
        '${options.quality}',
        '-sharp_yuv',
      ],
      source.path,
      '-o',
      output.path,
    ]);
    if (result.exitCode != 0) {
      throw const FormatException('编码失败或图片格式不受支持');
    }
    final sourcePath = source.path;
    final outputPath = output.path;
    final failure = await Isolate.run(() {
      try {
        return _verifyConversion(sourcePath, outputPath, lossless);
      } on RangeError {
        return '图片数据不完整';
      } on FormatException {
        return '无法解码并校验图片';
      } on image.ImageException {
        return '无法解码并校验图片';
      }
    });
    if (failure != null) throw FormatException(failure);
  }
}

String? _verifyConversion(String sourcePath, String outputPath, bool lossless) {
  final originalBytes = File(sourcePath).readAsBytesSync();
  final convertedBytes = File(outputPath).readAsBytesSync();
  final isPng = p.extension(sourcePath) == '.png';
  if (isPng) {
    final issue = _unsupportedPng(originalBytes);
    if (issue != null) return issue;
  }
  final original = image.decodeImage(originalBytes);
  final converted = image.decodeWebP(convertedBytes);
  if (original == null || converted == null) return '无法解码并校验图片';
  if (original.numFrames != 1 || converted.numFrames != 1) return '暂不处理动图';
  if (original.width != converted.width ||
      original.height != converted.height) {
    return '转换后的尺寸不一致';
  }
  if (original.iccProfile != null && !_hasWebpChunk(convertedBytes, 'ICCP')) {
    return '无法保留原色彩配置';
  }
  final exif = isPng ? original.exif : image.decodeJpgExif(originalBytes);
  final orientation = exif?.imageIfd.orientation ?? 1;
  if (orientation > 1) return '暂不转换需要按 EXIF 旋转或翻转的图片';
  if (exif != null && !exif.isEmpty && !_hasWebpChunk(convertedBytes, 'EXIF')) {
    return '无法保留原 EXIF 信息';
  }
  if (lossless &&
      !listEquals(
        original.getBytes(order: image.ChannelOrder.rgba),
        converted.getBytes(order: image.ChannelOrder.rgba),
      )) {
    return '无损像素校验未通过';
  }
  return null;
}

String? _unsupportedPng(Uint8List bytes) {
  if (bytes.length < 29) return 'PNG 文件不完整';
  if (bytes[24] > 8) return '暂不处理 16 位 PNG';
  final data = ByteData.sublistView(bytes);
  var hasStandardColor = false;
  var hasCustomColor = false;
  for (var offset = 8; offset + 12 <= bytes.length;) {
    final length = data.getUint32(offset);
    if (offset + 12 + length > bytes.length) return 'PNG 文件不完整';
    final type = String.fromCharCodes(bytes, offset + 4, offset + 8);
    if (type == 'acTL') return '暂不处理动图';
    if (type == 'cICP') return '暂不处理带 HDR 色彩声明的 PNG';
    if (type == 'sRGB' || type == 'iCCP') hasStandardColor = true;
    if (type == 'cHRM' ||
        (type == 'gAMA' &&
            length == 4 &&
            data.getUint32(offset + 8) != 45455)) {
      hasCustomColor = true;
    }
    offset += 12 + length;
  }
  if (hasCustomColor && !hasStandardColor) return '无法保留原 PNG 的色彩声明';
  return null;
}

bool _hasWebpChunk(Uint8List bytes, String name) {
  final data = ByteData.sublistView(bytes);
  for (var offset = 12; offset + 8 <= bytes.length;) {
    final size = data.getUint32(offset + 4, Endian.little);
    if (offset + 8 + size > bytes.length) return false;
    if (String.fromCharCodes(bytes, offset, offset + 4) == name) return true;
    offset += 8 + size + (size.isOdd ? 1 : 0);
  }
  return false;
}
