import 'dart:typed_data';

import 'package:didscout_app/capture/readings.dart';
import 'package:didscout_app/capture/vehicle_data.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List u16s(List<int> values) => Uint8List.fromList([
  for (final v in values) ...[v >> 8, v & 0xFF],
]);

Uint8List u32(int raw) => Uint8List.fromList([
  raw >> 24 & 0xFF,
  raw >> 16 & 0xFF,
  raw >> 8 & 0xFF,
  raw & 0xFF,
]);

Uint8List netCharge(int ampereSeconds) => u32(0x80000000 + ampereSeconds);

void main() {
  final t0 = DateTime.utc(2026, 1, 1, 12);
  DateTime after(int seconds) => t0.add(Duration(seconds: seconds));

  group('hvCurrentAmperes', () {
    double? current(int previous, int next, {int seconds = 10}) =>
        hvCurrentAmperes(
          previousNetAs: previous,
          previousAt: t0,
          netAs: next,
          at: after(seconds),
        );

    test('is the change in ampere-seconds per second', () {
      expect(current(1000, 2200), 120);
      expect(current(-500, -1700, seconds: 20), -60);
      expect(current(2000, 2000), 0);
    });

    test('is positive into the battery across zero', () {
      expect(current(-1000, 500), 150);
    });

    test('a gap beyond 60 s gives none, exactly 60 s still counts', () {
      expect(current(0, 6000, seconds: 61), isNull);
      expect(current(0, 6000, seconds: 60), 100);
    });

    test('a sample that is not newer gives none', () {
      expect(current(0, 100, seconds: 0), isNull);
      expect(current(0, 100, seconds: -5), isNull);
    });

    test('a counter reset to about zero gives none', () {
      expect(current(36000, 12), isNull);
      expect(current(-4000, -3), isNull);
      // Moving within the band around zero is a measurement.
      expect(current(10, 30), 2);
    });

    test('a current the pack cannot carry gives none', () {
      expect(current(0, 10001), isNull);
      expect(current(0, -10001), isNull);
      expect(current(0, 10000), 1000);
    });
  });

  group('CapacityEstimator', () {
    // 150 Ah: one percentage point is 5400 ampere-seconds.
    const asPerPoint = 5400;

    /// Feeds a state of charge moving from [fromSoc] by one point a
    /// minute for [minutes], the counter running along from [startAs].
    void feed(
      CapacityEstimator estimator, {
      required int fromSoc,
      required int minutes,
      required int step,
      int startAs = 100000,
      int startAt = 0,
    }) {
      for (var i = 0; i <= minutes; i++) {
        final at = after(startAt + i * 60);
        estimator
          ..addNetCharge(startAs + i * step * asPerPoint, at)
          ..addInternalSoc((fromSoc + i * step).toDouble(), at);
      }
      estimator.addNetCharge(
        startAs + minutes * step * asPerPoint,
        after(startAt + minutes * 60 + 30),
      );
    }

    test('scales the charge between the lowest and the highest state of '
        'charge to one hundred percent', () {
      final estimator = CapacityEstimator();
      feed(estimator, fromSoc: 30, minutes: 25, step: 1);

      final estimate = estimator.estimate!;
      expect(estimate.ampereHours, closeTo(150, 1e-9));
      expect(estimate.lowSocPercent, 30);
      expect(estimate.highSocPercent, 55);
      expect(estimate.at, after(25 * 60));
    });

    test('a discharge measures the same capacity', () {
      final estimator = CapacityEstimator();
      feed(estimator, fromSoc: 70, minutes: 22, step: -1, startAs: 900000);

      final estimate = estimator.estimate!;
      expect(estimate.ampereHours, closeTo(150, 1e-9));
      expect(estimate.lowSocPercent, 48);
      expect(estimate.highSocPercent, 70);
      expect(estimate.at, after(22 * 60));
    });

    test('gives nothing while the state of charge moved less than the '
        'minimum span', () {
      final estimator = CapacityEstimator();
      feed(estimator, fromSoc: 30, minutes: 19, step: 1);

      expect(estimator.estimate, isNull);
    });

    test('places a state of charge sample on the counter by interpolating '
        'between the net charge samples around it', () {
      final estimator = CapacityEstimator()
        ..addNetCharge(100000, t0)
        ..addInternalSoc(30, after(15))
        ..addNetCharge(101000, after(30))
        ..addNetCharge(100500 + 20 * asPerPoint, after(60))
        ..addInternalSoc(50, after(60))
        ..addNetCharge(100500 + 20 * asPerPoint, after(90));

      expect(estimator.estimate!.ampereHours, closeTo(150, 1e-9));
    });

    test('leaves out a state of charge sample without a net charge sample '
        'close enough on both sides', () {
      final estimator = CapacityEstimator()
        ..addNetCharge(100000, t0)
        ..addInternalSoc(10, after(50))
        ..addNetCharge(100000, after(100));
      feed(estimator, fromSoc: 30, minutes: 20, step: 1, startAt: 130);

      expect(estimator.estimate!.lowSocPercent, 30);
      expect(estimator.estimate!.ampereHours, closeTo(150, 1e-9));
    });

    test('starts over when the counter resets', () {
      final estimator = CapacityEstimator();
      feed(estimator, fromSoc: 30, minutes: 25, step: 1);

      estimator.addNetCharge(10, after(26 * 60));

      expect(estimator.estimate, isNull);
    });

    test('starts over when the counter paused for longer than it is '
        'trusted to have run on', () {
      final estimator = CapacityEstimator();
      feed(estimator, fromSoc: 30, minutes: 25, step: 1);

      final lastAt = after(25 * 60 + 30);
      estimator.addNetCharge(235000, lastAt.add(capacityMaxCounterGap));
      expect(estimator.estimate, isNotNull);

      estimator.addNetCharge(
        235000,
        lastAt.add(capacityMaxCounterGap * 2 + const Duration(seconds: 1)),
      );
      expect(estimator.estimate, isNull);
    });
  });

  group('VehicleDataStore', () {
    test('net charge and internal state of charge samples give the '
        'capacity, which clear forgets', () {
      final store = VehicleDataStore();
      void holdMinute(int i) => store
        ..hold(
          VehicleSignalIds.netCharge,
          netCharge(100000 + i * 5400),
          after(i * 60),
        )
        ..hold(
          VehicleSignalIds.internalSoc,
          u16s([(30 + i) * 20]),
          after(i * 60),
        );
      for (var i = 0; i < 20; i++) {
        holdMinute(i);
      }
      expect(store.snapshot({}).capacity, isNull);

      holdMinute(20);

      final capacity = store.snapshot({}).capacity!;
      expect(capacity.ampereHours, closeTo(150, 1e-9));
      expect(capacity.lowSocPercent, 30);
      expect(capacity.highSocPercent, 50);

      store.clear();
      expect(store.snapshot({}).capacity, isNull);
    });

    test('holds the newest sample per signal, however old', () {
      final store = VehicleDataStore()
        ..hold(VehicleSignalIds.speed, Uint8List.fromList([50]), after(10))
        ..hold(VehicleSignalIds.speed, Uint8List.fromList([60]), after(5))
        ..hold(VehicleSignalIds.speed, Uint8List.fromList([70]), after(10));

      final sample = store.snapshot({}).samples[VehicleSignalIds.speed]!;
      expect(sample.payload, [50]);
      expect(sample.receivedAt, after(10));
    });

    test('a new net charge sample yields the current from the one before', () {
      final store = VehicleDataStore()
        ..hold(VehicleSignalIds.netCharge, netCharge(1000), t0);
      expect(store.snapshot({}).hvCurrent, isNull);

      store.hold(VehicleSignalIds.netCharge, netCharge(2200), after(10));
      expect(store.snapshot({}).hvCurrent, (amperes: 120.0, at: after(10)));

      // The same sample again changes nothing.
      store.hold(VehicleSignalIds.netCharge, netCharge(9999), after(10));
      expect(store.snapshot({}).hvCurrent, (amperes: 120.0, at: after(10)));
    });

    test('a gap or a counter reset keeps the previous current', () {
      final store = VehicleDataStore()
        ..hold(VehicleSignalIds.netCharge, netCharge(0), t0)
        ..hold(VehicleSignalIds.netCharge, netCharge(1000), after(10))
        ..hold(VehicleSignalIds.netCharge, netCharge(2000), after(100))
        ..hold(VehicleSignalIds.netCharge, netCharge(5), after(110));

      expect(store.snapshot({}).hvCurrent, (amperes: 100.0, at: after(10)));
      // The reset sample itself is held as the base for the next pair.
      store.hold(VehicleSignalIds.netCharge, netCharge(105), after(120));
      expect(store.snapshot({}).hvCurrent, (amperes: 10.0, at: after(120)));
    });

    test('clear forgets samples and current', () {
      final store = VehicleDataStore()
        ..hold(VehicleSignalIds.netCharge, netCharge(0), t0)
        ..hold(VehicleSignalIds.netCharge, netCharge(1000), after(10))
        ..clear();

      final snapshot = store.snapshot({});
      expect(snapshot.samples, isEmpty);
      expect(snapshot.hvCurrent, isNull);
    });

    test('the snapshot is a copy', () {
      final store = VehicleDataStore();
      final before = store.snapshot({});
      store.hold(VehicleSignalIds.speed, Uint8List.fromList([1]), t0);

      expect(before.samples, isEmpty);
      expect(
        () => store.snapshot({}).samples.remove(VehicleSignalIds.speed),
        throwsUnsupportedError,
      );
    });
  });

  group('buildVehicleData', () {
    VehicleDataSnapshot snapshotOf(
      Map<String, Uint8List> payloads, {
      DateTime? receivedAt,
      Map<String, Duration> intervals = const {},
      ({double amperes, DateTime at})? hvCurrent,
    }) => VehicleDataSnapshot(
      samples: {
        for (final MapEntry(:key, :value) in payloads.entries)
          key: VehicleDataSample(value, receivedAt ?? t0),
      },
      hvCurrent: hvCurrent,
      plannedIntervals: intervals,
    );

    List<VehicleDataGroup> build(
      VehicleDataSnapshot snapshot, {
      LiveVehicleInfo info = LiveVehicleInfo.empty,
      DateTime? now,
    }) => buildVehicleData(info: info, snapshot: snapshot, now: now ?? t0);

    VehicleDataRow row(
      List<VehicleDataGroup> groups,
      String group,
      String label,
    ) => groups
        .singleWhere((g) => g.title == group)
        .rows
        .singleWhere((r) => r.label == label);

    test('the measured capacity is unread until the recording has one', () {
      final measured = row(
        build(VehicleDataSnapshot.empty),
        'HV battery',
        'Measured capacity',
      );

      expect(measured.valueText, isNull);
      expect(measured.receivedAt, isNull);
    });

    test('the measured capacity names the span it was measured over and '
        'never goes stale', () {
      final measured = row(
        build(
          VehicleDataSnapshot(
            capacity: CapacityEstimate(
              ampereHours: 149.96,
              lowSocPercent: 30.05,
              highSocPercent: 52.5,
              at: t0,
            ),
          ),
          now: after(86400),
        ),
        'HV battery',
        'Measured capacity',
      );

      expect(measured.valueText, '150.0 Ah');
      expect(
        measured.source,
        'derived from BMS 0588 and 271D between 30.1 and 52.5 % internal',
      );
      expect(measured.receivedAt, t0);
      expect(measured.stale, isFalse);
      expect(measured.confidence, VehicleDataConfidence.plausible);
    });

    test('groups come in the page order', () {
      final groups = build(VehicleDataSnapshot.empty);

      expect(
        [for (final g in groups) g.title],
        ['Drive', 'HV battery', 'Charging', '12 V battery', 'Tyres'],
      );
      expect(
        [for (final r in groups[0].rows) r.label],
        [
          'Speed',
          'Odometer',
          'HV current',
          'HV power',
          'Outside temp.',
          'Rear motor speed',
          'Rear motor torque (raw)',
          'Distance, front motor',
        ],
      );
      expect(groups[3].rows, hasLength(4));
      expect(groups[4].rows, hasLength(8));
    });

    test('the rows the page singles out carry their id, read or not', () {
      for (final groups in [
        build(VehicleDataSnapshot.empty),
        build(
          snapshotOf({
            VehicleSignalIds.moduleVoltages: u16s(List.filled(12, 3700)),
          }),
        ),
      ]) {
        final ids = {
          for (final g in groups)
            for (final r in g.rows)
              if (r.id != null) r.id!: '${g.title}/${r.label}',
        };
        expect(ids, {
          VehicleDataRowId.stateOfCharge: 'HV battery/State of charge',
          VehicleDataRowId.hvPower: 'Drive/HV power',
          VehicleDataRowId.batteryTemperature: 'HV battery/Battery temp.',
          VehicleDataRowId.range: 'HV battery/Range',
          VehicleDataRowId.moduleVoltages: 'HV battery/Module voltages',
        });
      }
    });

    test('rows not read yet have no value, time or stale flag', () {
      final groups = build(VehicleDataSnapshot.empty);

      for (final group in groups) {
        for (final r in group.rows) {
          expect(r.valueText, isNull, reason: r.label);
          expect(r.receivedAt, isNull, reason: r.label);
          expect(r.stale, isFalse, reason: r.label);
          expect(r.source, isNotEmpty, reason: r.label);
        }
      }
    });

    test('a payload too short to decode leaves its row unread', () {
      final groups = build(
        snapshotOf({
          VehicleSignalIds.energy: Uint8List.fromList([0x27]),
        }),
      );

      expect(row(groups, 'HV battery', 'Energy content').valueText, isNull);
    });

    test('formats the drive values', () {
      final groups = build(
        snapshotOf({
          VehicleSignalIds.speed: Uint8List.fromList([42]),
          // 123456 tenths of a km.
          VehicleSignalIds.odometer: u32(123456),
          // 61 - 40 degrees.
          VehicleSignalIds.outsideTemp: Uint8List.fromList([61]),
        }),
      );

      expect(row(groups, 'Drive', 'Speed').valueText, '42 km/h');
      expect(row(groups, 'Drive', 'Odometer').valueText, '12345.6 km');
      final outside = row(groups, 'Drive', 'Outside temp.');
      expect(outside.valueText, '21 °C');
      expect(outside.confidence, VehicleDataConfidence.verified);
      expect(outside.source, contains('0.5 K'));
      expect(row(groups, 'Drive', 'Speed').receivedAt, t0);
    });

    test('derives HV current and power from the held values', () {
      final groups = build(
        snapshotOf(
          {
            // 392.2 V total.
            VehicleSignalIds.packVoltages: u16s([1962, 1960, 3922, 0]),
          },
          hvCurrent: (amperes: 120.0, at: after(10)),
        ),
      );

      final current = row(groups, 'Drive', 'HV current');
      expect(current.valueText, '+120.0 A');
      expect(current.receivedAt, after(10));
      expect(current.confidence, VehicleDataConfidence.plausible);
      // 120 A * 392.2 V = 47.064 kW.
      expect(row(groups, 'Drive', 'HV power').valueText, '+47.1 kW');
    });

    test('a discharge shows a minus sign, and a zero current none', () {
      final discharging = build(
        snapshotOf(
          {
            VehicleSignalIds.packVoltages: u16s([1962, 1960, 3922, 0]),
          },
          hvCurrent: (amperes: -50.0, at: t0),
        ),
      );
      expect(row(discharging, 'Drive', 'HV current').valueText, '-50.0 A');
      // -50 A * 392.2 V = -19.61 kW.
      expect(row(discharging, 'Drive', 'HV power').valueText, '-19.6 kW');

      final idle = build(
        snapshotOf(const {}, hvCurrent: (amperes: -0.01, at: t0)),
      );
      expect(row(idle, 'Drive', 'HV current').valueText, '0.0 A');
    });

    test('HV power needs a pack voltage as well as a current', () {
      final groups = build(
        snapshotOf(const {}, hvCurrent: (amperes: 12.0, at: t0)),
      );

      expect(row(groups, 'Drive', 'HV current').valueText, '+12.0 A');
      expect(row(groups, 'Drive', 'HV power').valueText, isNull);
    });

    test('formats the HV battery values', () {
      final groups = build(
        snapshotOf({
          // 1590 * 0.050287 - 20.635 = 59.32, shown rounded up.
          VehicleSignalIds.soc0319: u16s([1590]),
          // 1168 * 0.05 = 58.4.
          VehicleSignalIds.internalSoc: u16s([1168]),
          // 10060 * 4 Wh and 9500 * 4 Wh.
          VehicleSignalIds.energy: u16s([10060]),
          VehicleSignalIds.usableCapacity: u16s([9500]),
          VehicleSignalIds.range: u16s([300]),
          // (25 + 40) * 8.
          VehicleSignalIds.batteryTemp: u16s([520]),
          VehicleSignalIds.moduleTempMin: Uint8List.fromList([118]),
          VehicleSignalIds.moduleTempMax: Uint8List.fromList([124]),
          VehicleSignalIds.tempPairA: Uint8List.fromList([61, 58]),
          VehicleSignalIds.packVoltages: u16s([1962, 1960, 3922, 0]),
          VehicleSignalIds.cellVoltageMin: u16s([2712]),
          VehicleSignalIds.cellVoltageMax: u16s([2730]),
          VehicleSignalIds.cellSocMin: Uint8List.fromList([56]),
          VehicleSignalIds.cellSocMax: Uint8List.fromList([58]),
        }),
      );
      String? text(String label) => row(groups, 'HV battery', label).valueText;

      expect(text('State of charge'), '60 %');
      expect(text('Internal state of charge'), '58.4 %');
      expect(text('Energy content'), '40.24 kWh');
      expect(text('Usable capacity'), '38.0 kWh');
      expect(text('Range'), '300 km');
      expect(text('Battery temp.'), '25.0 °C');
      expect(text('Module temp. min'), '18 °C');
      expect(text('Module temp. max'), '24 °C');
      expect(text('Temp. pair A'), '21 / 18 °C');
      expect(text('Temp. pair B'), isNull);
      expect(text('Pack voltage'), '392.2 V');
      expect(text('Half-pack A voltage'), '196.2 V');
      expect(text('Half-pack B voltage'), '196.0 V');
      expect(text('Cell voltage min'), '3.712 V');
      expect(text('Cell voltage max'), '3.730 V');
      expect(text('Cell state of charge min'), '56 %');
      expect(text('Cell state of charge max'), '58 %');
      expect(
        row(groups, 'HV battery', 'Internal state of charge').confidence,
        VehicleDataConfidence.candidate,
      );
      expect(
        row(groups, 'HV battery', 'Energy content').confidence,
        VehicleDataConfidence.verified,
      );
    });

    test('module voltages give min, max and spread plus the series', () {
      final raw = [for (var i = 0; i < 12; i++) 27700 + i * 10];
      final groups = build(
        snapshotOf({VehicleSignalIds.moduleVoltages: u16s(raw)}),
      );

      final modules = row(groups, 'HV battery', 'Module voltages');
      // 27700 * 0.002 = 55.4 V, 27810 * 0.002 = 55.62 V.
      expect(modules.valueText, 'min 55.400 V, max 55.620 V, spread 220 mV');
      expect(modules.series, hasLength(12));
      expect(modules.series!.first, closeTo(55.4, 1e-9));
      expect(modules.series!.last, closeTo(55.62, 1e-9));
      expect(row(groups, 'HV battery', 'Pack voltage').series, isNull);
    });

    test('formats the charging values', () {
      final groups = build(
        snapshotOf({
          // (620 - 500) / 10 = 12.0 kW.
          VehicleSignalIds.chargePower: u16s([620]),
          VehicleSignalIds.chargeOut: u32(7200),
          VehicleSignalIds.chargeIn: u32(18000),
          VehicleSignalIds.netCharge: netCharge(-1800),
        }),
      );
      String? text(String label) => row(groups, 'Charging', label).valueText;

      expect(text('Charging power (now)'), '12.0 kW');
      expect(text('Charge taken out (cycle)'), '2.0 Ah');
      expect(text('Charge put in (cycle)'), '5.0 Ah');
      expect(text('Net charge (cycle)'), '-0.5 Ah');
      expect(text('Max. charging power (predicted)'), isNull);

      final positive = build(
        snapshotOf({VehicleSignalIds.netCharge: netCharge(3600)}),
      );
      expect(
        row(positive, 'Charging', 'Net charge (cycle)').valueText,
        '+1.0 Ah',
      );
    });

    group('predicted maximum charging power', () {
      // 40 kWh in 25 Wh steps, and 25 degC in 1/8 K steps from -40.
      final energy = u16s([0, 1600]);
      final temp = u16s([520]);
      const label = 'Max. charging power (predicted)';

      test('uses the 06C7 fit while it is valid', () {
        final groups = build(
          snapshotOf({
            VehicleSignalIds.chargePowerMaxRaw: u16s([300]),
            VehicleSignalIds.gatewayEnergy: energy,
            VehicleSignalIds.batteryTemp: temp,
          }),
        );

        final r = row(groups, 'Charging', label);
        // 300 * 0.2115 - 11.9 = 51.55.
        expect(r.valueText, '52 kW');
        expect(r.source, contains('06C7'));
        expect(r.confidence, VehicleDataConfidence.estimate);
      });

      test('falls back to the energy and temperature model', () {
        final groups = build(
          snapshotOf({
            VehicleSignalIds.chargePowerMaxRaw: u16s([481]),
            VehicleSignalIds.gatewayEnergy: energy,
            VehicleSignalIds.batteryTemp: temp,
          }),
        );

        final r = row(groups, 'Charging', label);
        // See estimateChargePowerMaxKwFromEnergy: 134.77 kW.
        expect(r.valueText, '135 kW');
        expect(r.source, contains('2AB8'));
        expect(r.source, contains('1E10'));
      });

      test('is as old as its oldest input and stale if one is', () {
        final snapshot = VehicleDataSnapshot(
          samples: {
            VehicleSignalIds.gatewayEnergy: VehicleDataSample(
              energy,
              after(60),
            ),
            VehicleSignalIds.batteryTemp: VehicleDataSample(temp, after(10)),
          },
          plannedIntervals: const {
            VehicleSignalIds.gatewayEnergy: Duration(seconds: 15),
            VehicleSignalIds.batteryTemp: Duration(seconds: 30),
          },
        );

        final fresh = row(build(snapshot, now: after(70)), 'Charging', label);
        expect(fresh.receivedAt, after(10));
        expect(fresh.stale, isFalse);
        // 85 s after the temperature, 2.5 * 30 s = 75 s.
        expect(
          row(build(snapshot, now: after(86)), 'Charging', label).stale,
          isTrue,
        );
      });
    });

    test('stale means older than 2.5 planned intervals', () {
      final snapshot = snapshotOf(
        {
          VehicleSignalIds.chargePower: u16s([620]),
          VehicleSignalIds.range: u16s([300]),
        },
        intervals: const {
          VehicleSignalIds.chargePower: Duration(seconds: 10),
          VehicleSignalIds.range: Duration(seconds: 60),
        },
      );

      bool stale(int seconds, String label, String group) =>
          row(build(snapshot, now: after(seconds)), group, label).stale;

      expect(stale(25, 'Charging power (now)', 'Charging'), isFalse);
      expect(stale(26, 'Charging power (now)', 'Charging'), isTrue);
      expect(stale(26, 'Range', 'HV battery'), isFalse);
      expect(stale(150, 'Range', 'HV battery'), isFalse);
      expect(stale(151, 'Range', 'HV battery'), isTrue);
      // The value stays, however old.
      expect(
        row(build(snapshot, now: after(9999)), 'HV battery', 'Range').valueText,
        '300 km',
      );
    });

    test('a signal without a planned interval is never stale', () {
      final groups = build(
        snapshotOf({
          VehicleSignalIds.range: u16s([300]),
        }),
        now: after(99999),
      );

      expect(row(groups, 'HV battery', 'Range').stale, isFalse);
    });

    test('the HV current is stale by the net charge interval', () {
      final snapshot = snapshotOf(
        const {},
        hvCurrent: (amperes: 1.0, at: t0),
        intervals: const {VehicleSignalIds.netCharge: Duration(seconds: 10)},
      );

      expect(
        row(build(snapshot, now: after(25)), 'Drive', 'HV current').stale,
        isFalse,
      );
      expect(
        row(build(snapshot, now: after(26)), 'Drive', 'HV current').stale,
        isTrue,
      );
    });

    test('the HV power is as old as its older input and stale if either '
        'is', () {
      VehicleDataRow power({
        required int currentAt,
        required int voltageAt,
        required int now,
      }) => row(
        build(
          VehicleDataSnapshot(
            samples: {
              VehicleSignalIds.packVoltages: VehicleDataSample(
                u16s([1962, 1960, 3922, 0]),
                after(voltageAt),
              ),
            },
            hvCurrent: (amperes: 120.0, at: after(currentAt)),
            plannedIntervals: const {
              VehicleSignalIds.netCharge: Duration(seconds: 30),
              VehicleSignalIds.packVoltages: Duration(seconds: 10),
            },
          ),
          now: after(now),
        ),
        'Drive',
        'HV power',
      );

      // The voltage goes stale 25 s after it was read, the current 75 s.
      final fresh = power(voltageAt: 0, currentAt: 20, now: 25);
      expect(fresh.valueText, '+47.1 kW');
      expect(fresh.receivedAt, t0);
      expect(fresh.stale, isFalse);

      final oldVoltage = power(voltageAt: 0, currentAt: 20, now: 26);
      expect(oldVoltage.valueText, '+47.1 kW');
      expect(oldVoltage.receivedAt, t0);
      expect(oldVoltage.stale, isTrue);

      final oldCurrent = power(voltageAt: 70, currentAt: 0, now: 76);
      expect(oldCurrent.receivedAt, t0);
      expect(oldCurrent.stale, isTrue);
      expect(power(voltageAt: 70, currentAt: 0, now: 75).stale, isFalse);
    });

    test('motor and charger rows decode their DIDs', () {
      final groups = build(
        snapshotOf({
          VehicleSignalIds.rearMotorRpm: u16s([8395]),
          VehicleSignalIds.rearMotorTorque: u16s([0xFF38]),
          // 1234567 hundredths of a km.
          VehicleSignalIds.frontMotorDistance: u32(1234567),
          // Byte 1 is 149 tenths of a volt.
          VehicleSignalIds.hcp1Voltage: Uint8List.fromList([0, 149]),
        }),
      );

      final rpm = row(groups, 'Drive', 'Rear motor speed');
      expect(rpm.valueText, '8395 rpm');
      expect(rpm.confidence, VehicleDataConfidence.candidate);
      final torque = row(groups, 'Drive', 'Rear motor torque (raw)');
      expect(torque.valueText, '-200');
      expect(torque.confidence, VehicleDataConfidence.candidate);
      final distance = row(groups, 'Drive', 'Distance, front motor');
      expect(distance.valueText, '12345.67 km');
      expect(distance.confidence, VehicleDataConfidence.plausible);
      final hcp1 = row(groups, '12 V battery', 'Voltage, HCP1');
      expect(hcp1.valueText, '14.9 V');
      expect(hcp1.confidence, VehicleDataConfidence.candidate);
    });

    test('motor and charger rows are unread before their first sample', () {
      final groups = build(VehicleDataSnapshot.empty);

      expect(row(groups, 'Drive', 'Rear motor speed').valueText, isNull);
      expect(row(groups, '12 V battery', 'Voltage, HCP1').valueText, isNull);
    });

    test('12 V rows come from the held reading and stale by its interval', () {
      const reading = Battery12vReading(
        voltageV: 12.65,
        currentA: -0.2,
        socPercent: 85,
      );
      final info = LiveVehicleInfo(battery12v: (reading: reading, at: t0));
      const intervals = {VehicleSignalIds.battery12v: Duration(minutes: 1)};
      final snapshot = snapshotOf(const {}, intervals: intervals);

      final groups = build(snapshot, info: info, now: after(100));
      expect(row(groups, '12 V battery', 'Voltage').valueText, '12.65 V');
      expect(row(groups, '12 V battery', 'Current').valueText, '-0.20 A');
      expect(row(groups, '12 V battery', 'State of charge').valueText, '85 %');
      expect(row(groups, '12 V battery', 'Voltage').receivedAt, t0);
      expect(row(groups, '12 V battery', 'Voltage').stale, isFalse);
      expect(
        row(
          build(snapshot, info: info, now: after(151)),
          '12 V battery',
          'Voltage',
        ).stale,
        isTrue,
      );
    });

    test('tyres show the cut pressure and are never stale', () {
      final info = LiveVehicleInfo(
        tyreValues: {
          // 92 / 40 = 2.3 bar, 2.35 bar is cut to 2.3.
          ReadingQuantity.tyrePressureFl: (value: 92 / 40, at: t0),
          ReadingQuantity.tyrePressureFr: (value: 2.35, at: t0),
          ReadingQuantity.tyreTempFl: (value: 23, at: t0),
        },
      );

      final groups = build(
        VehicleDataSnapshot.empty,
        info: info,
        now: after(100000),
      );

      expect(row(groups, 'Tyres', 'Pressure front left').valueText, '2.3 bar');
      expect(row(groups, 'Tyres', 'Pressure front right').valueText, '2.3 bar');
      expect(row(groups, 'Tyres', 'Temp. front left').valueText, '23 °C');
      expect(row(groups, 'Tyres', 'Temp. front left').stale, isFalse);
      expect(row(groups, 'Tyres', 'Pressure rear left').valueText, isNull);
    });
  });
}
