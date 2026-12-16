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

/// Which source a live state-of-charge value came from.
enum SocSource {
  /// Battery management DID `0319`.
  bms0319('0319'),

  /// Battery management DID `0340`, noisier than `0319`.
  bms0340('0340'),

  /// [estimateSocPercent], the fit on stored energy and temperature.
  fit('fit');

  const SocSource(this.wireName);

  /// The value written to a reading marker's `live_source`.
  final String wireName;
}

/// Which estimate produced a live predicted maximum charging power.
enum ChargePowerMaxSource {
  /// [estimateChargePowerMaxKw], the fit on battery management DID `06C7`.
  bms06c7('06C7'),

  /// [estimateChargePowerMaxKwFromEnergy], the fit on stored energy and
  /// battery temperature.
  energyTempModel('fit');

  const ChargePowerMaxSource(this.wireName);

  /// The value written to a reading marker's `live_source`.
  final String wireName;
}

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
    this.socBms0319Percent,
    this.socBms0340Percent,
    this.chargePowerMaxEstimateKw,
    this.chargePowerMaxSource,
    this.battery12v,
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

  /// The state of charge as the display shows it, from [SocSource.bms0319]
  /// and [SocSource.bms0340] (see [displaySocPercent]); null while that DID
  /// has no fresh sample.
  final int? socBms0319Percent;
  final int? socBms0340Percent;

  /// The predicted maximum charging power from [estimateChargePowerMax]
  /// over the fresh samples; null while neither estimate is valid.
  final int? chargePowerMaxEstimateKw;

  /// Which estimate produced [chargePowerMaxEstimateKw]; null exactly when
  /// that is.
  final ChargePowerMaxSource? chargePowerMaxSource;

  /// The 12 V battery state last read during this recording, with the
  /// time it was received; held however old, so a tile can show its age.
  final ({Battery12vReading reading, DateTime at})? battery12v;

  /// The per-wheel tyre pressures (bar) and temperatures (°C) last read
  /// during this recording, each with the time it was received; a wheel
  /// not yet read is absent. Held however old, as the infotainment keeps
  /// showing its last values too.
  final Map<ReadingQuantity, ({num value, DateTime at})> tyreValues;

  /// [estimateSocPercent] of [storedEnergyWh] at [batteryTempC] (°C, if
  /// known), or null while [storedEnergyWh] is unknown.
  int? socEstimatePercent({num? batteryTempC}) => storedEnergyWh == null
      ? null
      : estimateSocPercent(storedEnergyWh!, batteryTempC: batteryTempC);

  /// The best live state of charge and where it came from: `0319`, else
  /// `0340`, else [socEstimatePercent]; null when none is available.
  ({int percent, SocSource source})? liveSoc({num? batteryTempC}) {
    if (socBms0319Percent case final percent?) {
      return (percent: percent, source: SocSource.bms0319);
    }
    if (socBms0340Percent case final percent?) {
      return (percent: percent, source: SocSource.bms0340);
    }
    if (socEstimatePercent(batteryTempC: batteryTempC) case final percent?) {
      return (percent: percent, source: SocSource.fit);
    }
    return null;
  }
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

const Map<int, ({ReadingQuantity pressure, ReadingQuantity temp})>
_tyreWheelQuantities = {
  0x20: (
    pressure: ReadingQuantity.tyrePressureFl,
    temp: ReadingQuantity.tyreTempFl,
  ),
  0x21: (
    pressure: ReadingQuantity.tyrePressureFr,
    temp: ReadingQuantity.tyreTempFr,
  ),
  0x22: (
    pressure: ReadingQuantity.tyrePressureRl,
    temp: ReadingQuantity.tyreTempRl,
  ),
  0x23: (
    pressure: ReadingQuantity.tyrePressureRr,
    temp: ReadingQuantity.tyreTempRr,
  ),
};

/// Decodes a tyre DID (`2218A0`..`2218A3`, `70B`) positive payload: byte 4
/// names the wheel (`0x20`..`0x23` for front left, front right, rear left,
/// rear right), byte 5 / 40 is the pressure in bar and byte 6 - 40 the
/// temperature in °C. The four DIDs are sensor slots, not wheels: after a
/// tyre change a slot reports whichever wheel its new sensor sits on.
/// Returns the wheel's pressure and temperature quantities with their
/// values, or null when the payload is too short, names no known wheel, or
/// carries the module's no-value marker (pressure byte `0xFF`).
({
  ReadingQuantity pressure,
  ReadingQuantity temp,
  double pressureBar,
  int tempC,
})?
decodeTyreReading(Uint8List payload) {
  if (payload.length < 7 || payload[5] == 0xFF) return null;
  final wheel = _tyreWheelQuantities[payload[4]];
  if (wheel == null) return null;
  return (
    pressure: wheel.pressure,
    temp: wheel.temp,
    pressureBar: payload[5] / 40,
    tempC: payload[6] - 40,
  );
}

/// The tyre pressure the vehicle displays for [bar]: cut, not rounded, to
/// 0.1 bar.
num displayTyrePressureBar(num bar) =>
    // The epsilon keeps a value such as 92 / 40 = 2.3, which binary floating
    // point stores just below 2.3, from being cut to 2.2.
    ((bar * 10) + 1e-9).floor() / 10;

/// Decodes a `220319` (battery management `17FC007B`) positive payload to
/// the state of charge in percent: uint16 big-endian at byte 0, times
/// 0.050287 minus 20.635. Not yet rounded, see [displaySocPercent].
double? decodeBmsSocPercent0319(Uint8List payload) {
  if (payload.length < 2) return null;
  return ((payload[0] << 8) | payload[1]) * 0.050287 - 20.635;
}

/// Decodes a `220340` (battery management `17FC007B`) positive payload to
/// the state of charge in percent: uint16 big-endian at byte 18, times
/// 0.10778 minus 4.307. Noisier than [decodeBmsSocPercent0319].
double? decodeBmsSocPercent0340(Uint8List payload) {
  if (payload.length < 20) return null;
  return ((payload[18] << 8) | payload[19]) * 0.10778 - 4.307;
}

/// Estimates the predicted maximum charging power the vehicle displays
/// from a `2206C7` (battery management `17FC007B`) positive payload, in
/// whole kW: uint16 big-endian at byte 0, times 0.2115 minus 11.9,
/// clamped to 0. Not a decoded DID: a fit of the owner's readings on this
/// one vehicle (53 readings, 21 sessions; leave-one-session-out p90 error
/// 8 kW, max 15 kW). Only valid up to a raw value of 480 (about 90 kW);
/// above it the readings scatter between 100 and 260 kW, so the estimate
/// is null there, as it is for a payload shorter than two bytes.
int? estimateChargePowerMaxKw(Uint8List payload) {
  if (payload.length < 2) return null;
  final raw = (payload[0] << 8) | payload[1];
  if (raw > 480) return null;
  return max((raw * 0.2115 - 11.9).round(), 0);
}

/// Estimates the predicted maximum charging power the vehicle displays
/// from the stored energy and the battery temperature, in whole kW,
/// clamped to 0-270. Not a decoded DID: a fit of the owner's readings on
/// this one vehicle (189 readings, 4-261 kW, 40 sessions;
/// leave-one-session-out p90 error 11 kW, max 31 kW). Only fitted for
/// [storedEnergyWh] of 5-82 kWh and [batteryTempC] (°C) of 2-45; null
/// outside that range.
int? estimateChargePowerMaxKwFromEnergy(
  int storedEnergyWh,
  double batteryTempC,
) {
  final e = storedEnergyWh / 1000;
  final t = batteryTempC;
  if (e < 5 || e > 82 || t < 2 || t > 45) return null;
  final kw =
      71.087 -
      1.31553 * e +
      7.51433 * t -
      0.0893345 * e * t +
      0.00735392 * e * e +
      0.00962776 * t * t;
  return kw.round().clamp(0, 270);
}

/// The predicted maximum charging power from whichever estimate is valid:
/// [estimateChargePowerMaxKw] of the `2206C7` payload [bms06c7Payload]
/// while that is, else [estimateChargePowerMaxKwFromEnergy] when both
/// [storedEnergyWh] and [batteryTempC] are known. Null when neither is.
({int kw, ChargePowerMaxSource source})? estimateChargePowerMax({
  Uint8List? bms06c7Payload,
  int? storedEnergyWh,
  double? batteryTempC,
}) {
  if (bms06c7Payload != null) {
    if (estimateChargePowerMaxKw(bms06c7Payload) case final kw?) {
      return (kw: kw, source: ChargePowerMaxSource.bms06c7);
    }
  }
  if (storedEnergyWh != null && batteryTempC != null) {
    if (estimateChargePowerMaxKwFromEnergy(storedEnergyWh, batteryTempC)
        case final kw?) {
      return (kw: kw, source: ChargePowerMaxSource.energyTempModel);
    }
  }
  return null;
}

/// Decodes a `220588` (battery management `17FC007B`) positive payload:
/// the net charge of the current cycle in ampere-seconds, uint32
/// big-endian minus 0x80000000; positive means into the battery. The
/// counter restarts near 0 with a new cycle.
int? decodeBmsNetChargeAs(Uint8List payload) {
  if (payload.length < 4) return null;
  return ByteData.sublistView(payload).getUint32(0) - 0x80000000;
}

/// Decodes a `220586` or `220587` (battery management `17FC007B`)
/// positive payload: a charge counter of the current cycle in
/// ampere-seconds, uint32 big-endian. `0586` is the charge taken out of the
/// battery, `0587` the charge put in (charging and recuperation together).
int? decodeBmsChargeCounterAs(Uint8List payload) {
  if (payload.length < 4) return null;
  return ByteData.sublistView(payload).getUint32(0);
}

/// Decodes a `22271A` or `22271B` (battery management `17FC007B`)
/// positive payload: uint16 big-endian at byte 0, times 4, in Wh. `271A` is
/// the energy content, `271B` the usable capacity at the current
/// temperature.
int? decodeBmsEnergyWh(Uint8List payload) {
  if (payload.length < 2) return null;
  return ByteData.sublistView(payload).getUint16(0) * 4;
}

/// Decodes a `22271D` (battery management `17FC007B`) positive payload:
/// the battery management's internal state of charge as uint16
/// big-endian at byte 0, times 0.05, in percent.
double? decodeBmsInternalSocPercent(Uint8List payload) {
  if (payload.length < 2) return null;
  return ByteData.sublistView(payload).getUint16(0) / 20;
}

/// Decodes a `222710` (battery management `17FC007B`) positive payload:
/// uint16 big-endian at bytes 0, 2 and 4, each times 0.1, in V -- the two
/// half-packs and the total pack voltage. Null for a payload shorter than
/// six bytes.
({double halfPackAV, double halfPackBV, double totalV})? decodeBmsPackVoltages(
  Uint8List payload,
) {
  if (payload.length < 6) return null;
  final data = ByteData.sublistView(payload);
  return (
    halfPackAV: data.getUint16(0) / 10,
    halfPackBV: data.getUint16(2) / 10,
    totalV: data.getUint16(4) / 10,
  );
}

/// Decodes a `222711` (battery management `17FC007B`) positive payload:
/// the 12 module voltages (15 cells each) as uint16 big-endian, each times
/// 0.002, in V. Null for a payload shorter than 24 bytes.
List<double>? decodeBmsModuleVoltages(Uint8List payload) {
  if (payload.length < 24) return null;
  final data = ByteData.sublistView(payload);
  return [for (var i = 0; i < 12; i++) data.getUint16(i * 2) / 500];
}

/// Decodes a `222705` or `222713` (battery management `17FC007B`)
/// positive payload: two temperatures, byte 0 and byte 1 each minus 40,
/// in °C. `2705` is a candidate for the coolant temperature and leads the
/// battery temperature, `2713` lags it; neither is confirmed.
({int firstC, int secondC})? decodeBmsTempPairC(Uint8List payload) {
  if (payload.length < 2) return null;
  return (firstC: payload[0] - 40, secondC: payload[1] - 40);
}

/// Decodes a `221E0E` or `221E0F` (battery management `17FC007B`)
/// positive payload: byte 0 minus 100, in °C. `1E0E` is the maximum module
/// temperature, `1E0F` the minimum.
int? decodeBmsModuleTempC(Uint8List payload) {
  if (payload.isEmpty) return null;
  return payload[0] - 100;
}

/// Decodes a `221E33` or `221E34` (battery management `17FC007B`)
/// positive payload: uint16 big-endian at byte 0 plus 1000, in mV. `1E33`
/// is the maximum cell voltage, `1E34` the minimum.
int? decodeBmsCellVoltageMv(Uint8List payload) {
  if (payload.length < 2) return null;
  return ByteData.sublistView(payload).getUint16(0) + 1000;
}

/// Decodes a `221E2C` or `221E2D` (battery management `17FC007B`)
/// positive payload: byte 0, in percent. `1E2C` is the maximum cell state
/// of charge, `1E2D` the minimum.
int? decodeBmsCellSocPercent(Uint8List payload) {
  if (payload.isEmpty) return null;
  return payload[0];
}

/// Decodes a `221050` (rear motor `18DA06F1`) positive payload: the motor
/// speed as uint16 big-endian at byte 0, in rpm.
int? decodeRearMotorRpm(Uint8List payload) {
  if (payload.length < 2) return null;
  return ByteData.sublistView(payload).getUint16(0);
}

/// Decodes a `220364` (rear motor `18DA06F1`) positive payload: the motor
/// torque as int16 big-endian at byte 0, raw; its scale is unknown.
int? decodeRearMotorTorqueRaw(Uint8List payload) {
  if (payload.length < 2) return null;
  return ByteData.sublistView(payload).getInt16(0);
}

/// Decodes a `22086D` (front motor `18DA07F1`) positive payload: a
/// distance as uint32 big-endian at byte 0 times 0.01, in km.
double? decodeFrontMotorDistanceKm(Uint8List payload) {
  if (payload.length < 4) return null;
  return ByteData.sublistView(payload).getUint32(0) / 100;
}

/// Decodes a `222008` (`HCP1` `18DA0FF1`) positive payload: the supply
/// voltage as byte 1 times 0.1, in V.
double? decodeHcp1SupplyVoltageV(Uint8List payload) {
  if (payload.length < 2) return null;
  return payload[1] / 10;
}

/// Which way current flows through the 12 V battery.
enum Battery12vFlow { charging, resting, discharging }

/// Currents within plus/minus this many amperes count as
/// [Battery12vFlow.resting]: a parked vehicle's quiescent draw stays
/// inside it, the DC/DC converter's charging current does not.
const double battery12vRestingBandA = 0.2;

/// The 12 V battery state the gateway reports in DID `2AF7`.
class Battery12vReading {
  /// Creates a reading of [voltageV] volts, [currentA] amperes (positive
  /// while the battery is being charged) and [socPercent] percent.
  const Battery12vReading({
    required this.voltageV,
    required this.currentA,
    required this.socPercent,
  });

  final double voltageV;

  /// Positive while the battery is being charged.
  final double currentA;

  final int socPercent;

  /// [currentA] classified by [battery12vRestingBandA].
  Battery12vFlow get flow => currentA > battery12vRestingBandA
      ? Battery12vFlow.charging
      : currentA < -battery12vRestingBandA
      ? Battery12vFlow.discharging
      : Battery12vFlow.resting;
}

/// Decodes a `222AF7` (gateway) positive payload: voltage as uint16
/// big-endian at byte 0 in mV plus 4 V, current as int32 big-endian at
/// byte 2 in mA, state of charge in percent at byte 7. The layout is
/// plausible but unverified against a reference meter. Null for a payload
/// shorter than eight bytes or a state of charge above 100 %.
Battery12vReading? decodeBattery12v(Uint8List payload) {
  if (payload.length < 8) return null;
  final socPercent = payload[7];
  if (socPercent > 100) return null;
  final data = ByteData.sublistView(payload);
  return Battery12vReading(
    voltageV: (data.getUint16(0) + 4000) / 1000,
    currentA: data.getInt32(2) / 1000,
    socPercent: socPercent,
  );
}

/// How healthy a [Battery12vReading] looks, see [battery12vHealth].
enum Battery12vHealth { good, fair, poor }

/// Above this voltage the battery is overcharged, whatever the current.
const double _battery12vOvervoltageV = 15.5;

/// The DC/DC converter charges at about 13.5-15.3 V; less while charging
/// means it is not keeping up.
const double _battery12vChargingGoodV = 13.2;

/// Lead-acid open-circuit voltages for about 75 % and 25 % charge; the
/// battery's chemistry is unconfirmed, so they are a starting point.
const double _battery12vRestingGoodV = 12.4;
const double _battery12vRestingFairV = 12.0;

/// Rates [reading]: [Battery12vHealth.poor] above 15.5 V; while charging,
/// [Battery12vHealth.good] from 13.2 V, else [Battery12vHealth.fair];
/// otherwise good from 12.4 V, fair from 12.0 V, poor below.
Battery12vHealth battery12vHealth(Battery12vReading reading) {
  final voltage = reading.voltageV;
  if (voltage > _battery12vOvervoltageV) return Battery12vHealth.poor;
  if (reading.flow == Battery12vFlow.charging) {
    return voltage >= _battery12vChargingGoodV
        ? Battery12vHealth.good
        : Battery12vHealth.fair;
  }
  if (voltage >= _battery12vRestingGoodV) return Battery12vHealth.good;
  if (voltage >= _battery12vRestingFairV) return Battery12vHealth.fair;
  return Battery12vHealth.poor;
}

/// The state of charge the vehicle displays for the battery management's
/// exact [percent]: rounded up, clamped to 0-100.
int displaySocPercent(double percent) => percent.ceil().clamp(0, 100);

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
