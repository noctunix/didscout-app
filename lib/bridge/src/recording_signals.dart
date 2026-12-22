/// What a recording reads and from which module: the fixed live signals,
/// the on-demand signals of the vehicle data page and the module setups
/// they need. Imported only by `recording_controller.dart` and its `src/`
/// siblings.
library;

import 'package:obdbridge/obdbridge.dart';

import '../../capture/vehicle_data.dart';
import '../../discovery/did_order.dart' show finDid;
import '../../discovery/probe.dart' show signalIdFor;
import '../../settings/app_settings.dart';

/// The 29-bit module this app's fixed plan reads: ECU address `04`.
const String module7RequestHeader = '18DA04F1';
const String module7ResponseHeader = '18DAF104';

/// The 29-bit module carrying the odometer DID: ECU address `06`.
const String module8RequestHeader = '18DA06F1';
const String module8ResponseHeader = '18DAF106';

/// The 11-bit module this app's fixed plan reads.
const String module6RequestHeader = '710';
const String module6ResponseHeader = '77A';

/// The HV battery management ECU, under the module id discovery's vag29
/// inventory gives it, so its discovered DIDs dedupe onto the fixed steps.
const String bmsModuleId = 'vag29-7B';
const String bmsRequestHeader = '17FC007B';
const String bmsResponseHeader = '17FE007B';

/// How often the gateway's 12 V battery DID `2AF7` (voltage, current,
/// state of charge) is read: fresh enough for its live tile, still a
/// negligible load.
const int _battery12vIntervalMs = 60000;
const String battery12vSignalId = VehicleSignalIds.battery12v;
const String battery12vCommand = '222AF7';

/// The single read of the vehicle identification number a recording makes:
/// [finDid] on the gateway.
const String finCommand = '22$finDid';
final String finSignalId = signalIdFor('module6', finCommand);

/// The tyre pressure monitor. It answers diagnostics only in windows: one
/// opens for about one probe in five, at any speed, and closes once the
/// ECU has not been addressed for about 1.5 s. A request it leaves
/// unanswered keeps it silent for at least 40 s more. So nothing but
/// [tyresProbeSignalId] (every [_tyresProbeIntervalMs]) addresses it until
/// the probe is answered; then [tyresHoldCommands] keep the window open,
/// each queued the moment the previous one answered, as priority
/// one-shots: queued behind the discovery backlog they arrived 9-44 s late
/// and found the ECU silent again.
const String tyresModuleId = 'tyres';
const String tyresRequestHeader = '70B';
const String tyresResponseHeader = '775';
const int _tyresProbeIntervalMs = 120000;

/// Adapter timing for the tyre module: adaptive timing off and a reply
/// timeout of 0x7D x 4 ms = 500 ms. Adaptive timing trims the wait to what
/// the fast ECUs need, about 140 ms per NO DATA on every module, while the
/// tyre module takes longer for the first request of a visit than for the
/// ones right after it. obdbridge restores the init timing for the next
/// module.
const List<String> _tyresTiming = ['ATAT0', 'ATST7D'];
const String tyresProbeSignalId = VehicleSignalIds.tyreProbe;
const String tyresProbeCommand = '2218A0';

/// Module id of the reads that hold a tyre window open: the tyre ECU's
/// headers without [_tyresTiming]. Inside a window it answers within about
/// 40 ms, and the probe's timing would add 500 ms to every read.
const String tyresHoldModuleId = 'tyresHold';

/// The four sensor slots' reads that hold a tyre window open, by signal id,
/// in the order they take turns.
const Map<String, String> tyresHoldCommands = {
  'tyresHold_2218a1': '2218A1',
  'tyresHold_2218a2': '2218A2',
  'tyresHold_2218a3': '2218A3',
  'tyresHold_2218a0': '2218A0',
};

/// Every tyre read's command by signal id.
const Map<String, String> tyresCommands = {
  tyresProbeSignalId: tyresProbeCommand,
  ...tyresHoldCommands,
};

/// Added to [AppSettings.readTimeoutMs] for [bmsModuleId]'s own read
/// deadline: recordings show this BMS still answering NRC `0x78`
/// (responsePending) a second time right at the plan's own deadline,
/// i.e. extending ISO 14229-2's P2* past what every other module needs.
/// A starting value, not yet measured against a worse real-world case.
const int _bmsReadDeadlineExtraMs = 10000;

/// A fixed plan step whose answer is also decoded live, keyed by its own
/// [ObdStepMessage.signalId] — used to plan it and to decode
/// [ObdBridge.liveState]'s cached attempts back into a [LiveVehicleInfo]
/// during a recording.
class LiveSignalSpec {
  const LiveSignalSpec(
    this.moduleId,
    this.command,
    this.responseHeader, [
    this.intervalMs,
  ]);
  final String moduleId;
  final String command;
  final String responseHeader;

  /// Planned read interval; null for the speed step, which follows
  /// [AppSettings.speedPollIntervalMs].
  final int? intervalMs;

  int plannedIntervalMs(AppSettings settings) =>
      intervalMs ?? settings.speedPollIntervalMs;

  Duration freshnessWindow(AppSettings settings) => Duration(
    milliseconds: (plannedIntervalMs(settings) * liveFreshnessIntervals)
        .round(),
  );
}

/// Planned in every mode: the speed because discovery is motion-aware and
/// needs it even in [RecordingMode.scoutOnly]; energy, range, odometer,
/// outside temperature, battery temperature, charging power and the
/// predicted maximum charging power because they are what readings typed
/// off the vehicle's displays are checked against; the 12 V battery for
/// its own tile; the battery management's net charge counter, whose
/// differences give the HV current on the vehicle data page, and its
/// internal state of charge, which with that counter gives the pack's
/// capacity. The page's other values are read on demand, see
/// [onDemandSignals].
const Map<String, LiveSignalSpec> liveSignalSpecs = {
  VehicleSignalIds.speed: LiveSignalSpec(
    'module7',
    '22F40D',
    module7ResponseHeader,
  ),
  VehicleSignalIds.gatewayEnergy: LiveSignalSpec(
    'module6',
    '222AB8',
    module6ResponseHeader,
    15000,
  ),
  VehicleSignalIds.range: LiveSignalSpec(
    'module6',
    '222AB6',
    module6ResponseHeader,
    60000,
  ),
  VehicleSignalIds.odometer: LiveSignalSpec(
    'module8',
    '22F4A6',
    module8ResponseHeader,
    60000,
  ),
  VehicleSignalIds.outsideTemp: LiveSignalSpec(
    'module7',
    '22F446',
    module7ResponseHeader,
    60000,
  ),
  VehicleSignalIds.chargePower: LiveSignalSpec(
    'module6',
    '220311',
    module6ResponseHeader,
    10000,
  ),
  VehicleSignalIds.batteryTemp: LiveSignalSpec(
    bmsModuleId,
    '221E10',
    bmsResponseHeader,
    30000,
  ),
  VehicleSignalIds.soc0319: LiveSignalSpec(
    bmsModuleId,
    '220319',
    bmsResponseHeader,
    30000,
  ),
  VehicleSignalIds.soc0340: LiveSignalSpec(
    bmsModuleId,
    '220340',
    bmsResponseHeader,
    30000,
  ),
  tyresProbeSignalId: LiveSignalSpec(
    tyresModuleId,
    tyresProbeCommand,
    tyresResponseHeader,
    _tyresProbeIntervalMs,
  ),
  VehicleSignalIds.chargePowerMaxRaw: LiveSignalSpec(
    bmsModuleId,
    '2206C7',
    bmsResponseHeader,
    30000,
  ),
  battery12vSignalId: LiveSignalSpec(
    'module6',
    battery12vCommand,
    module6ResponseHeader,
    _battery12vIntervalMs,
  ),
  VehicleSignalIds.netCharge: LiveSignalSpec(
    bmsModuleId,
    '220588',
    bmsResponseHeader,
    30000,
  ),
  VehicleSignalIds.internalSoc: LiveSignalSpec(
    bmsModuleId,
    '22271D',
    bmsResponseHeader,
    60000,
  ),
};

/// The rear motor ECU, under the module id discovery gives it. Same ECU as
/// [module8RequestHeader]'s `module8`.
const String _rearMotorModuleId = 'motor-rear';

/// The front motor ECU, under the module id discovery gives it.
const String _frontMotorModuleId = 'motor-front';
const String _frontMotorRequestHeader = '18DA07F1';
const String _frontMotorResponseHeader = '18DAF107';

/// The high-voltage charger, under the module id discovery gives it.
const String _hcp1ModuleId = 'hcp1';
const String _hcp1RequestHeader = '18DA0FF1';
const String _hcp1ResponseHeader = '18DAF10F';

/// Request and response header of each module [onDemandSignals] reads, in
/// the order the signals are queued.
const Map<String, ({String request, String response})> onDemandModuleHeaders = {
  bmsModuleId: (request: bmsRequestHeader, response: bmsResponseHeader),
  _rearMotorModuleId: (
    request: module8RequestHeader,
    response: module8ResponseHeader,
  ),
  _frontMotorModuleId: (
    request: _frontMotorRequestHeader,
    response: _frontMotorResponseHeader,
  ),
  _hcp1ModuleId: (request: _hcp1RequestHeader, response: _hcp1ResponseHeader),
};

/// A read queued only while the vehicle data page is open.
class OnDemandSignal {
  const OnDemandSignal(
    this.moduleId,
    this.command,
    this.responseHeader, {
    this.fast = false,
  });
  final String moduleId;
  final String command;
  final String responseHeader;

  /// Whether every refresh tick reads it, not only every
  /// [vehicleDataFullEveryTicks]th.
  final bool fast;
}

/// How often the vehicle data page refreshes its fast signals while open;
/// also the planned interval those signals are judged stale by.
const Duration vehicleDataFastInterval = Duration(seconds: 10);

/// The planned interval of the slow signals, which only every
/// [vehicleDataFullEveryTicks]th refresh reads.
const Duration vehicleDataSlowInterval = Duration(seconds: 60);

const int vehicleDataFullEveryTicks = 6;

/// How long a manual refresh counts as pending without all its results.
const Duration defaultVehicleDataRefreshTimeout = Duration(seconds: 15);

/// The signals read as priority one-shots while the vehicle data page is
/// open, by signal id. The reads of one module are adjacent, so a batch
/// costs one module switch per module. The net charge counter is also a
/// fixed step; here it gets the finer resolution the HV current needs.
const Map<String, OnDemandSignal> onDemandSignals = {
  VehicleSignalIds.netCharge: OnDemandSignal(
    bmsModuleId,
    '220588',
    bmsResponseHeader,
    fast: true,
  ),
  VehicleSignalIds.energy: OnDemandSignal(
    bmsModuleId,
    '22271A',
    bmsResponseHeader,
    fast: true,
  ),
  VehicleSignalIds.packVoltages: OnDemandSignal(
    bmsModuleId,
    '222710',
    bmsResponseHeader,
    fast: true,
  ),
  VehicleSignalIds.chargeOut: OnDemandSignal(
    bmsModuleId,
    '220586',
    bmsResponseHeader,
  ),
  VehicleSignalIds.chargeIn: OnDemandSignal(
    bmsModuleId,
    '220587',
    bmsResponseHeader,
  ),
  VehicleSignalIds.usableCapacity: OnDemandSignal(
    bmsModuleId,
    '22271B',
    bmsResponseHeader,
  ),
  VehicleSignalIds.internalSoc: OnDemandSignal(
    bmsModuleId,
    '22271D',
    bmsResponseHeader,
  ),
  VehicleSignalIds.moduleVoltages: OnDemandSignal(
    bmsModuleId,
    '222711',
    bmsResponseHeader,
  ),
  VehicleSignalIds.tempPairA: OnDemandSignal(
    bmsModuleId,
    '222705',
    bmsResponseHeader,
  ),
  VehicleSignalIds.tempPairB: OnDemandSignal(
    bmsModuleId,
    '222713',
    bmsResponseHeader,
  ),
  VehicleSignalIds.moduleTempMax: OnDemandSignal(
    bmsModuleId,
    '221E0E',
    bmsResponseHeader,
  ),
  VehicleSignalIds.moduleTempMin: OnDemandSignal(
    bmsModuleId,
    '221E0F',
    bmsResponseHeader,
  ),
  VehicleSignalIds.cellVoltageMax: OnDemandSignal(
    bmsModuleId,
    '221E33',
    bmsResponseHeader,
  ),
  VehicleSignalIds.cellVoltageMin: OnDemandSignal(
    bmsModuleId,
    '221E34',
    bmsResponseHeader,
  ),
  VehicleSignalIds.cellSocMax: OnDemandSignal(
    bmsModuleId,
    '221E2C',
    bmsResponseHeader,
  ),
  VehicleSignalIds.cellSocMin: OnDemandSignal(
    bmsModuleId,
    '221E2D',
    bmsResponseHeader,
  ),
  VehicleSignalIds.rearMotorRpm: OnDemandSignal(
    _rearMotorModuleId,
    '221050',
    module8ResponseHeader,
    fast: true,
  ),
  VehicleSignalIds.rearMotorTorque: OnDemandSignal(
    _rearMotorModuleId,
    '220364',
    module8ResponseHeader,
    fast: true,
  ),
  VehicleSignalIds.frontMotorDistance: OnDemandSignal(
    _frontMotorModuleId,
    '22086D',
    _frontMotorResponseHeader,
  ),
  VehicleSignalIds.hcp1Voltage: OnDemandSignal(
    _hcp1ModuleId,
    '222008',
    _hcp1ResponseHeader,
  ),
};

ObdModuleMessage bmsModule(AppSettings settings) => ObdModuleMessage(
  moduleId: bmsModuleId,
  protocol: ObdProtocol.twentyNineBitCan.wireValue,
  setup: buildModuleSetupCommands(
    protocol: ObdProtocol.twentyNineBitCan,
    requestHeader: bmsRequestHeader,
    responseHeader: bmsResponseHeader,
  ),
  readDeadlineMs: settings.readTimeoutMs + _bmsReadDeadlineExtraMs,
);

ObdModuleMessage tyresModule() => ObdModuleMessage(
  moduleId: tyresModuleId,
  protocol: ObdProtocol.elevenBitCan.wireValue,
  setup: [
    ...buildModuleSetupCommands(
      protocol: ObdProtocol.elevenBitCan,
      requestHeader: tyresRequestHeader,
      responseHeader: tyresResponseHeader,
    ),
    ..._tyresTiming,
  ],
  exemptFromQuietBackoff: true,
);

ObdModuleMessage tyresHoldModule() => ObdModuleMessage(
  moduleId: tyresHoldModuleId,
  protocol: ObdProtocol.elevenBitCan.wireValue,
  setup: buildModuleSetupCommands(
    protocol: ObdProtocol.elevenBitCan,
    requestHeader: tyresRequestHeader,
    responseHeader: tyresResponseHeader,
  ),
  exemptFromQuietBackoff: true,
);
