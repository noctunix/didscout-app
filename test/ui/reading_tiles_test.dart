import 'package:didscout_app/capture/readings.dart';
import 'package:didscout_app/session/session_markers.dart';
import 'package:didscout_app/ui/reading_tiles.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  final now = DateTime.utc(2026, 1, 1, 12);

  Future<void> pumpTiles(
    WidgetTester tester, {
    Map<ReadingQuantity, num> liveValues = const {
      ReadingQuantity.tyrePressureFl: 2.4,
    },
    Map<ReadingQuantity, DateTime> liveReadAt = const {},
    bool socMeasured = false,
  }) => tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: ReadingTiles(
            liveValues: liveValues,
            liveReadAt: liveReadAt,
            socMeasured: socMeasured,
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

  testWidgets('the live predicted max charging power shows as an estimate', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await pumpTiles(
      tester,
      liveValues: const {
        ReadingQuantity.soc: 61,
        ReadingQuantity.chargePowerMax: 85,
      },
      socMeasured: true,
    );

    expect(find.text('≈ 85 kW'), findsOneWidget);
    expect(find.text('61 %'), findsOneWidget);
    expect(find.text('Estimate'), findsOneWidget);
    expect(
      find.bySemanticsLabel(
        'Max. charging power, approximately 85 kilowatts, estimated from '
        'the vehicle',
      ),
      findsOneWidget,
    );
    semantics.dispose();
  });
}
