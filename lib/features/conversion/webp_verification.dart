import 'dart:io';
import 'dart:typed_data';

import 'package:image/image.dart' as image;
import 'package:path/path.dart' as p;

String? verifyWebp(String sourcePath, String outputPath,
    {required bool lossless}) {
  try {
    return _verifyConversion(sourcePath, outputPath, lossless);
  } on RangeError {
    return '图片数据不完整';
  } on FormatException {
    return '无法解码并校验图片';
  } on image.ImageException {
    return '无法解码并校验图片';
  } on Error {
    return '图片解码异常';
  }
}

bool _samePixels(image.Image original, image.Image converted) {
  final originalPixels = original.getBytes(order: image.ChannelOrder.rgba);
  final convertedPixels = converted.getBytes(order: image.ChannelOrder.rgba);
  if (originalPixels.length != convertedPixels.length) return false;
  for (var index = 0; index < originalPixels.length; index++) {
    if (originalPixels[index] != convertedPixels[index]) return false;
  }
  return true;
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
  if (lossless && !_samePixels(original, converted)) {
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
