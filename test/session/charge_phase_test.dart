import 'package:didscout_app/session/charge_phase.dart';
import 'package:didscout_app/session/session_markers.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ChargePhaseDetector', () {
    final base = DateTime.utc(2026, 1, 1, 12);
    late ChargePhaseDetector detector;
    late int tick;

    /// Feeds one reading of [kw], received 10 s after the one before.
    MarkerPhase? reading(
      double? kw, {
      MarkerPhase? current,
      int? speedKmh = 0,
    }) => detector.update(
      powerKw: kw,
      readAt: kw == null ? null : base.add(Duration(seconds: 10 * tick++)),
      speedKmh: speedKmh,
      current: current,
    );

    setUp(() {
      detector = ChargePhaseDetector();
      tick = 0;
    });

    test('two readings in a row above 1 kW start the charge phase', () {
      expect(reading(11, current: MarkerPhase.stand), isNull);
      expect(reading(11, current: MarkerPhase.stand), MarkerPhase.charge);
    });

    test('exactly 1 kW does not count as charging', () {
      expect(reading(1, current: MarkerPhase.stand), isNull);
      expect(reading(1, current: MarkerPhase.stand), isNull);
    });

    test('a reading taken in before is not counted again', () {
      final readAt = base;
      MarkerPhase? same() => detector.update(
        powerKw: 50,
        readAt: readAt,
        speedKmh: 0,
        current: MarkerPhase.stand,
      );

      expect(same(), isNull);
      expect(same(), isNull);
    });

    test('a single reading above 1 kW between idle ones starts nothing', () {
      expect(reading(40, current: MarkerPhase.stand), isNull);
      expect(reading(0, current: MarkerPhase.stand), isNull);
      expect(reading(40, current: MarkerPhase.stand), isNull);
    });

    test('a poll without a fresh reading restarts the count', () {
      expect(reading(40, current: MarkerPhase.stand), isNull);
      expect(reading(null, current: MarkerPhase.stand), isNull);
      expect(reading(40, current: MarkerPhase.stand), isNull);
      expect(reading(40, current: MarkerPhase.stand), MarkerPhase.charge);
    });

    test('a speed above zero holds the charge phase back', () {
      expect(reading(40, current: MarkerPhase.drive, speedKmh: 5), isNull);
      expect(reading(40, current: MarkerPhase.drive, speedKmh: 5), isNull);
      expect(
        reading(40, current: MarkerPhase.drive, speedKmh: 0),
        MarkerPhase.charge,
      );
    });

    test('an unknown speed does not hold the charge phase back', () {
      expect(reading(40, current: null, speedKmh: null), isNull);
      expect(reading(40, current: null, speedKmh: null), MarkerPhase.charge);
    });

    test('charging replaces a manual park', () {
      expect(reading(40, current: MarkerPhase.park), isNull);
      expect(reading(40, current: MarkerPhase.park), MarkerPhase.charge);
    });

    test('two idle readings in a row end the charge phase in stand', () {
      reading(40, current: MarkerPhase.stand);
      reading(40, current: MarkerPhase.stand);

      expect(reading(0, current: MarkerPhase.charge), isNull);
      expect(reading(0, current: MarkerPhase.charge), MarkerPhase.stand);
      expect(reading(0, current: MarkerPhase.stand), isNull);
    });

    test('power coming back restarts the idle count', () {
      reading(40, current: MarkerPhase.stand);
      reading(40, current: MarkerPhase.stand);

      expect(reading(0, current: MarkerPhase.charge), isNull);
      expect(reading(40, current: MarkerPhase.charge), isNull);
      expect(reading(0, current: MarkerPhase.charge), isNull);
      expect(reading(0, current: MarkerPhase.charge), MarkerPhase.stand);
    });

    test('a manual charge phase without power is left alone', () {
      for (var i = 0; i < 5; i++) {
        expect(reading(0, current: MarkerPhase.charge), isNull);
      }
    });

    test('a manual charge phase ends once its power has stopped', () {
      expect(reading(0, current: MarkerPhase.charge), isNull);
      expect(reading(40, current: MarkerPhase.charge), isNull);
      expect(reading(0, current: MarkerPhase.charge), isNull);
      expect(reading(0, current: MarkerPhase.charge), MarkerPhase.stand);
    });

    test('power seen in one charge phase does not end the next', () {
      reading(40, current: MarkerPhase.stand);
      reading(40, current: MarkerPhase.stand);
      reading(0, current: MarkerPhase.charge);
      reading(0, current: MarkerPhase.charge);
      reading(0, current: MarkerPhase.stand);

      expect(reading(0, current: MarkerPhase.charge), isNull);
      expect(reading(0, current: MarkerPhase.charge), isNull);
    });
  });
}
