import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:previewimages/features/conversion/conversion_shutdown.dart';

void main() {
  Future<bool?> openCountdown(WidgetTester tester) {
    return showDialog<bool>(
      context: tester.element(find.byType(Scaffold)),
      builder: (_) => const ShutdownCountdown(),
    );
  }

  testWidgets('only an uninterrupted countdown authorizes shutdown',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final result = openCountdown(tester);
    await tester.pump();
    expect(find.textContaining('60 秒'), findsOneWidget);
    await tester.pump(const Duration(seconds: 59));
    expect(find.textContaining('1 秒'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(await result, isTrue);
  });

  testWidgets('cancelling the countdown clears the pending shutdown',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final result = openCountdown(tester);
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消关机'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(minutes: 2));
    expect(await result, isFalse);
    expect(find.byType(ShutdownCountdown), findsNothing);
  });
}
