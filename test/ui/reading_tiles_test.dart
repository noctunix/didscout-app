import 'package:didscout_app/capture/readings.dart';
import 'package:didscout_app/session/session_markers.dart';
import 'package:didscout_app/ui/reading_tiles.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  final now = DateTime.utc(2026, 1, 1, 12);

  Future<void> pumpTiles(
    WidgetTester tester, {
    required Map<ReadingQuantity, DateTime> liveReadAt,
  }) => tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: ReadingTiles(
            liveValues: const {ReadingQuantity.tyrePressureFl: 2.4},
            liveReadAt: liveReadAt,
            lastEntries: const {},
            phase: MarkerPhase.stand,
            due: const {},
            now: now,
            onTap: (_) {},
          ),
        ),
      ),
    ),
  );

  testWidgets('a held vehicle value shows how long ago it was read', (
    tester,
  ) async {
    await pumpTiles(
      tester,
      liveReadAt: {
        ReadingQuantity.tyrePressureFl: now.subtract(
          const Duration(minutes: 12),
        ),
      },
    );

    expect(find.text('Vehicle, 12 min ago'), findsOneWidget);
  });

  testWidgets('a held vehicle value read within the last minute shows no '
      'age', (tester) async {
    await pumpTiles(
      tester,
      liveReadAt: {
        ReadingQuantity.tyrePressureFl: now.subtract(
          const Duration(seconds: 20),
        ),
      },
    );

    expect(find.text('Vehicle'), findsOneWidget);
    expect(find.textContaining('ago'), findsNothing);
  });
}
