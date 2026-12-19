import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

class ConversionDiagnostics {
  const ConversionDiagnostics({File? file}) : _file = file;
  final File? _file;
  static const _maxBytes = 64 * 1024;

  Future<void> record(String stage,
      [Map<String, Object?> details = const {}]) async {
    final entry = jsonEncode({
      'time': DateTime.now().toIso8601String(),
      'stage': stage,
      ...details,
    });
    try {
      final file = _file ??
          File(p.join(
              Directory.systemTemp.path, 'previewimages-conversion-$pid.log'));
      final log = await file.open(mode: FileMode.append);
      try {
        final beginsWork = stage == 'file' || stage == 'check-tools';
        if (beginsWork && await log.length() >= _maxBytes) {
          await log.truncate(0);
          await log.setPosition(0);
        }
        await log.writeString('$entry\n');
        await log.flush();
      } finally {
        await log.close();
      }
    } on FileSystemException {
      // An unavailable diagnostic log must not prevent conversion.
    }
  }
}
