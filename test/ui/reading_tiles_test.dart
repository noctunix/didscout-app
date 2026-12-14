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
    ({Battery12vReading reading, DateTime at})? battery12v,
    bool battery12vReading = false,
    VoidCallback? onBattery12vTap,
    ThemeData? theme,
  }) => tester.pumpWidget(
    MaterialApp(
      theme: theme,
      home: Scaffold(
        body: SingleChildScrollView(
          child: ReadingTiles(
            liveValues: liveValues,
            liveReadAt: liveReadAt,
            socMeasured: socMeasured,
            battery12v: battery12v,
            battery12vReading: battery12vReading,
            onBattery12vTap: onBattery12vTap,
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

  group('12 V battery tile', () {
    ColorScheme colorsOf(WidgetTester tester) =>
        Theme.of(tester.element(find.byType(Battery12vTile))).colorScheme;

    Color? cardColor(WidgetTester tester) => tester
        .widget<Card>(
          find.descendant(
            of: find.byType(Battery12vTile),
            matching: find.byType(Card),
          ),
        )
        .color;

    testWidgets('a fresh charging sample is tinted good and says so', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await pumpTiles(
        tester,
        battery12v: (
          reading: const Battery12vReading(
            voltageV: 15.075,
            currentA: 0.913,
            socPercent: 95,
          ),
          at: now.subtract(const Duration(seconds: 30)),
        ),
      );

      expect(find.text('15.1 V'), findsOneWidget);
      expect(find.text('charging · 95 %'), findsOneWidget);
      expect(find.text('Good'), findsOneWidget);
      expect(
        cardColor(tester),
        battery12vHealthColors(Battery12vHealth.good, colorsOf(tester)).$1,
      );
      expect(
        find.bySemanticsLabel(
          '12 V battery, 15.1 volts, charging, state of charge 95 percent, '
          'health good',
        ),
        findsOneWidget,
      );
      semantics.dispose();
    });

    testWidgets('a low resting voltage is tinted fair, a discharged one '
        'poor, also in the dark theme', (tester) async {
      await pumpTiles(
        tester,
        theme: ThemeData(brightness: Brightness.dark),
        battery12v: (
          reading: const Battery12vReading(
            voltageV: 12.2,
            currentA: -0.05,
            socPercent: 60,
          ),
          at: now,
        ),
      );
      expect(find.text('resting · 60 %'), findsOneWidget);
      expect(find.text('Fair'), findsOneWidget);
      expect(
        cardColor(tester),
        battery12vHealthColors(Battery12vHealth.fair, colorsOf(tester)).$1,
      );

      await pumpTiles(
        tester,
        theme: ThemeData(brightness: Brightness.dark),
        battery12v: (
          reading: const Battery12vReading(
            voltageV: 11.8,
            currentA: -1.5,
            socPercent: 20,
          ),
          at: now,
        ),
      );
      expect(find.text('discharging · 20 %'), findsOneWidget);
      expect(find.text('Poor'), findsOneWidget);
      expect(cardColor(tester), colorsOf(tester).errorContainer);
    });

    testWidgets('a sample older than three minutes is greyed with its age', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await pumpTiles(
        tester,
        battery12v: (
          reading: const Battery12vReading(
            voltageV: 12.6,
            currentA: 0,
            socPercent: 80,
          ),
          at: now.subtract(const Duration(minutes: 5)),
        ),
      );

      expect(find.text('12.6 V'), findsOneWidget);
      expect(find.text('Good, 5 min ago'), findsOneWidget);
      expect(cardColor(tester), colorsOf(tester).surfaceContainerHighest);
      expect(
        find.bySemanticsLabel(
          '12 V battery, 12.6 volts, resting, state of charge 80 percent, '
          'health good, read 5 min ago',
        ),
        findsOneWidget,
      );
      semantics.dispose();
    });

    testWidgets('without a sample the tile says not read', (tester) async {
      final semantics = tester.ensureSemantics();
      await pumpTiles(tester);

      expect(find.byType(Battery12vTile), findsOneWidget);
      expect(find.bySemanticsLabel('12 V battery, not read'), findsOneWidget);
      semantics.dispose();
    });

    testWidgets('a tap asks for a fresh read', (tester) async {
      var taps = 0;
      await pumpTiles(tester, onBattery12vTap: () => taps++);

      await tester.tap(find.byType(Battery12vTile));

      expect(taps, 1);
    });

    testWidgets('while a read is on its way the tile says so and ignores '
        'taps', (tester) async {
      final semantics = tester.ensureSemantics();
      var taps = 0;
      await pumpTiles(
        tester,
        battery12v: (
          reading: const Battery12vReading(
            voltageV: 12.6,
            currentA: 0,
            socPercent: 80,
          ),
          at: now.subtract(const Duration(minutes: 5)),
        ),
        battery12vReading: true,
        onBattery12vTap: () => taps++,
      );

      await tester.tap(find.byType(Battery12vTile));

      expect(taps, 0);
      expect(find.text('Reading…'), findsOneWidget);
      expect(
        find.bySemanticsLabel(
          '12 V battery, 12.6 volts, resting, state of charge 80 percent, '
          'health good, read 5 min ago, reading',
        ),
        findsOneWidget,
      );
      semantics.dispose();
    });
  });
}
