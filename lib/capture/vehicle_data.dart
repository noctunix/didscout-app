import 'package:flutter/foundation.dart';

import 'readings.dart';

/// A live value counts for this many of its step's planned intervals after
/// it was received, the same rule as `AppSettings.speedFreshnessWindow`:
/// one missed or slow read is tolerated, a stalled one is flagged stale.
const double liveFreshnessIntervals = 2.5;

/// The signal ids of the live steps the recording plan reads, as the plan
/// names them (module id, `_`, lower-case command).
abstract final class VehicleSignalIds {
  static const speed = 'module7_22f40d';
  static const outsideTemp = 'module7_22f446';
  static const odometer = 'module8_22f4a6';
  static const gatewayEnergy = 'module6_222ab8';
  static const range = 'module6_222ab6';
  static const chargePower = 'module6_220311';
  static const battery12v = 'module6_222af7';
  static const tyreProbe = 'tyres_2218a0';
  static const batteryTemp = 'vag29-7B_221e10';
  static const soc0319 = 'vag29-7B_220319';
  static const soc0340 = 'vag29-7B_220340';
  static const chargePowerMaxRaw = 'vag29-7B_2206c7';
  static const netCharge = 'vag29-7B_220588';
  static const chargeOut = 'vag29-7B_220586';
  static const chargeIn = 'vag29-7B_220587';
  static const energy = 'vag29-7B_22271a';
  static const packVoltages = 'vag29-7B_222710';
  static const usableCapacity = 'vag29-7B_22271b';
  static const internalSoc = 'vag29-7B_22271d';
  static const moduleVoltages = 'vag29-7B_222711';
  static const tempPairA = 'vag29-7B_222705';
  static const tempPairB = 'vag29-7B_222713';
  static const moduleTempMax = 'vag29-7B_221e0e';
  static const moduleTempMin = 'vag29-7B_221e0f';
  static const cellVoltageMax = 'vag29-7B_221e33';
  static const cellVoltageMin = 'vag29-7B_221e34';
  static const cellSocMax = 'vag29-7B_221e2c';
  static const cellSocMin = 'vag29-7B_221e2d';
  static const rearMotorRpm = 'motor-rear_221050';
  static const rearMotorTorque = 'motor-rear_220364';
  static const frontMotorDistance = 'motor-front_22086d';
  static const hcp1Voltage = 'hcp1_222008';
}

/// The last positive payload of one live signal and when it was received.
@immutable
class VehicleDataSample {
  const VehicleDataSample(this.payload, this.receivedAt);

  /// The positive payload after the service and DID echo. Shared with the
  /// recording; do not modify it.
  final Uint8List payload;

  final DateTime receivedAt;
}

/// What a recording has read so far, for the vehicle data page: the last
/// sample of every live signal however old it is, plus the HV battery
/// current derived from the net charge counter. Immutable.
@immutable
class VehicleDataSnapshot {
  const VehicleDataSnapshot({
    this.samples = const {},
    this.hvCurrent,
    this.plannedIntervals = const {},
  });

  static const empty = VehicleDataSnapshot();

  /// The last sample per signal id (see [VehicleSignalIds]); a signal not
  /// read yet is absent.
  final Map<String, VehicleDataSample> samples;

  /// The latest HV battery current in amperes, positive into the battery,
  /// with the receive time of the sample that completed it; null until two
  /// usable net charge samples exist (see [hvCurrentAmperes]).
  final ({double amperes, DateTime at})? hvCurrent;

  /// The planned read interval of every live signal by signal id, which
  /// [liveFreshnessIntervals] turns into the age from which a sample is
  /// stale. A signal without an entry is never stale.
  final Map<String, Duration> plannedIntervals;
}

/// The longest gap between two net charge samples that still yields a
/// current: further apart, the average over the gap says little about now.
const Duration hvCurrentMaxGap = Duration(seconds: 60);

/// A current beyond this many amperes (either direction) is not one the
/// pack can carry, so the pair that implies it is not a measurement.
const double hvCurrentMaxAmperes = 1000;

/// A net charge counter that ends within this many ampere-seconds of zero
/// after starting beyond it is taken as a reset to a new cycle.
const int hvCounterResetBandAs = 50;

/// The HV battery current in amperes (positive into the battery) between
/// two consecutive net charge counter samples (see
/// [decodeBmsNetChargeAs]): the change in ampere-seconds over the seconds
/// between their receive times. Null when [at] is not after [previousAt],
/// the samples are more than [hvCurrentMaxGap] apart, the counter reset
/// (it shows as the net charge falling back to within
/// [hvCounterResetBandAs] of zero from beyond it: slightly lossy while
/// the current is near zero, but never a made-up current), or the implied
/// current exceeds [hvCurrentMaxAmperes].
double? hvCurrentAmperes({
  required int previousNetAs,
  required DateTime previousAt,
  required int netAs,
  required DateTime at,
}) {
  final gap = at.difference(previousAt);
  if (gap <= Duration.zero || gap > hvCurrentMaxGap) return null;
  if (previousNetAs.abs() >= hvCounterResetBandAs &&
      netAs.abs() < hvCounterResetBandAs) {
    return null;
  }
  final amperes = (netAs - previousNetAs) * 1000 / gap.inMilliseconds;
  return amperes.abs() > hvCurrentMaxAmperes ? null : amperes;
}

/// Holds, for the running recording, the last sample of every live signal
/// and the HV current derived from them. One instance per controller;
/// [clear] it when a recording ends.
class VehicleDataStore {
  final Map<String, VehicleDataSample> _samples = {};
  ({double amperes, DateTime at})? _hvCurrent;

  /// Holds [payload], received at [receivedAt], as [signalId]'s latest
  /// sample, unless the held one is as new or newer. A new
  /// [VehicleSignalIds.netCharge] sample also updates the HV current from
  /// the one before it, see [hvCurrentAmperes].
  void hold(String signalId, Uint8List payload, DateTime receivedAt) {
    final previous = _samples[signalId];
    if (previous != null && !receivedAt.isAfter(previous.receivedAt)) return;
    _samples[signalId] = VehicleDataSample(payload, receivedAt);
    if (signalId != VehicleSignalIds.netCharge || previous == null) return;
    final previousNetAs = decodeBmsNetChargeAs(previous.payload);
    final netAs = decodeBmsNetChargeAs(payload);
    if (previousNetAs == null || netAs == null) return;
    final amperes = hvCurrentAmperes(
      previousNetAs: previousNetAs,
      previousAt: previous.receivedAt,
      netAs: netAs,
      at: receivedAt,
    );
    if (amperes != null) _hvCurrent = (amperes: amperes, at: receivedAt);
  }

  /// Forgets everything held.
  void clear() {
    _samples.clear();
    _hvCurrent = null;
  }

  /// An immutable copy of what is held, with [plannedIntervals] attached.
  VehicleDataSnapshot snapshot(Map<String, Duration> plannedIntervals) =>
      VehicleDataSnapshot(
        samples: Map.unmodifiable(_samples),
        hvCurrent: _hvCurrent,
        plannedIntervals: Map.unmodifiable(plannedIntervals),
      );
}

/// How far a [VehicleDataRow]'s value can be trusted.
enum VehicleDataConfidence {
  /// Matches the vehicle's own display or a reference.
  verified,

  /// Decodes sensibly and fits its neighbours, not checked against a
  /// reference.
  plausible,

  /// A guess at what the DID means.
  candidate,

  /// Computed from a fit, not read from the vehicle.
  estimate,
}

/// The rows the page picks out of its groups, which its layout cannot
/// find by label because labels repeat across groups (`State of charge`).
enum VehicleDataRowId {
  stateOfCharge,
  hvPower,
  batteryTemperature,
  range,
  moduleVoltages,
}

/// One line of the vehicle data page.
@immutable
class VehicleDataRow {
  const VehicleDataRow({
    this.id,
    required this.label,
    required this.confidence,
    required this.source,
    this.valueText,
    this.receivedAt,
    this.stale = false,
    this.series,
  });

  /// Which of the rows the page singles out this is; null for all others.
  final VehicleDataRowId? id;

  /// A short English name, e.g. `Energy content`.
  final String label;

  /// The value with its unit, e.g. `40.24 kWh`; null while the signal has
  /// not been read (or decoded) during this recording.
  final String? valueText;

  /// When the value was received; null exactly when [valueText] is.
  final DateTime? receivedAt;

  /// Whether the value is older than [liveFreshnessIntervals] planned
  /// intervals of its signal. Always false for an unread row and for the
  /// tyres, which the infotainment keeps showing as well.
  final bool stale;

  final VehicleDataConfidence confidence;

  /// Where the value comes from, e.g. `BMS 271A`, `Gateway 2AB6` or
  /// `derived from BMS 0588`.
  final String source;

  /// The individual values behind [valueText] when the page can draw
  /// them, e.g. the 12 module voltages in volts; null otherwise.
  final List<double>? series;
}

/// A titled block of [VehicleDataRow]s.
@immutable
class VehicleDataGroup {
  const VehicleDataGroup(this.title, this.rows);

  final String title;
  final List<VehicleDataRow> rows;
}

/// Turns what a recording has read into the vehicle data page's groups,
/// in display order: drive, HV battery, charging, 12 V battery, tyres.
///
/// [info] supplies the 12 V battery and the tyres, which the controller
/// holds itself; everything else is decoded from [snapshot]. A signal not
/// read yet gives a row without [VehicleDataRow.valueText]. [now] is the
/// reference for [VehicleDataRow.stale].
List<VehicleDataGroup> buildVehicleData({
  required LiveVehicleInfo info,
  required VehicleDataSnapshot snapshot,
  required DateTime now,
}) {
  final b = _RowBuilder(snapshot, now);
  return [
    VehicleDataGroup('Drive', [
      b.signal<int>(
        VehicleSignalIds.speed,
        label: 'Speed',
        confidence: VehicleDataConfidence.verified,
        source: 'ECU 04 F40D',
        decode: decodeSpeedKmh,
        format: (v) => '$v km/h',
      ),
      b.signal<double>(
        VehicleSignalIds.odometer,
        label: 'Odometer',
        confidence: VehicleDataConfidence.verified,
        source: 'ECU 06 F4A6',
        decode: decodeOdometerKm,
        format: (v) => '${v.toStringAsFixed(1)} km',
      ),
      b.hvCurrent(),
      b.hvPower(),
      b.signal<int>(
        VehicleSignalIds.outsideTemp,
        label: 'Outside temp.',
        confidence: VehicleDataConfidence.verified,
        source: 'ECU 04 F446 (display: 0.5 K steps, this is the cut value)',
        decode: decodeOutsideTempC,
        format: (v) => '$v °C',
      ),
      b.signal<int>(
        VehicleSignalIds.rearMotorRpm,
        label: 'Rear motor speed',
        confidence: VehicleDataConfidence.candidate,
        source: 'ECU 06 1050',
        decode: decodeRearMotorRpm,
        format: (v) => '$v rpm',
      ),
      b.signal<int>(
        VehicleSignalIds.rearMotorTorque,
        label: 'Rear motor torque (raw)',
        confidence: VehicleDataConfidence.candidate,
        source: 'ECU 06 0364',
        decode: decodeRearMotorTorqueRaw,
        format: (v) => '$v',
      ),
      b.signal<double>(
        VehicleSignalIds.frontMotorDistance,
        label: 'Distance, front motor',
        confidence: VehicleDataConfidence.plausible,
        source: 'ECU 07 086D',
        decode: decodeFrontMotorDistanceKm,
        format: (v) => '${_fixed(v, 2)} km',
      ),
    ]),
    VehicleDataGroup('HV battery', [
      b.signal<double>(
        VehicleSignalIds.soc0319,
        id: VehicleDataRowId.stateOfCharge,
        label: 'State of charge',
        confidence: VehicleDataConfidence.verified,
        source: 'BMS 0319 (rounded up as the display does)',
        decode: decodeBmsSocPercent0319,
        format: (v) => '${displaySocPercent(v)} %',
      ),
      b.signal<double>(
        VehicleSignalIds.internalSoc,
        label: 'Internal state of charge',
        confidence: VehicleDataConfidence.candidate,
        source: 'BMS 271D',
        decode: decodeBmsInternalSocPercent,
        format: (v) => '${v.toStringAsFixed(1)} %',
      ),
      b.signal<int>(
        VehicleSignalIds.energy,
        label: 'Energy content',
        confidence: VehicleDataConfidence.verified,
        source: 'BMS 271A',
        decode: decodeBmsEnergyWh,
        format: (v) => '${_fixed(v / 1000, 2)} kWh',
      ),
      b.signal<int>(
        VehicleSignalIds.usableCapacity,
        label: 'Usable capacity',
        confidence: VehicleDataConfidence.candidate,
        source: 'BMS 271B',
        decode: decodeBmsEnergyWh,
        format: (v) => '${_fixed(v / 1000, 1)} kWh',
      ),
      b.signal<int>(
        VehicleSignalIds.range,
        id: VehicleDataRowId.range,
        label: 'Range',
        confidence: VehicleDataConfidence.verified,
        source: 'Gateway 2AB6',
        decode: decodeRangeKm,
        format: (v) => '$v km',
      ),
      b.signal<double>(
        VehicleSignalIds.batteryTemp,
        id: VehicleDataRowId.batteryTemperature,
        label: 'Battery temp.',
        confidence: VehicleDataConfidence.verified,
        source: 'BMS 1E10',
        decode: decodeBatteryTempC,
        format: (v) => '${_fixed(v, 1)} °C',
      ),
      b.signal<int>(
        VehicleSignalIds.moduleTempMin,
        label: 'Module temp. min',
        confidence: VehicleDataConfidence.plausible,
        source: 'BMS 1E0F',
        decode: decodeBmsModuleTempC,
        format: (v) => '$v °C',
      ),
      b.signal<int>(
        VehicleSignalIds.moduleTempMax,
        label: 'Module temp. max',
        confidence: VehicleDataConfidence.plausible,
        source: 'BMS 1E0E',
        decode: decodeBmsModuleTempC,
        format: (v) => '$v °C',
      ),
      b.signal<({int firstC, int secondC})>(
        VehicleSignalIds.tempPairA,
        label: 'Temp. pair A',
        confidence: VehicleDataConfidence.candidate,
        source: 'BMS 2705 (coolant?, leads battery temp.)',
        decode: decodeBmsTempPairC,
        format: _tempPairText,
      ),
      b.signal<({int firstC, int secondC})>(
        VehicleSignalIds.tempPairB,
        label: 'Temp. pair B',
        confidence: VehicleDataConfidence.candidate,
        source: 'BMS 2713 (lags battery temp.)',
        decode: decodeBmsTempPairC,
        format: _tempPairText,
      ),
      b.signal<double>(
        VehicleSignalIds.packVoltages,
        label: 'Pack voltage',
        confidence: VehicleDataConfidence.plausible,
        source: 'BMS 2710',
        decode: (p) => decodeBmsPackVoltages(p)?.totalV,
        format: (v) => '${_fixed(v, 1)} V',
      ),
      b.signal<double>(
        VehicleSignalIds.packVoltages,
        label: 'Half-pack A voltage',
        confidence: VehicleDataConfidence.plausible,
        source: 'BMS 2710',
        decode: (p) => decodeBmsPackVoltages(p)?.halfPackAV,
        format: (v) => '${_fixed(v, 1)} V',
      ),
      b.signal<double>(
        VehicleSignalIds.packVoltages,
        label: 'Half-pack B voltage',
        confidence: VehicleDataConfidence.plausible,
        source: 'BMS 2710',
        decode: (p) => decodeBmsPackVoltages(p)?.halfPackBV,
        format: (v) => '${_fixed(v, 1)} V',
      ),
      b.signal<int>(
        VehicleSignalIds.cellVoltageMin,
        label: 'Cell voltage min',
        confidence: VehicleDataConfidence.plausible,
        source: 'BMS 1E34',
        decode: decodeBmsCellVoltageMv,
        format: (v) => '${_fixed(v / 1000, 3)} V',
      ),
      b.signal<int>(
        VehicleSignalIds.cellVoltageMax,
        label: 'Cell voltage max',
        confidence: VehicleDataConfidence.plausible,
        source: 'BMS 1E33',
        decode: decodeBmsCellVoltageMv,
        format: (v) => '${_fixed(v / 1000, 3)} V',
      ),
      b.signal<int>(
        VehicleSignalIds.cellSocMin,
        label: 'Cell state of charge min',
        confidence: VehicleDataConfidence.plausible,
        source: 'BMS 1E2D',
        decode: decodeBmsCellSocPercent,
        format: (v) => '$v %',
      ),
      b.signal<int>(
        VehicleSignalIds.cellSocMax,
        label: 'Cell state of charge max',
        confidence: VehicleDataConfidence.plausible,
        source: 'BMS 1E2C',
        decode: decodeBmsCellSocPercent,
        format: (v) => '$v %',
      ),
      b.signal<List<double>>(
        VehicleSignalIds.moduleVoltages,
        id: VehicleDataRowId.moduleVoltages,
        label: 'Module voltages',
        confidence: VehicleDataConfidence.plausible,
        source: 'BMS 2711',
        decode: decodeBmsModuleVoltages,
        format: _moduleVoltagesText,
        series: (v) => v,
      ),
    ]),
    VehicleDataGroup('Charging', [
      b.signal<double>(
        VehicleSignalIds.chargePower,
        label: 'Charging power (now)',
        confidence: VehicleDataConfidence.verified,
        source: 'Gateway 0311',
        decode: decodeChargePowerKw,
        format: (v) => '${_fixed(v, 1)} kW',
      ),
      b.chargePowerMax(),
      b.signal<int>(
        VehicleSignalIds.chargeOut,
        label: 'Charge taken out (cycle)',
        confidence: VehicleDataConfidence.plausible,
        source: 'BMS 0586',
        decode: decodeBmsChargeCounterAs,
        format: (v) => '${_fixed(v / 3600, 1)} Ah',
      ),
      b.signal<int>(
        VehicleSignalIds.chargeIn,
        label: 'Charge put in (cycle)',
        confidence: VehicleDataConfidence.plausible,
        source: 'BMS 0587 (charging and recuperation)',
        decode: decodeBmsChargeCounterAs,
        format: (v) => '${_fixed(v / 3600, 1)} Ah',
      ),
      b.signal<int>(
        VehicleSignalIds.netCharge,
        label: 'Net charge (cycle)',
        confidence: VehicleDataConfidence.plausible,
        source: 'BMS 0588',
        decode: decodeBmsNetChargeAs,
        format: (v) => '${_signed(v / 3600, 1)} Ah',
      ),
    ]),
    VehicleDataGroup('12 V battery', [
      ...b.battery12v(info.battery12v),
      b.signal<double>(
        VehicleSignalIds.hcp1Voltage,
        label: 'Voltage, HCP1',
        confidence: VehicleDataConfidence.candidate,
        source: 'HCP1 2008',
        decode: decodeHcp1SupplyVoltageV,
        format: (v) => '${_fixed(v, 1)} V',
      ),
    ]),
    VehicleDataGroup('Tyres', [
      for (final quantity in tyreQuantities) _tyreRow(quantity, info),
    ]),
  ];
}

String _fixed(num value, int digits) {
  final text = value.toStringAsFixed(digits);
  return text.startsWith('-') && double.parse(text) == 0
      ? text.substring(1)
      : text;
}

String _signed(num value, int digits) {
  final text = _fixed(value, digits);
  return text.startsWith('-') || double.parse(text) == 0 ? text : '+$text';
}

String _tempPairText(({int firstC, int secondC}) pair) =>
    '${pair.firstC} / ${pair.secondC} °C';

String _moduleVoltagesText(List<double> voltages) {
  final lowest = voltages.reduce((a, b) => a < b ? a : b);
  final highest = voltages.reduce((a, b) => a > b ? a : b);
  final spreadMv = ((highest - lowest) * 1000).round();
  return 'min ${_fixed(lowest, 3)} V, max ${_fixed(highest, 3)} V, '
      'spread $spreadMv mV';
}

VehicleDataRow _tyreRow(ReadingQuantity quantity, LiveVehicleInfo info) {
  final held = info.tyreValues[quantity];
  return VehicleDataRow(
    label: quantity.label,
    confidence: VehicleDataConfidence.verified,
    source: 'Tyre monitor 2218A0-2218A3',
    valueText: held == null
        ? null
        : quantity.unit == 'bar'
        ? '${_fixed(displayTyrePressureBar(held.value), 1)} bar'
        : '${held.value.round()} ${quantity.unit}',
    receivedAt: held?.at,
  );
}

class _RowBuilder {
  _RowBuilder(this.snapshot, this.now);

  final VehicleDataSnapshot snapshot;
  final DateTime now;

  bool _isStale(String signalId, DateTime receivedAt) {
    final interval = snapshot.plannedIntervals[signalId];
    return interval != null &&
        now.difference(receivedAt) > interval * liveFreshnessIntervals;
  }

  /// The receive time of the oldest of [inputs], each a signal id with
  /// the receive time of its sample.
  DateTime _oldest(List<(String, DateTime)> inputs) =>
      inputs.map((input) => input.$2).reduce((a, b) => a.isBefore(b) ? a : b);

  bool _anyStale(List<(String, DateTime)> inputs) =>
      inputs.any((input) => _isStale(input.$1, input.$2));

  VehicleDataRow _unread(
    String label,
    VehicleDataConfidence confidence,
    String source, {
    VehicleDataRowId? id,
  }) => VehicleDataRow(
    id: id,
    label: label,
    confidence: confidence,
    source: source,
  );

  /// A row decoded from [signalId]'s held payload; unread while there is
  /// none or [decode] rejects it.
  VehicleDataRow signal<T extends Object>(
    String signalId, {
    VehicleDataRowId? id,
    required String label,
    required VehicleDataConfidence confidence,
    required String source,
    required T? Function(Uint8List payload) decode,
    required String Function(T value) format,
    List<double> Function(T value)? series,
  }) {
    final sample = snapshot.samples[signalId];
    final value = sample == null ? null : decode(sample.payload);
    if (sample == null || value == null) {
      return _unread(label, confidence, source, id: id);
    }
    return VehicleDataRow(
      id: id,
      label: label,
      confidence: confidence,
      source: source,
      valueText: format(value),
      receivedAt: sample.receivedAt,
      stale: _isStale(signalId, sample.receivedAt),
      series: series?.call(value),
    );
  }

  VehicleDataRow hvCurrent() {
    const label = 'HV current';
    const source = 'derived from BMS 0588';
    final current = snapshot.hvCurrent;
    if (current == null) {
      return _unread(label, VehicleDataConfidence.plausible, source);
    }
    return VehicleDataRow(
      label: label,
      confidence: VehicleDataConfidence.plausible,
      source: source,
      valueText: '${_signed(current.amperes, 1)} A',
      receivedAt: current.at,
      stale: _isStale(VehicleSignalIds.netCharge, current.at),
    );
  }

  /// The HV power from the held current and pack voltage; its age is that
  /// of the older of the two.
  VehicleDataRow hvPower() {
    const label = 'HV power';
    const source = 'derived from BMS 0588 and 2710';
    final current = snapshot.hvCurrent;
    final pack = snapshot.samples[VehicleSignalIds.packVoltages];
    final totalV = pack == null
        ? null
        : decodeBmsPackVoltages(pack.payload)?.totalV;
    if (current == null || pack == null || totalV == null) {
      return _unread(
        label,
        VehicleDataConfidence.plausible,
        source,
        id: VehicleDataRowId.hvPower,
      );
    }
    final inputs = [
      (VehicleSignalIds.netCharge, current.at),
      (VehicleSignalIds.packVoltages, pack.receivedAt),
    ];
    return VehicleDataRow(
      id: VehicleDataRowId.hvPower,
      label: label,
      confidence: VehicleDataConfidence.plausible,
      source: source,
      valueText: '${_signed(current.amperes * totalV / 1000, 1)} kW',
      receivedAt: _oldest(inputs),
      stale: _anyStale(inputs),
    );
  }

  /// The predicted maximum charging power from the held samples, by the
  /// same rule as the live estimate ([estimateChargePowerMax]); its age is
  /// that of the oldest sample it was computed from.
  VehicleDataRow chargePowerMax() {
    const label = 'Max. charging power (predicted)';
    const confidence = VehicleDataConfidence.estimate;
    final raw = snapshot.samples[VehicleSignalIds.chargePowerMaxRaw];
    final energy = snapshot.samples[VehicleSignalIds.gatewayEnergy];
    final temp = snapshot.samples[VehicleSignalIds.batteryTemp];
    final energyWh = energy == null
        ? null
        : decodeStoredEnergyWh(energy.payload);
    final tempC = temp == null ? null : decodeBatteryTempC(temp.payload);
    final estimate = estimateChargePowerMax(
      bms06c7Payload: raw?.payload,
      storedEnergyWh: energyWh,
      batteryTempC: tempC,
    );
    if (estimate == null) {
      return _unread(label, confidence, 'estimate from BMS 06C7');
    }
    final (source, inputs) = switch (estimate.source) {
      ChargePowerMaxSource.bms06c7 => (
        'estimate from BMS 06C7',
        [(VehicleSignalIds.chargePowerMaxRaw, raw!.receivedAt)],
      ),
      ChargePowerMaxSource.energyTempModel => (
        'estimate from gateway 2AB8 and BMS 1E10',
        [
          (VehicleSignalIds.gatewayEnergy, energy!.receivedAt),
          (VehicleSignalIds.batteryTemp, temp!.receivedAt),
        ],
      ),
    };
    return VehicleDataRow(
      label: label,
      confidence: confidence,
      source: source,
      valueText: '${estimate.kw} kW',
      receivedAt: _oldest(inputs),
      stale: _anyStale(inputs),
    );
  }

  List<VehicleDataRow> battery12v(
    ({Battery12vReading reading, DateTime at})? held,
  ) {
    const confidence = VehicleDataConfidence.plausible;
    const source = 'Gateway 2AF7';
    VehicleDataRow row(String label, String Function(Battery12vReading) text) =>
        held == null
        ? _unread(label, confidence, source)
        : VehicleDataRow(
            label: label,
            confidence: confidence,
            source: source,
            valueText: text(held.reading),
            receivedAt: held.at,
            stale: _isStale(VehicleSignalIds.battery12v, held.at),
          );
    return [
      row('Voltage', (r) => '${_fixed(r.voltageV, 2)} V'),
      row('Current', (r) => '${_signed(r.currentA, 2)} A'),
      row('State of charge', (r) => '${r.socPercent} %'),
    ];
  }
}
