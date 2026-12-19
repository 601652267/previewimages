import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

import 'webp_verification.dart';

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
}

class WebpEncoder {
  const WebpEncoder({this.executable, this.verifierExecutable});

  final String? executable;
  final String? verifierExecutable;

  String get _toolsDirectory =>
      p.join(p.dirname(Platform.resolvedExecutable), 'webp');

  String? get _verifier =>
      verifierExecutable ??
      (Platform.isWindows && executable == null
          ? p.join(_toolsDirectory, 'webp-verifier.exe')
          : null);

  String get _command {
    if (executable != null) return executable!;
    final bundled =
        p.join(_toolsDirectory, Platform.isWindows ? 'cwebp.exe' : 'cwebp');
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
    final verifier = _verifier;
    if (verifier != null && !await File(verifier).exists()) {
      throw const FormatException('找不到 WebP 校验工具。请解压并使用完整安装包。');
    }
  }

  Future<void> encode(File source, File output, WebpOptions options) async {
    final lossless = options.mode == WebpMode.lossless;
    final arguments = [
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
    ];
    final result = await Process.run(_command, arguments,
        stdoutEncoding: null, stderrEncoding: null);
    if (result.exitCode != 0) {
      throw FormatException('WebP 编码失败（退出码 ${result.exitCode}）');
    }
  }

  Future<void> verify(File source, File output, WebpOptions options) async {
    final lossless = options.mode == WebpMode.lossless;
    final sourcePath = source.path;
    final outputPath = output.path;
    final verifier = _verifier;
    final failure = verifier == null
        ? await Isolate.run(
            () => verifyWebp(sourcePath, outputPath, lossless: lossless))
        : await _verifyWithWorker(verifier, sourcePath, outputPath, lossless);
    if (failure != null) throw FormatException(failure);
  }

  Future<String?> _verifyWithWorker(String verifier, String sourcePath,
      String outputPath, bool lossless) async {
    final ProcessResult result;
    try {
      result = await Process.run(
        verifier,
        [sourcePath, outputPath, lossless ? 'lossless' : 'lossy'],
        stdoutEncoding: null,
        stderrEncoding: null,
      );
    } on ProcessException {
      return '无法启动 WebP 校验工具';
    }
    if (result.exitCode != 0) {
      return 'WebP 校验进程异常退出（退出码 ${result.exitCode}）';
    }
    final response =
        utf8.decode(result.stdout as List<int>, allowMalformed: true).trim();
    if (response == 'OK') return null;
    return response.isEmpty ? 'WebP 校验工具未返回结果' : response;
  }
}
