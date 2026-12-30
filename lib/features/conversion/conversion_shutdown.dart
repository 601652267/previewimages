import 'dart:io';

import 'package:path/path.dart' as p;

import 'conversion_batch.dart';
import 'conversion_failure_log.dart';

Future<void> finishConversion(
  ConversionBatch batch, {
  required ConversionFailureLog failureLog,
  required bool Function() shutdownEnabled,
  required Future<void> Function() shutdown,
  String? batchError,
}) async {
  try {
    await failureLog.save(batch, batchError: batchError);
  } on Exception {
    throw const FormatException('无法保存转换失败日志，本次不会自动关机');
  }
  if (batchError == null && batch.canShutDown && shutdownEnabled()) {
    await shutdown();
  }
}

Future<void> shutDownWindows() async {
  final root = Platform.environment['SystemRoot'];
  if (!Platform.isWindows || root == null || !p.isAbsolute(root)) {
    throw const FormatException('无法找到 Windows 系统目录');
  }
  final result = await Process.run(
    p.join(root, 'System32', 'shutdown.exe'),
    ['/s', '/t', '0', '/f', '/d', 'p:0:0'],
    stdoutEncoding: null,
    stderrEncoding: null,
  );
  if (result.exitCode != 0) {
    throw FormatException('Windows 关机失败（退出码 ${result.exitCode}）');
  }
}
