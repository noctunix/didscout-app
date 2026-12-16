import 'dart:typed_data';

import 'package:didscout_app/capture/readings.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('decodeSpeedKmh', () {
    test('byte 0 is km/h', () {
      expect(decodeSpeedKmh(Uint8List.fromList([42])), 42);
    });

    test('empty payload is null', () {
      expect(decodeSpeedKmh(Uint8List.fromList([])), isNull);
    });
  });

  group('decodeOdometerKm', () {
    test('uint32 big-endian, tenths of a km', () {
      // 123456 (0x0001E240) tenths of a km -> 12345.6 km.
      expect(
        decodeOdometerKm(Uint8List.fromList([0x00, 0x01, 0xE2, 0x40])),
        12345.6,
      );
    });

    test('too short is null', () {
      expect(decodeOdometerKm(Uint8List.fromList([0x00, 0x01, 0xE2])), isNull);
    });
  });

  group('decodeOutsideTempC', () {
    test('byte 0 minus the 40 degC UDS offset', () {
      expect(decodeOutsideTempC(Uint8List.fromList([60])), 20);
      expect(decodeOutsideTempC(Uint8List.fromList([30])), -10);
    });
  });

  group('decodeRangeKm', () {
    test('first uint16 big-endian, km', () {
      expect(decodeRangeKm(Uint8List.fromList([0x01, 0x2C, 0xFF])), 300);
    });

    test('too short is null', () {
      expect(decodeRangeKm(Uint8List.fromList([0x01])), isNull);
    });
  });

  group('decodeStoredEnergyWh', () {
    test('uint16 big-endian at offset 2, times 25 Wh', () {
      // offset 2..3 = 0x00C8 = 200 -> 200 * 25 = 5000 Wh.
      expect(
        decodeStoredEnergyWh(Uint8List.fromList([0, 0, 0x00, 0xC8])),
        5000,
      );
    });

    test('too short is null', () {
      expect(decodeStoredEnergyWh(Uint8List.fromList([0, 0, 0])), isNull);
    });
  });

  group('decodeTyreReading', () {
    Uint8List payload({int wheel = 0x21, int pressure = 98, int temp = 63}) =>
        Uint8List.fromList([0x01, 0x02, 0x03, 0x04, wheel, pressure, temp]);

    test('reads pressure in 1/40 bar and temperature with a 40 °C offset', () {
      final reading = decodeTyreReading(payload())!;
      expect(reading.pressureBar, 2.45);
      expect(reading.tempC, 23);
    });

    test('takes the wheel from the wheel id byte', () {
      final wheels = [
        for (final id in [0x20, 0x21, 0x22, 0x23])
          decodeTyreReading(payload(wheel: id))!,
      ];
      expect(
        [for (final w in wheels) w.pressure],
        [
          ReadingQuantity.tyrePressureFl,
          ReadingQuantity.tyrePressureFr,
          ReadingQuantity.tyrePressureRl,
          ReadingQuantity.tyrePressureRr,
        ],
      );
      expect(
        [for (final w in wheels) w.temp],
        [
          ReadingQuantity.tyreTempFl,
          ReadingQuantity.tyreTempFr,
          ReadingQuantity.tyreTempRl,
          ReadingQuantity.tyreTempRr,
        ],
      );
    });

    test('treats a 0xFF pressure byte as no value', () {
      expect(decodeTyreReading(payload(pressure: 0xFF, temp: 0xA7)), isNull);
    });

    test('rejects a payload that names no known wheel', () {
      expect(decodeTyreReading(payload(wheel: 0x24)), isNull);
    });

    test('rejects a payload that is too short', () {
      expect(
        decodeTyreReading(Uint8List.fromList([1, 2, 3, 4, 0x21, 98])),
        isNull,
      );
    });
  });

  group('displayTyrePressureBar', () {
    test('cuts to 0.1 bar instead of rounding', () {
      expect(displayTyrePressureBar(102 / 40), 2.5);
      expect(displayTyrePressureBar(103 / 40), 2.5);
      expect(displayTyrePressureBar(94 / 40), 2.3);
    });

    test('keeps exact tenths that floating point stores just below', () {
      expect(displayTyrePressureBar(92 / 40), 2.3);
      expect(displayTyrePressureBar(96 / 40), 2.4);
    });
  });

  group('decodeBatteryTempC', () {
    test('uint16 big-endian, 1/8 degC, minus 40 degC', () {
      // 0x0204 = 516 -> 516 / 8 - 40 = 24.5 degC.
      expect(decodeBatteryTempC(Uint8List.fromList([0x02, 0x04])), 24.5);
      // 0x0140 = 320 -> 0 degC; 0x00A0 = 160 -> -20 degC.
      expect(decodeBatteryTempC(Uint8List.fromList([0x01, 0x40])), 0);
      expect(decodeBatteryTempC(Uint8List.fromList([0x00, 0xA0])), -20);
    });

    test('too short is null', () {
      expect(decodeBatteryTempC(Uint8List.fromList([0x02])), isNull);
    });
  });

  group('decodeChargePowerKw', () {
    test('first uint16 big-endian, 0.1 kW, minus 50 kW', () {
      // 0x0CCB = 3275 -> (3275 - 500) / 10 = 277.5 kW.
      expect(
        decodeChargePowerKw(Uint8List.fromList([0x0C, 0xCB, 0x03, 0x8B])),
        277.5,
      );
      // 0x01F4 = 500 is what it reads while not charging.
      expect(decodeChargePowerKw(Uint8List.fromList([0x01, 0xF4])), 0);
    });

    test('too short is null', () {
      expect(decodeChargePowerKw(Uint8List.fromList([0x0C])), isNull);
    });
  });

  group('estimateSocPercent', () {
    // Energy, battery temperature and the display value of real readings.
    test('with battery temp., matches the display', () {
      // 63125 Wh at 47.6 degC, display 72 %.
      expect(estimateSocPercent(63125, batteryTempC: 47.6), 72);
      // 46400 Wh at 19.6 degC, display 57 %.
      expect(estimateSocPercent(46400, batteryTempC: 19.6), 57);
      // 20321 Wh at 20.4 degC, display 28 %.
      expect(estimateSocPercent(20321, batteryTempC: 20.4), 28);
    });

    test('the same energy reads higher with a cold battery only', () {
      // 37310 * 0.00109961 + 2.7449 = 43.772; below 30 degC plus
      // 0.290149 per K: 21 K -> 49.865.
      expect(estimateSocPercent(37310, batteryTempC: 40), 44);
      expect(estimateSocPercent(37310, batteryTempC: 30), 44);
      expect(estimateSocPercent(37310, batteryTempC: 9), 50);
    });

    test('without battery temp., uses the energy-only fit', () {
      // 61075 * 0.00109691 + 4.0087 = 71.002
      expect(estimateSocPercent(61075), 71);
    });

    test('is clamped to 100 %', () {
      expect(estimateSocPercent(200000), 100);
      expect(estimateSocPercent(200000, batteryTempC: 20), 100);
    });

    test('is what LiveVehicleInfo reports, and null without energy', () {
      const info = LiveVehicleInfo(storedEnergyWh: 37310);
      expect(info.socEstimatePercent(), 45);
      expect(info.socEstimatePercent(batteryTempC: 9), 50);
      expect(LiveVehicleInfo.empty.socEstimatePercent(), isNull);
      expect(
        LiveVehicleInfo.empty.socEstimatePercent(batteryTempC: 13),
        isNull,
      );
    });
  });

  group('decodeBattery12v', () {
    test('voltage, signed current and state of charge', () {
      // 0x2B43 = 11075 mV + 4 V; 0x00000391 = +913 mA; 0x5F = 95 %.
      final charging = decodeBattery12v(
        Uint8List.fromList([0x2B, 0x43, 0x00, 0x00, 0x03, 0x91, 0x00, 0x5F]),
      )!;
      expect(charging.voltageV, closeTo(15.075, 1e-9));
      expect(charging.currentA, closeTo(0.913, 1e-9));
      expect(charging.socPercent, 95);
      expect(charging.flow, Battery12vFlow.charging);

      // 0x239F = 9119 mV + 4 V; 0xFFFFFF2D = -211 mA.
      final discharging = decodeBattery12v(
        Uint8List.fromList([0x23, 0x9F, 0xFF, 0xFF, 0xFF, 0x2D, 0x00, 0x5F]),
      )!;
      expect(discharging.voltageV, closeTo(13.119, 1e-9));
      expect(discharging.currentA, closeTo(-0.211, 1e-9));
      expect(discharging.flow, Battery12vFlow.discharging);
    });

    test('too short is null', () {
      expect(
        decodeBattery12v(
          Uint8List.fromList([0x2B, 0x43, 0x00, 0x00, 0x03, 0x91, 0x00]),
        ),
        isNull,
      );
      expect(decodeBattery12v(Uint8List(0)), isNull);
    });

    test('a state of charge above 100 % is null', () {
      expect(
        decodeBattery12v(
          Uint8List.fromList([0x2B, 0x43, 0x00, 0x00, 0x03, 0x91, 0x00, 0x65]),
        ),
        isNull,
      );
    });
  });

  group('Battery12vReading.flow', () {
    Battery12vFlow flow(double currentA) => Battery12vReading(
      voltageV: 12.6,
      currentA: currentA,
      socPercent: 80,
    ).flow;

    test('within plus/minus 0.2 A is resting', () {
      expect(flow(0.2), Battery12vFlow.resting);
      expect(flow(0), Battery12vFlow.resting);
      expect(flow(-0.2), Battery12vFlow.resting);
      expect(flow(0.201), Battery12vFlow.charging);
      expect(flow(-0.201), Battery12vFlow.discharging);
    });
  });

  group('battery12vHealth', () {
    Battery12vHealth health(double voltageV, double currentA) =>
        battery12vHealth(
          Battery12vReading(
            voltageV: voltageV,
            currentA: currentA,
            socPercent: 80,
          ),
        );

    test('above 15.5 V is poor in any state', () {
      expect(health(15.5, 1), Battery12vHealth.good);
      expect(health(15.501, 1), Battery12vHealth.poor);
      expect(health(15.6, 0), Battery12vHealth.poor);
    });

    test('while charging, good from 13.2 V, fair below', () {
      expect(health(13.2, 0.913), Battery12vHealth.good);
      expect(health(13.199, 0.913), Battery12vHealth.fair);
      expect(health(12.0, 0.913), Battery12vHealth.fair);
    });

    test('resting or discharging: good from 12.4 V, fair from 12.0 V', () {
      for (final current in [0.2, 0.0, -0.211]) {
        expect(health(13.0, current), Battery12vHealth.good);
        expect(health(12.4, current), Battery12vHealth.good);
        expect(health(12.399, current), Battery12vHealth.fair);
        expect(health(12.0, current), Battery12vHealth.fair);
        expect(health(11.999, current), Battery12vHealth.poor);
      }
    });
  });

  group('estimateChargePowerMaxKw', () {
    test('uint16 at byte 0, times 0.2115 minus 11.9, rounded', () {
      // 300 (0x012C) * 0.2115 - 11.9 = 51.55.
      expect(estimateChargePowerMaxKw(Uint8List.fromList([0x01, 0x2C])), 52);
      // Trailing bytes are ignored.
      expect(
        estimateChargePowerMaxKw(Uint8List.fromList([0x01, 0x2C, 0xFF, 0xFF])),
        52,
      );
    });

    test('is valid up to a raw value of 480 only', () {
      // 480 (0x01E0) * 0.2115 - 11.9 = 89.62.
      expect(estimateChargePowerMaxKw(Uint8List.fromList([0x01, 0xE0])), 90);
      expect(
        estimateChargePowerMaxKw(Uint8List.fromList([0x01, 0xE1])),
        isNull,
      );
      expect(
        estimateChargePowerMaxKw(Uint8List.fromList([0xFF, 0xFF])),
        isNull,
      );
    });

    test('is clamped to 0 kW', () {
      // 0 -> -11.9; 50 (0x32) -> -1.325; 60 (0x3C) -> 0.79.
      expect(estimateChargePowerMaxKw(Uint8List.fromList([0x00, 0x00])), 0);
      expect(estimateChargePowerMaxKw(Uint8List.fromList([0x00, 0x32])), 0);
      expect(estimateChargePowerMaxKw(Uint8List.fromList([0x00, 0x3C])), 1);
    });

    test('too short is null', () {
      expect(estimateChargePowerMaxKw(Uint8List.fromList([0x01])), isNull);
      expect(estimateChargePowerMaxKw(Uint8List(0)), isNull);
    });
  });

  group('estimateChargePowerMaxKwFromEnergy', () {
    test('evaluates the fit and rounds to whole kW', () {
      // E = 40 kWh, T = 25 degC:
      // 71.087 - 52.6212 + 187.85825 - 89.3345 + 11.766272 + 6.01735
      // = 134.773172.
      expect(estimateChargePowerMaxKwFromEnergy(40000, 25), 135);
      // E = 82 kWh, T = 2 degC: 13.077.
      expect(estimateChargePowerMaxKwFromEnergy(82000, 2), 13);
    });

    test('is clamped to 270 kW', () {
      // E = 5 kWh, T = 45 degC: 402.23.
      expect(estimateChargePowerMaxKwFromEnergy(5000, 45), 270);
    });

    test('is fitted for 5-82 kWh and 2-45 degC only', () {
      expect(estimateChargePowerMaxKwFromEnergy(5000, 25), isNotNull);
      expect(estimateChargePowerMaxKwFromEnergy(4999, 25), isNull);
      expect(estimateChargePowerMaxKwFromEnergy(82000, 25), isNotNull);
      expect(estimateChargePowerMaxKwFromEnergy(82001, 25), isNull);
      expect(estimateChargePowerMaxKwFromEnergy(40000, 2), isNotNull);
      expect(estimateChargePowerMaxKwFromEnergy(40000, 1.99), isNull);
      expect(estimateChargePowerMaxKwFromEnergy(40000, 45), isNotNull);
      expect(estimateChargePowerMaxKwFromEnergy(40000, 45.01), isNull);
    });
  });

  group('estimateChargePowerMax', () {
    final valid06c7 = Uint8List.fromList([0x01, 0x2C]); // 52 kW
    final invalid06c7 = Uint8List.fromList([0x01, 0xE1]);

    test('2206C7 stays the source while it is valid', () {
      expect(
        estimateChargePowerMax(
          bms06c7Payload: valid06c7,
          storedEnergyWh: 40000,
          batteryTempC: 25,
        ),
        (kw: 52, source: ChargePowerMaxSource.bms06c7),
      );
    });

    test(
      'an invalid 2206C7 falls back to the energy and temperature model',
      () {
        expect(
          estimateChargePowerMax(
            bms06c7Payload: invalid06c7,
            storedEnergyWh: 40000,
            batteryTempC: 25,
          ),
          (kw: 135, source: ChargePowerMaxSource.energyTempModel),
        );
        expect(
          estimateChargePowerMax(storedEnergyWh: 40000, batteryTempC: 25),
          (kw: 135, source: ChargePowerMaxSource.energyTempModel),
        );
      },
    );

    test('is null without a valid 2206C7 and a usable energy and temp.', () {
      expect(estimateChargePowerMax(bms06c7Payload: invalid06c7), isNull);
      expect(estimateChargePowerMax(storedEnergyWh: 40000), isNull);
      expect(estimateChargePowerMax(batteryTempC: 25), isNull);
      expect(
        estimateChargePowerMax(storedEnergyWh: 40000, batteryTempC: 50),
        isNull,
      );
    });

    test('the marker spellings are 06C7 and fit', () {
      expect(
        [for (final s in ChargePowerMaxSource.values) s.wireName],
        ['06C7', 'fit'],
      );
    });
  });

  group('battery management detail DIDs', () {
    Uint8List u32(int raw) => Uint8List.fromList([
      raw >> 24 & 0xFF,
      raw >> 16 & 0xFF,
      raw >> 8 & 0xFF,
      raw & 0xFF,
    ]);
    Uint8List u16s(List<int> values) => Uint8List.fromList([
      for (final v in values) ...[v >> 8, v & 0xFF],
    ]);

    test('0588 is uint32 minus 0x80000000, positive into the battery', () {
      expect(decodeBmsNetChargeAs(u32(0x80000000 + 7200)), 7200);
      expect(decodeBmsNetChargeAs(u32(0x80000000 - 360)), -360);
      expect(decodeBmsNetChargeAs(u32(0x80000000)), 0);
      expect(decodeBmsNetChargeAs(Uint8List(3)), isNull);
    });

    test('0586 and 0587 are uint32 ampere-seconds', () {
      expect(decodeBmsChargeCounterAs(u32(123456)), 123456);
      expect(decodeBmsChargeCounterAs(u32(0xFFFFFFFF)), 0xFFFFFFFF);
      expect(decodeBmsChargeCounterAs(Uint8List(3)), isNull);
    });

    test('271A and 271B are uint16 times 4 Wh', () {
      // 10060 * 4 = 40240 Wh.
      expect(decodeBmsEnergyWh(u16s([10060])), 40240);
      expect(decodeBmsEnergyWh(Uint8List.fromList([0x27])), isNull);
    });

    test('271D is uint16 times 0.05 percent', () {
      // 1168 * 0.05 = 58.4.
      expect(decodeBmsInternalSocPercent(u16s([1168])), closeTo(58.4, 1e-9));
      expect(decodeBmsInternalSocPercent(Uint8List(1)), isNull);
    });

    test('2710 carries half-pack A, half-pack B and the total, 0.1 V', () {
      final voltages = decodeBmsPackVoltages(u16s([1962, 1960, 3922, 0]));
      expect(voltages?.halfPackAV, closeTo(196.2, 1e-9));
      expect(voltages?.halfPackBV, closeTo(196.0, 1e-9));
      expect(voltages?.totalV, closeTo(392.2, 1e-9));
      expect(decodeBmsPackVoltages(Uint8List(5)), isNull);
    });

    test('2711 carries 12 module voltages, 0.002 V each', () {
      final raw = [for (var i = 0; i < 12; i++) 27700 + i * 5];
      final voltages = decodeBmsModuleVoltages(u16s(raw));
      expect(voltages, hasLength(12));
      expect(voltages?.first, closeTo(55.4, 1e-9));
      expect(voltages?.last, closeTo(55.51, 1e-9));
      expect(decodeBmsModuleVoltages(Uint8List(23)), isNull);
    });

    test('2705 and 2713 are two bytes minus 40 degC', () {
      expect(decodeBmsTempPairC(Uint8List.fromList([61, 58])), (
        firstC: 21,
        secondC: 18,
      ));
      expect(decodeBmsTempPairC(Uint8List.fromList([61])), isNull);
    });

    test('1E0E and 1E0F are byte 0 minus 100 degC', () {
      expect(decodeBmsModuleTempC(Uint8List.fromList([122])), 22);
      expect(decodeBmsModuleTempC(Uint8List.fromList([95])), -5);
      expect(decodeBmsModuleTempC(Uint8List(0)), isNull);
    });

    test('1E33 and 1E34 are uint16 plus 1000 mV', () {
      expect(decodeBmsCellVoltageMv(u16s([2712])), 3712);
      expect(decodeBmsCellVoltageMv(Uint8List(1)), isNull);
    });

    test('1E2C and 1E2D are byte 0 in percent', () {
      expect(decodeBmsCellSocPercent(Uint8List.fromList([57])), 57);
      expect(decodeBmsCellSocPercent(Uint8List(0)), isNull);
    });
  });

  group('motor and charger DIDs', () {
    test('1050 is uint16 big-endian rpm', () {
      expect(decodeRearMotorRpm(Uint8List.fromList([0x20, 0xCB])), 8395);
      expect(decodeRearMotorRpm(Uint8List(1)), isNull);
    });

    test('0364 is int16 big-endian, negative above 0x7FFF', () {
      expect(decodeRearMotorTorqueRaw(Uint8List.fromList([0x01, 0x2C])), 300);
      expect(decodeRearMotorTorqueRaw(Uint8List.fromList([0xFF, 0x38])), -200);
      expect(decodeRearMotorTorqueRaw(Uint8List(1)), isNull);
    });

    test('086D is uint32 big-endian hundredths of a km', () {
      // 1234567 hundredths.
      expect(
        decodeFrontMotorDistanceKm(Uint8List.fromList([0, 0x12, 0xD6, 0x87])),
        12345.67,
      );
      expect(decodeFrontMotorDistanceKm(Uint8List(3)), isNull);
    });

    test('2008 is byte 1 in tenths of a volt', () {
      expect(decodeHcp1SupplyVoltageV(Uint8List.fromList([0, 149])), 14.9);
      expect(decodeHcp1SupplyVoltageV(Uint8List.fromList([149])), isNull);
    });
  });

  group('battery management state of charge', () {
    Uint8List word(int raw, {int at = 0, int length = 2}) {
      final bytes = Uint8List(length);
      bytes[at] = raw >> 8;
      bytes[at + 1] = raw & 0xFF;
      return bytes;
    }

    test('0319 is uint16 at byte 0, times 0.050287 minus 20.635', () {
      // 1593 * 0.050287 - 20.635 = 59.472; 1228 -> 41.117.
      expect(decodeBmsSocPercent0319(word(1593)), closeTo(59.472, 1e-3));
      expect(decodeBmsSocPercent0319(word(1228)), closeTo(41.117, 1e-3));
      expect(decodeBmsSocPercent0319(Uint8List(1)), isNull);
    });

    test('0319 raw 1881 shows as 74 %, as the vehicle displayed it', () {
      // 1881 * 0.050287 - 20.635 = 73.955, rounded up to 74.
      expect(displaySocPercent(decodeBmsSocPercent0319(word(1881))!), 74);
    });

    test('0340 is uint16 at byte 18, times 0.10778 minus 4.307', () {
      // 593 * 0.10778 - 4.307 = 59.607.
      expect(
        decodeBmsSocPercent0340(word(593, at: 18, length: 20)),
        closeTo(59.607, 1e-3),
      );
      expect(decodeBmsSocPercent0340(Uint8List(19)), isNull);
    });

    test('the display shows the value rounded up, within 0-100', () {
      expect(displaySocPercent(59.61), 60);
      expect(displaySocPercent(41.11), 42);
      expect(displaySocPercent(42.0), 42);
      expect(displaySocPercent(-20.855), 0);
      expect(displaySocPercent(100.4), 100);
      expect(displaySocPercent(231.6), 100);
    });

    test('liveSoc prefers 0319, then 0340, then the fit', () {
      const energy = 37310;
      expect(
        const LiveVehicleInfo(
          socBms0319Percent: 60,
          socBms0340Percent: 61,
          storedEnergyWh: energy,
        ).liveSoc(),
        (percent: 60, source: SocSource.bms0319),
      );
      expect(
        const LiveVehicleInfo(
          socBms0340Percent: 61,
          storedEnergyWh: energy,
        ).liveSoc(),
        (percent: 61, source: SocSource.bms0340),
      );
      expect(const LiveVehicleInfo(storedEnergyWh: energy).liveSoc(), (
        percent: 45,
        source: SocSource.fit,
      ));
      expect(LiveVehicleInfo.empty.liveSoc(), isNull);
    });

    test('the marker spellings are 0319, 0340 and fit', () {
      expect(
        [for (final s in SocSource.values) s.wireName],
        ['0319', '0340', 'fit'],
      );
    });
  });

  test('wireName matches the fixed sidecar spelling', () {
    expect(ReadingQuantity.soc.wireName, 'soc');
    expect(ReadingQuantity.batteryTemp.wireName, 'battery_temp');
    expect(ReadingQuantity.outsideTemp.wireName, 'outside_temp');
    expect(ReadingQuantity.insideTemp.wireName, 'inside_temp');
    expect(ReadingQuantity.range.wireName, 'range');
    expect(ReadingQuantity.chargePower.wireName, 'charge_power');
    expect(ReadingQuantity.chargePowerMax.wireName, 'charge_power_max');
    expect(ReadingQuantity.odometer.wireName, 'odometer');
    expect(ReadingQuantity.tyrePressureFl.wireName, 'tyre_pressure_fl');
    expect(ReadingQuantity.tyrePressureRr.wireName, 'tyre_pressure_rr');
    expect(ReadingQuantity.tyreTempFr.wireName, 'tyre_temp_fr');
    expect(ReadingQuantity.tyreTempRl.wireName, 'tyre_temp_rl');
  });

  test('spokenUnit spells out each unit', () {
    for (final quantity in ReadingQuantity.values) {
      expect(quantity.spokenUnit, switch (quantity.unit) {
        '%' => 'percent',
        '°C' => 'degrees Celsius',
        'km' => 'kilometres',
        'kW' => 'kilowatts',
        'bar' => 'bar',
        _ => fail('unexpected unit ${quantity.unit}'),
      });
    }
  });
}
