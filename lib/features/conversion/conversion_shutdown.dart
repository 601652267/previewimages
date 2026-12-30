import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

Future<void> requestWindowsShutdown() async {
  final root = Platform.environment['SystemRoot'];
  if (!Platform.isWindows || root == null || !p.isAbsolute(root)) {
    throw const FormatException('无法找到 Windows 系统目录');
  }
  // Windows implicitly forces apps to close when the system timeout is positive.
  final result = await Process.run(
    p.join(root, 'System32', 'shutdown.exe'),
    ['/s', '/t', '0', '/d', 'p:0:0'],
    stdoutEncoding: null,
    stderrEncoding: null,
  );
  if (result.exitCode != 0) {
    throw FormatException('Windows 未接受关机请求（退出码 ${result.exitCode}）');
  }
}

class ShutdownCountdown extends StatefulWidget {
  const ShutdownCountdown({super.key});

  @override
  State<ShutdownCountdown> createState() => _ShutdownCountdownState();
}

class _ShutdownCountdownState extends State<ShutdownCountdown> {
  static const _seconds = 60;
  int _remaining = _seconds;
  late final Timer _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (timer.tick >= _seconds) {
        timer.cancel();
        if (ModalRoute.of(context)?.isCurrent == true) {
          Navigator.pop(context, true);
        }
      } else {
        setState(() => _remaining = _seconds - timer.tick);
      }
    });
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('转换已完成'),
        content: Text('电脑将在 $_remaining 秒后关机，请保存其他应用中的工作。'),
        actions: [
          FilledButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消关机'),
          ),
        ],
      );
}
