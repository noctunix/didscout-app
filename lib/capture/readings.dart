import 'dart:math';
import 'dart:typed_data';

/// One of the tile quantities the recording page lets the owner enter or
/// confirm. [wireName] is this quantity's spelling in the marker sidecar's
/// `reading` lines — fixed, another component parses it.
enum ReadingQuantity {
  soc,
  batteryTemp,
  outsideTemp,
  insideTemp,
  range,

  /// The power actually flowing into the battery while charging.
  chargePower,

  /// The maximum charging power the vehicle predicts while not charging;
  /// it falls with state of charge and rises with battery temperature.
  chargePowerMax,

  odometer,

  /// Tyre pressure and temperature as the MMI shows them per wheel (front
  /// left, front right, rear left, rear right); it only updates above
  /// about 25 km/h.
  tyrePressureFl,
  tyrePressureFr,
  tyrePressureRl,
  tyrePressureRr,
  tyreTempFl,
  tyreTempFr,
  tyreTempRl,
  tyreTempRr,
}

extension ReadingQuantityWire on ReadingQuantity {
  String get wireName => switch (this) {
    ReadingQuantity.soc => 'soc',
    ReadingQuantity.batteryTemp => 'battery_temp',
    ReadingQuantity.outsideTemp => 'outside_temp',
    ReadingQuantity.insideTemp => 'inside_temp',
    ReadingQuantity.range => 'range',
    ReadingQuantity.chargePower => 'charge_power',
    ReadingQuantity.chargePowerMax => 'charge_power_max',
    ReadingQuantity.odometer => 'odometer',
    ReadingQuantity.tyrePressureFl => 'tyre_pressure_fl',
    ReadingQuantity.tyrePressureFr => 'tyre_pressure_fr',
    ReadingQuantity.tyrePressureRl => 'tyre_pressure_rl',
    ReadingQuantity.tyrePressureRr => 'tyre_pressure_rr',
    ReadingQuantity.tyreTempFl => 'tyre_temp_fl',
    ReadingQuantity.tyreTempFr => 'tyre_temp_fr',
    ReadingQuantity.tyreTempRl => 'tyre_temp_rl',
    ReadingQuantity.tyreTempRr => 'tyre_temp_rr',
  };

  String get label => switch (this) {
    ReadingQuantity.soc => 'State of charge',
    ReadingQuantity.batteryTemp => 'Battery temp.',
    ReadingQuantity.outsideTemp => 'Outside temp.',
    ReadingQuantity.insideTemp => 'Inside temp.',
    ReadingQuantity.range => 'Range',
    ReadingQuantity.chargePower => 'Charging power (now)',
    ReadingQuantity.chargePowerMax => 'Max. charging power',
    ReadingQuantity.odometer => 'Odometer',
    ReadingQuantity.tyrePressureFl => 'Pressure front left',
    ReadingQuantity.tyrePressureFr => 'Pressure front right',
    ReadingQuantity.tyrePressureRl => 'Pressure rear left',
    ReadingQuantity.tyrePressureRr => 'Pressure rear right',
    ReadingQuantity.tyreTempFl => 'Temp. front left',
    ReadingQuantity.tyreTempFr => 'Temp. front right',
    ReadingQuantity.tyreTempRl => 'Temp. rear left',
    ReadingQuantity.tyreTempRr => 'Temp. rear right',
  };

  String get unit => switch (this) {
    ReadingQuantity.soc => '%',
    ReadingQuantity.batteryTemp => '°C',
    ReadingQuantity.outsideTemp => '°C',
    ReadingQuantity.insideTemp => '°C',
    ReadingQuantity.range => 'km',
    ReadingQuantity.chargePower => 'kW',
    ReadingQuantity.chargePowerMax => 'kW',
    ReadingQuantity.odometer => 'km',
    ReadingQuantity.tyrePressureFl ||
    ReadingQuantity.tyrePressureFr ||
    ReadingQuantity.tyrePressureRl ||
    ReadingQuantity.tyrePressureRr => 'bar',
    ReadingQuantity.tyreTempFl ||
    ReadingQuantity.tyreTempFr ||
    ReadingQuantity.tyreTempRl ||
    ReadingQuantity.tyreTempRr => '°C',
  };

  /// [unit] spelled out for screen readers.
  String get spokenUnit => switch (this) {
    ReadingQuantity.soc => 'percent',
    ReadingQuantity.batteryTemp ||
    ReadingQuantity.outsideTemp ||
    ReadingQuantity.insideTemp ||
    ReadingQuantity.tyreTempFl ||
    ReadingQuantity.tyreTempFr ||
    ReadingQuantity.tyreTempRl ||
    ReadingQuantity.tyreTempRr => 'degrees Celsius',
    ReadingQuantity.tyrePressureFl ||
    ReadingQuantity.tyrePressureFr ||
    ReadingQuantity.tyrePressureRl ||
    ReadingQuantity.tyrePressureRr => 'bar',
    ReadingQuantity.range || ReadingQuantity.odometer => 'kilometres',
    ReadingQuantity.chargePower ||
    ReadingQuantity.chargePowerMax => 'kilowatts',
  };

  /// The resolution of the vehicle's display for this quantity, which the
  /// entry sheet's steppers move by.
  num get displayStep => switch (this) {
    ReadingQuantity.outsideTemp || ReadingQuantity.insideTemp => 0.5,
    ReadingQuantity.tyrePressureFl ||
    ReadingQuantity.tyrePressureFr ||
    ReadingQuantity.tyrePressureRl ||
    ReadingQuantity.tyrePressureRr => 0.1,
    _ => 1,
  };

  /// Whether this is a per-wheel tyre value.
  bool get isTyre => name.startsWith('tyre');
}

/// The tyre quantities in display order: the four pressures, then the four
/// temperatures, each front left, front right, rear left, rear right.
const List<ReadingQuantity> tyreQuantities = [
  ReadingQuantity.tyrePressureFl,
  ReadingQuantity.tyrePressureFr,
  ReadingQuantity.tyrePressureRl,
  ReadingQuantity.tyrePressureRr,
  ReadingQuantity.tyreTempFl,
  ReadingQuantity.tyreTempFr,
  ReadingQuantity.tyreTempRl,
  ReadingQuantity.tyreTempRr,
];

/// Where a [ReadingMarker]'s value came from: the numeric keypad, the
/// steppers, or the entry sheet's prefilled value saved unchanged.
enum ReadingSource { typed, stepped, confirmed }

/// What the entry sheet's prefilled value was: the vehicle's own live
/// value, or the owner's last entry for the same quantity.
enum PrefillOrigin { live, entry }

/// The vehicle's own live values, decoded from the bridge's live-state
/// query. A field is null when its signal hasn't answered yet, or when no
/// live source is available at all (e.g. no live-state API, or not
/// currently recording) — callers show "no live info" in that case rather
/// than treating it as zero.
class LiveVehicleInfo {
  const LiveVehicleInfo({
    this.speedKmh,
    this.odometerKm,
    this.outsideTempC,
    this.rangeKm,
    this.storedEnergyWh,
    this.batteryTempC,
    this.chargePowerKw,
    this.tyreValues = const {},
  });

  static const empty = LiveVehicleInfo();

  final int? speedKmh;
  final double? odometerKm;
  final int? outsideTempC;
  final int? rangeKm;
  final int? storedEnergyWh;
  final double? batteryTempC;
  final double? chargePowerKw;

  /// The per-wheel tyre pressures (bar) and temperatures (°C) that
  /// currently hold a valid value; a wheel without one is absent.
  final Map<ReadingQuantity, num> tyreValues;

  /// [estimateSocPercent] of [storedEnergyWh] at [batteryTempC] (°C, if
  /// known), or null while [storedEnergyWh] is unknown.
  int? socEstimatePercent({num? batteryTempC}) => storedEnergyWh == null
      ? null
      : estimateSocPercent(storedEnergyWh!, batteryTempC: batteryTempC);
}

/// Decodes a `22F40D` (speed) positive payload: byte 0, km/h.
int? decodeSpeedKmh(Uint8List payload) {
  if (payload.isEmpty) return null;
  return payload[0];
}

/// Decodes a `22F4A6` (odometer) positive payload: uint32 big-endian, tenths
/// of a km.
double? decodeOdometerKm(Uint8List payload) {
  if (payload.length < 4) return null;
  final raw =
      (payload[0] << 24) | (payload[1] << 16) | (payload[2] << 8) | payload[3];
  return raw / 10;
}

/// Decodes a `22F446` (outside temperature) positive payload: byte 0 minus
/// the UDS 40 °C offset.
int? decodeOutsideTempC(Uint8List payload) {
  if (payload.isEmpty) return null;
  return payload[0] - 40;
}

/// Decodes a `222AB6` (range) positive payload: first uint16 big-endian, km.
int? decodeRangeKm(Uint8List payload) {
  if (payload.length < 2) return null;
  return (payload[0] << 8) | payload[1];
}

/// Decodes a `222AB8` (stored energy) positive payload: uint16 big-endian at
/// byte offset 2, in units of 25 Wh.
int? decodeStoredEnergyWh(Uint8List payload) {
  if (payload.length < 4) return null;
  final raw = (payload[2] << 8) | payload[3];
  return raw * 25;
}

/// Decodes a `221E10` (HV battery temperature, battery management
/// `17FC007B`) positive payload: uint16 big-endian, 1/8 °C, offset -40 °C.
double? decodeBatteryTempC(Uint8List payload) {
  if (payload.length < 2) return null;
  return ((payload[0] << 8) | payload[1]) / 8 - 40;
}

/// Decodes a `220311` (charging power, gateway) positive payload: uint16
/// big-endian, 0.1 kW, offset -50 kW; reads 0 while not charging.
double? decodeChargePowerKw(Uint8List payload) {
  if (payload.length < 2) return null;
  return (((payload[0] << 8) | payload[1]) - 500) / 10;
}

/// Decodes a tyre DID (`2218A0`..`2218A3`, `70B`) positive payload for the
/// wheel whose id byte is [wheelId] (`0x20`..`0x23` for front left, front
/// right, rear left, rear right): byte 4 is the wheel id, byte 5 / 40 the
/// pressure in bar and byte 6 - 40 the temperature in °C. Null when the
/// payload is too short, names another wheel, or carries the module's
/// no-value marker (pressure byte `0xFF`).
({double pressureBar, int tempC})? decodeTyreReading(
  Uint8List payload,
  int wheelId,
) {
  if (payload.length < 7 || payload[4] != wheelId || payload[5] == 0xFF) {
    return null;
  }
  return (pressureBar: payload[5] / 40, tempC: payload[6] - 40);
}

/// Estimates the state of charge the vehicle displays from
/// [storedEnergyWh] (`222AB8`) and returns it in percent, clamped to 0-100.
/// Not a decoded DID: a fit of the owner's SoC readings on this one
/// vehicle (87 readings, 11-91 %, battery 8-50 °C). Below 30 °C the stored
/// energy reads lower than the display suggests, so [batteryTempC] (°C),
/// when given, keeps the estimate within about 2 percentage points of the
/// display; without it, the error reaches 6.
int estimateSocPercent(int storedEnergyWh, {num? batteryTempC}) {
  final soc = batteryTempC == null
      ? storedEnergyWh * 0.00109691 + 4.0087
      : storedEnergyWh * 0.00109961 +
            2.7449 -
            0.290149 * min(batteryTempC - 30, 0);
  return soc.round().clamp(0, 100);
}
