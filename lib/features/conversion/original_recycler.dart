import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

const _filesChannel = MethodChannel('previewimages/conversion');

Future<void> recycleOriginal(String path) async {
  if (!Platform.isWindows) {
    await _filesChannel.invokeMethod<void>('recycle', path);
    return;
  }

  // Keep Shell file operations outside the Flutter process.
  final executable = p.join(
      p.dirname(Platform.resolvedExecutable), 'previewimages_recycle.exe');
  final ProcessResult result;
  try {
    result = await Process.run(executable, [path],
        stdoutEncoding: null, stderrEncoding: null);
  } on ProcessException {
    throw const FormatException('无法启动回收站工具，请使用完整安装包');
  }
  if (result.exitCode == 1) {
    throw const FormatException('Windows 未能将原图移到回收站');
  }
  if (result.exitCode != 0) {
    throw FormatException('回收站进程异常退出（退出码 ${result.exitCode}）');
  }
}
