/// Decodes one [ObdBridge.liveState] snapshot of a recording's live
/// signals into the values the tiles show. Imported only by
/// `recording_controller.dart` and its `src/` siblings.
library;

import 'dart:typed_data';

import 'package:obdbridge/obdbridge.dart';

import '../../capture/grouped_reads.dart';
import '../../capture/isotp.dart';
import '../../capture/readings.dart';
import '../../capture/vehicle_data.dart';
import '../../settings/app_settings.dart';
import 'recording_plan.dart';
import 'recording_signals.dart';

/// One live signal's positive payload as received, however old.
typedef LiveSample = ({
  String signalId,
  Uint8List payload,
  DateTime receivedAt,
});

/// What [decodeLiveState] made of one snapshot.
class DecodedLiveState {
  const DecodedLiveState({
    required this.samples,
    required this.speedReadAt,
    required this.newSpeedReadAt,
    required this.speedKmh,
    required this.odometerKm,
    required this.outsideTempC,
    required this.rangeKm,
    required this.storedEnergyWh,
    required this.batteryTempC,
    required this.chargePowerKw,
    required this.chargePowerReadAt,
    required this.socBms0319Percent,
    required this.socBms0340Percent,
    required this.chargePowerMax,
    required this.battery12v,
  });

  /// Every positive payload of the snapshot in exchange order, whatever
  /// its age.
  final List<LiveSample> samples;

  /// When the speed exchange behind [speedKmh] was received; the previous
  /// one when this snapshot has no fresh speed payload.
  final DateTime? speedReadAt;

  /// The reception time of a speed reading not seen before, or null when
  /// this snapshot brought none.
  final DateTime? newSpeedReadAt;
  final int? speedKmh;
  final double? odometerKm;
  final int? outsideTempC;
  final int? rangeKm;
  final int? storedEnergyWh;
  final double? batteryTempC;
  final double? chargePowerKw;

  /// When the exchange behind [chargePowerKw] was received; null with it.
  final DateTime? chargePowerReadAt;
  final int? socBms0319Percent;
  final int? socBms0340Percent;
  final ({int kw, ChargePowerMaxSource source})? chargePowerMax;

  /// The 12 V battery state of the snapshot, however old.
  final ({Battery12vReading reading, DateTime at})? battery12v;

  /// The live info of this snapshot, with the 12 V battery state and the
  /// tyre values [battery12v] and [tyreValues] held by the caller.
  LiveVehicleInfo toInfo({
    required ({Battery12vReading reading, DateTime at})? battery12v,
    required Map<ReadingQuantity, ({num value, DateTime at})> tyreValues,
  }) => LiveVehicleInfo(
    speedKmh: speedKmh,
    odometerKm: odometerKm,
    outsideTempC: outsideTempC,
    rangeKm: rangeKm,
    storedEnergyWh: storedEnergyWh,
    batteryTempC: batteryTempC,
    chargePowerKw: chargePowerKw,
    socBms0319Percent: socBms0319Percent,
    socBms0340Percent: socBms0340Percent,
    chargePowerMaxEstimateKw: chargePowerMax?.kw,
    chargePowerMaxSource: chargePowerMax?.source,
    battery12v: battery12v,
    tyreValues: tyreValues,
  );
}

/// Decodes the [exchanges] of a live-state snapshot received at [now].
///
/// A value only counts while it was received within its step's
/// [LiveSignalSpec.freshnessWindow] under [settings]; an older one, or one
/// without a receive time, is left null. The 12 V battery's is exempt, and
/// every positive payload is returned in [DecodedLiveState.samples]
/// regardless of age. An exchange of a [groupableBmsReads] request is split
/// into its members, whether or not the plan carries it; when a signal is
/// answered twice, the later reception wins and the earlier of a tie stays.
/// [previousSpeedReadAt] is the reception time of the speed reading decoded
/// by the snapshot before.
DecodedLiveState decodeLiveState(
  List<ObdSignalExchangeMessage> exchanges, {
  required DateTime now,
  required AppSettings settings,
  required DateTime? previousSpeedReadAt,
}) {
  int? speedKmh;
  double? odometerKm;
  int? outsideTempC;
  int? rangeKm;
  int? storedEnergyWh;
  double? batteryTempC;
  double? chargePowerKw;
  DateTime? chargePowerReadAt;
  int? socBms0319Percent;
  int? socBms0340Percent;
  Uint8List? bms06c7Payload;
  DateTime? newSpeedReadAt;
  ({Battery12vReading reading, DateTime at})? battery12v;
  final samples = <LiveSample>[];
  final acceptedAt = <String, DateTime>{};
  var speedReadAt = previousSpeedReadAt;

  // The one place a live signal's payload is taken in, whether it came
  // from its own read or out of a grouped one.
  void accept(String signalId, Uint8List payload, DateTime receivedAt) {
    final previousAt = acceptedAt[signalId];
    if (previousAt != null && !receivedAt.isAfter(previousAt)) return;
    acceptedAt[signalId] = receivedAt;
    samples.add((signalId: signalId, payload: payload, receivedAt: receivedAt));
    if (signalId != battery12vSignalId &&
        now.difference(receivedAt) >
            liveSignalSpecs[signalId]!.freshnessWindow(settings)) {
      return;
    }
    switch (signalId) {
      case VehicleSignalIds.speed:
        speedKmh = decodeSpeedKmh(payload);
        if (receivedAt != speedReadAt) newSpeedReadAt = receivedAt;
        speedReadAt = receivedAt;
      case VehicleSignalIds.outsideTemp:
        outsideTempC = decodeOutsideTempC(payload);
      case VehicleSignalIds.odometer:
        odometerKm = decodeOdometerKm(payload);
      case VehicleSignalIds.range:
        rangeKm = decodeRangeKm(payload);
      case VehicleSignalIds.gatewayEnergy:
        storedEnergyWh = decodeStoredEnergyWh(payload);
      case VehicleSignalIds.chargePower:
        chargePowerKw = decodeChargePowerKw(payload);
        chargePowerReadAt = chargePowerKw == null ? null : receivedAt;
      case VehicleSignalIds.batteryTemp:
        batteryTempC = decodeBatteryTempC(payload);
      case VehicleSignalIds.soc0319:
        final soc = decodeBmsSocPercent0319(payload);
        socBms0319Percent = soc == null ? null : displaySocPercent(soc);
      case VehicleSignalIds.soc0340:
        final soc = decodeBmsSocPercent0340(payload);
        socBms0340Percent = soc == null ? null : displaySocPercent(soc);
      case VehicleSignalIds.chargePowerMaxRaw:
        bms06c7Payload = payload;
      case battery12vSignalId:
        if (decodeBattery12v(payload) case final reading?) {
          battery12v = (reading: reading, at: receivedAt);
        }
    }
  }

  for (final exchange in exchanges) {
    final raw = exchange.rawResponseText;
    final receivedAtEpochMs = exchange.receivedAtEpochMs;
    if (exchange.transport != ObdTransportStatusMessage.ok ||
        raw == null ||
        receivedAtEpochMs == null) {
      continue;
    }
    final receivedAt = DateTime.fromMillisecondsSinceEpoch(receivedAtEpochMs);
    if (groupableBmsReadsBySignalId[exchange.signalId] case final read?) {
      final payloads = splitGroupedReadReply(
        command: read.command,
        response: raw,
        responseHeader: read.responseHeader,
        lengths: bmsReplyLengths,
      );
      if (payloads == null) continue;
      for (final member in read.members) {
        if (liveSignalSpecs.containsKey(member.signalId)) {
          accept(member.signalId, payloads[member.did]!, receivedAt);
        }
      }
      continue;
    }
    final spec = liveSignalSpecs[exchange.signalId];
    if (spec == null) continue;
    final payload = decodePositivePayload(
      spec.command,
      raw,
      spec.responseHeader,
    );
    if (payload != null) accept(exchange.signalId, payload, receivedAt);
  }

  final chargePowerMax = estimateChargePowerMax(
    bms06c7Payload: bms06c7Payload,
    storedEnergyWh: storedEnergyWh,
    batteryTempC: batteryTempC,
  );
  return DecodedLiveState(
    samples: samples,
    speedReadAt: speedReadAt,
    newSpeedReadAt: newSpeedReadAt,
    speedKmh: speedKmh,
    odometerKm: odometerKm,
    outsideTempC: outsideTempC,
    rangeKm: rangeKm,
    storedEnergyWh: storedEnergyWh,
    batteryTempC: batteryTempC,
    chargePowerKw: chargePowerKw,
    chargePowerReadAt: chargePowerReadAt,
    socBms0319Percent: socBms0319Percent,
    socBms0340Percent: socBms0340Percent,
    chargePowerMax: chargePowerMax,
    battery12v: battery12v,
  );
}
