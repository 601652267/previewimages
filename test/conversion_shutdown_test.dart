import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:previewimages/features/conversion/conversion_batch.dart';
import 'package:previewimages/features/conversion/conversion_failure_log.dart';
import 'package:previewimages/features/conversion/conversion_shutdown.dart';
import 'package:previewimages/features/conversion/webp_conversion_page.dart';
import 'package:previewimages/features/conversion/webp_encoder.dart';

void main() {
  testWidgets('opening conversion shows unread failures until acknowledged',
      (tester) async {
    final reports = _UnreadReports();
    Widget page() => MaterialApp(
        home: WebpConversionPage(key: UniqueKey(), failureLog: reports));
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    expect(find.textContaining('损坏的照片.jpg'), findsOneWidget);
    expect(find.textContaining('日志目录'), findsOneWidget);
    expect(reports.read, isFalse);
    await tester.tap(find.text('我知道了'));
    await tester.pumpAndSettle();
    expect(reports.read, isTrue);
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });

  group('saving failure reports before shutdown', () {
    late Directory root;
    late ConversionFailureLog log;
    late ConversionBatch batch;

    setUp(() async {
      root =
          await Directory.systemTemp.createTemp('previewimages-failure-test-');
      log =
          ConversionFailureLog(directory: Directory(p.join(root.path, 'logs')));
      batch = ConversionBatch(
        options: const WebpOptions(),
        minimumSourceBytes: 0,
        encoder: const _FailedEncoder(),
        recycle: (_) async => fail('A failed image must not be recycled'),
      );
      await File(p.join(root.path, '损坏的照片.jpg')).writeAsString('invalid');
      await batch
          .run([root.path], cancelled: () => false, progress: (_, __, ___) {});
    });

    tearDown(() async => root.delete(recursive: true));

    test(
        'all failed images are logged before immediate shutdown, then acknowledged once',
        () async {
      var calls = 0;
      await finishConversion(
        batch,
        failureLog: log,
        shutdownEnabled: () => true,
        shutdown: () async {
          calls++;
          final report = (await log.pending()).single;
          expect(await report.readAsString(), contains('损坏的照片.jpg  —  无法编码'));
        },
      );
      expect(calls, 1);
      final reopened =
          ConversionFailureLog(directory: Directory(p.join(root.path, 'logs')));
      final unread = await reopened.pending();
      expect(unread, hasLength(1));
      await reopened.acknowledge(unread);
      expect(await reopened.pending(), isEmpty);
      final saved = await unread.single.parent.list().single;
      expect(await File(saved.path).readAsString(), contains('损坏的照片.jpg'));
    });

    test('disabled shutdown saves failures and preserves other unread batches',
        () async {
      await finishConversion(
        batch,
        failureLog: log,
        shutdownEnabled: () => false,
        shutdown: () async => fail('Shutdown is disabled'),
      );
      final first = await log.pending();
      await log.save(batch);
      await log.acknowledge(first);
      expect(await log.pending(), hasLength(1));
    });

    test('a failed log write blocks shutdown', () async {
      final occupied = await File(p.join(root.path, 'occupied')).create();
      await expectLater(
        finishConversion(
          batch,
          failureLog: ConversionFailureLog(directory: Directory(occupied.path)),
          shutdownEnabled: () => true,
          shutdown: () async => fail('The failure log was not saved'),
        ),
        throwsFormatException,
      );
    });

    test('batch interruptions and scan errors keep the computer on', () async {
      batch.scanErrors.add('unreadable');
      await finishConversion(
        batch,
        batchError: '转换中断',
        failureLog: log,
        shutdownEnabled: () => true,
        shutdown: () async => fail('The batch was interrupted'),
      );
      expect(batch.canShutDown, isFalse);
      final report = await (await log.pending()).single.readAsString();
      expect(report, contains('unreadable'));
      expect(report, contains('转换中断'));
    });
  });
}

class _UnreadReports extends ConversionFailureLog {
  bool read = false;

  @override
  Future<List<File>> pending() async => read ? [] : [_ReportFile()];

  @override
  Future<void> acknowledge(Iterable<File> files) async {
    read = true;
  }
}

class _ReportFile extends Fake implements File {
  @override
  Directory get parent => Directory('conversion-failures');

  @override
  Future<List<String>> readAsLines({Encoding encoding = utf8}) async =>
      ['损坏的照片.jpg  —  无法编码'];
}

class _FailedEncoder extends WebpEncoder {
  const _FailedEncoder();

  @override
  Future<void> checkAvailable() async {}

  @override
  Future<void> encode(File source, File output, WebpOptions options) async {
    throw const FormatException('无法编码');
  }
}
