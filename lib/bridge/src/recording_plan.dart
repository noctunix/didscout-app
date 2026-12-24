/// The recording plan sent to native: the fixed steps, the grouped BMS
/// reads, the profile and discovered reads, the one-shot batches built for
/// discovery and the sidecar's plan line. Imported only by
/// `recording_controller.dart` and its `src/` siblings.
library;

import 'dart:math' show max, min;

import 'package:obdbridge/obdbridge.dart';

import '../../capture/grouped_reads.dart';
import '../../discovery/did_order.dart' show isUnreadableDid;
import '../../discovery/did_stability.dart';
import '../../discovery/discovery_engine.dart' show maxDidsPerGroupedRead;
import '../../discovery/discovery_plan.dart';
import '../../discovery/discovery_state.dart';
import '../../discovery/phase_focus.dart' show EcuDidRead;
import '../../discovery/probe.dart' show ProbeModule, ProbeStep, signalIdFor;
import '../../settings/app_settings.dart';
import '../vag_ppe_plan_data.dart';
import 'gated_groups.dart';
import 'recording_signals.dart';

/// Cap on the adapter's raw reply text per read. A full ISO 15765-2
/// payload of 4095 bytes is one first frame (6 data bytes) plus 585
/// consecutive frames; with `ATH1 ATS0` each printed line is at most 8
/// header digits and 16 frame digits plus CR = 25 characters, so 586 lines
/// stay below 15 kB. 24 KiB leaves room for a stray LF and spaces.
const int _maxResponseBytes = 24 * 1024;

/// How often [bmsModuleId]'s DID `06C8` is read -- a fixed step for
/// curve-fitting while charging, not decoded for a live tile.
const int _bmsExtraDidIntervalMs = 30000;

/// [bmsModuleId] DIDs read as fixed steps every [_bmsExtraDidIntervalMs].
const List<String> _bmsExtraDids = ['06C8'];

const List<String> _adapterInitCommands = [
  'ATZ',
  'ATE0',
  'ATL0',
  'ATS0',
  'ATH1',
];

/// The response timeout the plan sets when
/// [AppSettings.adapterResponseTimeoutMs] is unset: 0x19 x 4 ms = 100 ms,
/// what a NO DATA takes with the OBDLink CX's own default. obdbridge
/// restores the init's timing after a gated group's first-read timing, and
/// without an `ATST` in init it restores the ELM327 default `ATST32`, with
/// which every NO DATA and every reply of unknown length waits about
/// 100 ms longer.
const String _defaultAdapterResponseTimeout = 'ATST19';

/// [_adapterInitCommands] plus the `ATST` command for
/// [AppSettings.adapterResponseTimeoutMs], else
/// [_defaultAdapterResponseTimeout] -- used for both the plan's `init` and
/// `resync` sequences.
List<String> _adapterSequence(AppSettings settings) => [
  ..._adapterInitCommands,
  settings.adapterResponseTimeoutCommand ?? _defaultAdapterResponseTimeout,
];

/// The generator's own default survey interval in `vag_ppe_plan_data.dart`
/// (the interval most of that file's exploratory DIDs carry) — the only
/// value [AppSettings.surveyIntervalMs] is allowed to override; DIDs
/// generated with a different (watch/once) interval are left alone.
const int _generatedSurveyIntervalMs = 180000;

/// Floor of one recurring read's cost: about one physical read over a BLE
/// adapter on 11-bit or 29-bit CAN, measured.
const int _minReadCostMs = 150;

/// Share of the read time, in percent, the survey reads may take at most:
/// the rest stays with the fixed steps and with discovery. The poller
/// serves every due survey read, so what the survey gets discovery loses.
const int _maxSurveyReadPercent = 15;

/// How far, as a fraction of the survey round, each recording starts the
/// round after the one before it: the fractional part of the golden ratio,
/// which keeps the starts of any run of recordings evenly apart.
const double _surveyStartStep = 0.6180339887498949;

/// One planned ReadDataByIdentifier request carrying several of
/// [bmsModuleId]'s fixed DIDs, which replaces their single-DID steps.
class GroupedRead {
  const GroupedRead({required this.intervalMs, required this.members});

  final int intervalMs;

  /// The DIDs requested, in request order, with the signal id each one has
  /// as a single-DID step.
  final List<({String did, String signalId})> members;

  String get command => '22${members.map((member) => member.did).join()}';

  String get signalId => signalIdFor(bmsModuleId, command);

  String get responseHeader => bmsResponseHeader;
}

/// Whether discovery has calibrated [bmsModuleId]'s ECU for grouped reads.
/// Discovery keys it by module id; an entry stored under another id is
/// found by its request header.
bool _bmsSupportsGroupedReads(DiscoveryState discoveryState) {
  final ecu =
      discoveryState.ecus[bmsModuleId] ??
      discoveryState.ecus.values
          .where((ecu) => ecu.requestHeader == bmsRequestHeader)
          .firstOrNull;
  return ecu?.multiDid == MultiDidSupport.supported;
}

/// The grouped reads [bmsModuleId]'s fixed steps are planned as, empty
/// unless [AppSettings.groupBmsReads] is on and [discoveryState] has the
/// ECU calibrated as [MultiDidSupport.supported]; otherwise
/// [groupableBmsReads].
List<GroupedRead> bmsGroupedReads(
  AppSettings settings,
  DiscoveryState discoveryState,
) => settings.groupBmsReads && _bmsSupportsGroupedReads(discoveryState)
    ? groupableBmsReads
    : const [];

/// The grouped reads [bmsModuleId]'s fixed steps would be planned as,
/// whatever the settings and the ECU's calibration.
///
/// The steps of one interval, taken in plan order -- [liveSignalSpecs]
/// first, then [_bmsExtraDids] -- are chunked into requests of
/// [maxDidsPerGroupedRead]; only DIDs with a known reply length qualify,
/// and a chunk of one stays a single-DID step. Plan order puts the state of
/// charge and battery temperature DIDs (`1E10`, `0319`, `0340`) into the
/// first request and the charging DIDs (`06C7`, `0588`, `06C8`) into the
/// second, so a request that fails for the less central values cannot take
/// the core signals with it.
final List<GroupedRead> groupableBmsReads = _formGroupedBmsReads();

/// [groupableBmsReads] by their own signal id.
final Map<String, GroupedRead> groupableBmsReadsBySignalId = {
  for (final read in groupableBmsReads) read.signalId: read,
};

List<GroupedRead> _formGroupedBmsReads() {
  final byInterval = <int, List<({String did, String signalId})>>{};
  void add(int intervalMs, String signalId, String command) {
    final did = command.substring(2).toUpperCase();
    if (bmsReplyLengths.containsKey(did)) {
      (byInterval[intervalMs] ??= []).add((did: did, signalId: signalId));
    }
  }

  for (final MapEntry(key: signalId, value: spec) in liveSignalSpecs.entries) {
    if (spec.moduleId != bmsModuleId) continue;
    if (spec.intervalMs case final intervalMs?) {
      add(intervalMs, signalId, spec.command);
    }
  }
  for (final did in _bmsExtraDids) {
    add(_bmsExtraDidIntervalMs, signalIdFor(bmsModuleId, '22$did'), '22$did');
  }
  return List.unmodifiable([
    for (final MapEntry(key: intervalMs, value: members) in byInterval.entries)
      for (var i = 0; i < members.length; i += maxDidsPerGroupedRead)
        if (members.length - i > 1)
          GroupedRead(
            intervalMs: intervalMs,
            members: members.sublist(
              i,
              min(i + maxDidsPerGroupedRead, members.length),
            ),
          ),
  ]);
}

/// The signal ids [ObdBridge.liveState] is queried for: every fixed live
/// signal and every [groupableBmsReads] request. Which of the two variants
/// the running plan carries is not known here -- native has no exchange for
/// an id the plan lacks, and [decodeLiveState] reads whichever comes back.
List<String> liveStateSignalIds() => [
  ...liveSignalSpecs.keys,
  ...groupableBmsReadsBySignalId.keys,
];

/// A recurring DID read planned on top of the fixed steps, before the
/// survey interval is settled.
class _RecurringRead {
  const _RecurringRead({
    required this.signalId,
    required this.moduleId,
    required this.command,
    required this.responseHeader,
    this.ownIntervalMs,
    this.stable = false,
  });

  final String signalId;
  final String moduleId;
  final String command;
  final String responseHeader;

  /// The read's own interval, or null when it follows the survey interval.
  final int? ownIntervalMs;

  /// Whether the read follows the survey interval, but never more often
  /// than every [stableDidIntervalMs].
  final bool stable;

  bool get atSurveyInterval => ownIntervalMs == null && !stable;

  ObdStepMessage step(int surveyIntervalMs) => ObdStepMessage(
    signalId: signalId,
    moduleId: moduleId,
    command: command,
    responseHeader: responseHeader,
    intervalMs:
        ownIntervalMs ??
        (stable
            ? max(surveyIntervalMs, stableDidIntervalMs)
            : surveyIntervalMs),
  );
}

/// How long the native poller holds back a module whose planned reads keep
/// answering NO DATA before probing it again (see
/// `ObdLimitsMessage.quietModuleBackoffMs`) -- shorter than the survey
/// interval, so a module that wakes up loses at most one survey round.
const int quietModuleBackoffMs = 120000;

/// The one-shot modules and steps for [reads], under the signal ids the
/// plan's survey steps use for the same DIDs -- the reads add samples to
/// the same signals.
(List<ProbeModule>, List<ProbeStep>) probeBatch(List<EcuDidRead> reads) {
  final modules = <String, ProbeModule>{};
  final steps = <ProbeStep>[];
  for (final read in reads) {
    final moduleId = _effectiveModuleId(read.ecuId);
    modules[moduleId] ??= ProbeModule(
      id: moduleId,
      requestHeader: read.requestHeader,
      responseHeader: read.responseHeader,
      protocol: read.protocol,
    );
    steps.add(
      ProbeStep(signalId: readSignalId(read), command: '22${read.did}'),
    );
  }
  return (modules.values.toList(), steps);
}

String readSignalId(EcuDidRead read) =>
    signalIdFor(_effectiveModuleId(read.ecuId), '22${read.did}');

/// Module id used for a profile module in this plan: the gateway shares the
/// base plan's `module6` (same headers), every other module keeps its
/// profile id.
String _planModuleId(VagPpeModuleSpec spec) =>
    spec.request == module6RequestHeader ? 'module6' : spec.id;

ObdProtocol _protocolOf(VagPpeModuleSpec spec) => spec.protocol == '7'
    ? ObdProtocol.twentyNineBitCan
    : ObdProtocol.elevenBitCan;

/// Modules for every vehicle module known from the vag-ppe profile.
List<ObdModuleMessage> _knownDidModules() => [
  for (final spec in vagPpeModules)
    ObdModuleMessage(
      moduleId: _planModuleId(spec),
      protocol: _protocolOf(spec).wireValue,
      setup: buildModuleSetupCommands(
        protocol: _protocolOf(spec),
        requestHeader: spec.request,
        responseHeader: spec.response,
      ),
    ),
];

/// One read per DID known to answer on this vehicle platform. DIDs
/// generated with the survey default ([_generatedSurveyIntervalMs])
/// follow the survey interval instead; every other (watch/once) DID
/// keeps its generated interval unchanged.
List<_RecurringRead> _knownDidReads() => [
  for (final spec in vagPpeModules)
    for (final did in spec.dids)
      if (!isUnreadableDid(did.did.toUpperCase()))
        _RecurringRead(
          signalId: '${_planModuleId(spec)}_22${did.did.toLowerCase()}',
          moduleId: _planModuleId(spec),
          command: '22${did.did}',
          responseHeader: spec.response,
          ownIntervalMs: did.intervalMs == _generatedSurveyIntervalMs
              ? null
              : did.intervalMs,
        ),
];

/// The effective plan module id for a [DiscoveredEcuPlan] found by
/// discovery: a vag-ppe-seeded ECU (see
/// `DiscoveryEngine._seedVagPpeEcus`, which keys the engine's own state by
/// the vag-ppe module's id) maps onto that module's own [_planModuleId]
/// (so a `gateway` hit lands on the already-planned `module6`, not a
/// second module addressing the same header); any other, genuinely new
/// ECU keeps its own id.
String _effectiveModuleId(String discoveredModuleId) {
  for (final spec in vagPpeModules) {
    if (spec.id == discoveredModuleId) return _planModuleId(spec);
  }
  return discoveredModuleId;
}

/// Modules for every [DiscoveredEcuPlan] not already covered by
/// [existingModuleIds] (the base plan plus [_knownDidModules]).
List<ObdModuleMessage> _discoveredModules(
  List<DiscoveredEcuPlan> additions,
  Set<String> existingModuleIds,
) {
  final seen = <String>{};
  return [
    for (final addition in additions)
      if (seen.add(_effectiveModuleId(addition.moduleId)) &&
          !existingModuleIds.contains(_effectiveModuleId(addition.moduleId)))
        ObdModuleMessage(
          moduleId: _effectiveModuleId(addition.moduleId),
          protocol: addition.protocol,
          setup: buildModuleSetupCommands(
            protocol: ObdProtocol.fromWireValue(addition.protocol)!,
            requestHeader: addition.requestHeader,
            responseHeader: addition.responseHeader,
          ),
        ),
  ];
}

/// One read per discovered DID, at the survey interval or, for a DID
/// that has kept one value ([DiscoveredEcuPlan.stableDids]), at
/// [stableDidIntervalMs] if that is longer -- empty whenever
/// [AppSettings.keepSamplingFoundDids] is off.
List<_RecurringRead> _discoveredReads(
  List<DiscoveredEcuPlan> additions,
  AppSettings settings,
) => [
  if (settings.keepSamplingFoundDids)
    for (final addition in additions)
      for (final did in addition.dids)
        _RecurringRead(
          signalId: signalIdFor(
            _effectiveModuleId(addition.moduleId),
            '22$did',
          ),
          moduleId: _effectiveModuleId(addition.moduleId),
          command: '22$did',
          responseHeader: addition.responseHeader,
          stable: addition.stableDids.contains(did),
        ),
];

/// [AppSettings.surveyIntervalMs], stretched where needed so that
/// [surveyReads] reads at that interval and [stableReads] reads at the
/// longer of it and [stableDidIntervalMs] together take at most
/// [_maxSurveyReadPercent] of the read time.
int _surveyIntervalMs(
  AppSettings settings, {
  required int surveyReads,
  required int stableReads,
}) {
  final readCostMs = max(
    _minReadCostMs,
    1000 ~/ max(settings.maxReadsPerSecond, 1),
  );
  int budgetedMs(int reads, num percent) =>
      (reads * readCostMs * 100 / percent).ceil();
  final sharedMs = budgetedMs(surveyReads + stableReads, _maxSurveyReadPercent);
  if (sharedMs >= stableDidIntervalMs) {
    return max(settings.surveyIntervalMs, sharedMs);
  }
  // Below [stableDidIntervalMs] the stable reads keep their own interval
  // and leave the rest of the share to the survey reads.
  final stablePercent = stableReads * readCostMs * 100 / stableDidIntervalMs;
  return max(
    settings.surveyIntervalMs,
    budgetedMs(surveyReads, _maxSurveyReadPercent - stablePercent),
  );
}

/// [reads] in the order of the recording after [recordingCount] earlier
/// ones. Native starts the reads sharing an interval spread across it in
/// plan order, so a recording shorter than the survey interval never gets
/// to the reads at the end; each recording therefore starts the round
/// [_surveyStartStep] further on.
List<_RecurringRead> _fromSurveyStart(
  List<_RecurringRead> reads,
  int recordingCount,
) {
  final start = (reads.length * (recordingCount * _surveyStartStep % 1))
      .floor();
  return [...reads.skip(start), ...reads.take(start)];
}

ObdPlanMessage buildRecordingPlan(
  AppSettings settings,
  DiscoveryState discoveryState,
  List<GroupedRead> groupedReads,
) {
  final module7 = ObdModuleMessage(
    moduleId: 'module7',
    protocol: ObdProtocol.twentyNineBitCan.wireValue,
    setup: buildModuleSetupCommands(
      protocol: ObdProtocol.twentyNineBitCan,
      requestHeader: module7RequestHeader,
      responseHeader: module7ResponseHeader,
    ),
  );
  final module8 = ObdModuleMessage(
    moduleId: 'module8',
    protocol: ObdProtocol.twentyNineBitCan.wireValue,
    setup: buildModuleSetupCommands(
      protocol: ObdProtocol.twentyNineBitCan,
      requestHeader: module8RequestHeader,
      responseHeader: module8ResponseHeader,
    ),
  );
  final module6 = ObdModuleMessage(
    moduleId: 'module6',
    protocol: ObdProtocol.elevenBitCan.wireValue,
    setup: buildModuleSetupCommands(
      protocol: ObdProtocol.elevenBitCan,
      requestHeader: module6RequestHeader,
      responseHeader: module6ResponseHeader,
    ),
  );

  final bms = bmsModule(settings);

  final tyres = tyresModule();
  final recordKnown =
      settings.recordingMode == RecordingMode.scoutAndRecordKnown;
  final fixedModules = [module7, module8, module6, bms, tyres];
  final fixedModuleIds = {for (final module in fixedModules) module.moduleId};
  final knownModules = [
    ...fixedModules,
    // Profile modules already planned above are not added twice.
    if (recordKnown)
      for (final module in _knownDidModules())
        if (!fixedModuleIds.contains(module.moduleId)) module,
  ];
  final discoveredAdditions = discoveredPlanAdditions(discoveryState);
  final discoveredModules = _discoveredModules(discoveredAdditions, {
    for (final module in knownModules) module.moduleId,
  });

  final adapterSequence = _adapterSequence(settings);

  final groupedSignalIds = {
    for (final read in groupedReads)
      for (final member in read.members) member.signalId,
  };
  final fixedSteps = [
    for (final MapEntry(key: signalId, value: spec) in liveSignalSpecs.entries)
      if (!groupedSignalIds.contains(signalId))
        ObdStepMessage(
          signalId: signalId,
          moduleId: spec.moduleId,
          command: spec.command,
          responseHeader: spec.responseHeader,
          intervalMs: spec.plannedIntervalMs(settings),
          priority: true,
        ),
    for (final did in _bmsExtraDids)
      if (!groupedSignalIds.contains(signalIdFor(bmsModuleId, '22$did')))
        ObdStepMessage(
          signalId: signalIdFor(bmsModuleId, '22$did'),
          moduleId: bmsModuleId,
          command: '22$did',
          responseHeader: bmsResponseHeader,
          intervalMs: _bmsExtraDidIntervalMs,
          priority: true,
        ),
    for (final read in groupedReads)
      ObdStepMessage(
        signalId: read.signalId,
        moduleId: bmsModuleId,
        command: read.command,
        responseHeader: read.responseHeader,
        intervalMs: read.intervalMs,
        priority: true,
      ),
    if (recordKnown) ...[
      ObdStepMessage(
        signalId: 'module7_22f449',
        moduleId: 'module7',
        command: '22F449',
        responseHeader: module7ResponseHeader,
        intervalMs: 5000,
        priority: true,
      ),
      ObdStepMessage(
        signalId: 'module7_22f442',
        moduleId: 'module7',
        command: '22F442',
        responseHeader: module7ResponseHeader,
        intervalMs: 60000,
        priority: true,
      ),
    ],
    for (final MapEntry(key: signalId, value: command)
        in tyresFollowUpCommands.entries)
      ObdStepMessage(
        signalId: signalId,
        moduleId: tyresModuleId,
        command: command,
        responseHeader: tyresResponseHeader,
        intervalMs: 0,
        followUpOf: tyresProbeSignalId,
      ),
  ];
  // A grouped DID is still a fixed one: a profile or discovered read of
  // it must not be planned singly on top of the group.
  final fixedSignalIds = {
    for (final step in fixedSteps) step.signalId,
    ...groupedSignalIds,
  };
  final knownReads = [
    // A profile DID that is also a fixed step keeps the fixed interval.
    if (recordKnown)
      for (final read in _knownDidReads())
        if (!fixedSignalIds.contains(read.signalId)) read,
  ];
  final knownSignalIds = {
    ...fixedSignalIds,
    for (final read in knownReads) read.signalId,
  };
  final recurringReads = _fromSurveyStart([
    ...knownReads,
    // A gateway scan hit on a fixed module6 DID maps onto that step's
    // own signal id.
    for (final read in _discoveredReads(discoveredAdditions, settings))
      if (!knownSignalIds.contains(read.signalId)) read,
  ], discoveryState.learnedRecordings.length);
  final surveyIntervalMs = _surveyIntervalMs(
    settings,
    surveyReads: recurringReads.where((read) => read.atSurveyInterval).length,
    stableReads: recurringReads.where((read) => read.stable).length,
  );

  return ObdPlanMessage(
    planId: 'didscout-fixed-plan',
    planVersion: 1,
    formatVersion: 1,
    init: adapterSequence,
    resync: adapterSequence,
    modules: [
      for (final module in [...knownModules, ...discoveredModules])
        withGatedGroups(module),
    ],
    gatedGroups: [chassisGatedGroup()],
    steps: [
      ...fixedSteps,
      for (final read in recurringReads) read.step(surveyIntervalMs),
    ],
    limits: ObdLimitsMessage(
      maxResponseBytes: _maxResponseBytes,
      adapterStepDeadlineMs: settings.readTimeoutMs,
      vehicleReadDeadlineMs: settings.readTimeoutMs,
      maxReadsPerSecond: settings.maxReadsPerSecond,
      maxConsecutiveTimeouts: 3,
      // A burst of read failures resyncs the adapter and keeps scouting
      // instead of ending a long session.
      onConsecutiveFailures:
          ObdConsecutiveFailuresPolicyMessage.resyncAndContinue,
      idleVehicleStopAfterMs: settings.idleVehicleStopAfterMs,
      quietModuleBackoffMs: quietModuleBackoffMs,
      reconnectBackoffMinMs: settings.reconnectBackoffMinMs,
      reconnectBackoffMaxMs: settings.reconnectBackoffMaxMs,
      maxReconnectAttemptsPerGap: settings.maxReconnectAttemptsPerGap,
      // 0 disables the cap entirely (see `ObdLimitsMessage.maxRecordingMs`)
      // — already well past the 72h floor a long session needs.
      maxRecordingMs: 0,
      maxBufferBytes: 200 * 1024 * 1024,
    ),
  );
}

/// The marker sidecar's first line (`{"type":"plan",…}`), built from
/// [plan] exactly as sent to native rather than from the app's own
/// header constants — so the sidecar always reflects what actually went
/// out, even if a future plan version diverges from them.
///
/// [appVersion] identifies the app build that produced the recording.
Map<String, dynamic> planSidecarLine(
  ObdPlanMessage plan, {
  required String appVersion,
}) => {
  'type': 'plan',
  'app_version': appVersion,
  'obdbridge_version': obdbridgeVersion,
  'planId': plan.planId,
  'planVersion': plan.planVersion,
  'at': DateTime.now().toUtc().toIso8601String(),
  'modules': [
    for (final module in plan.modules)
      {
        'id': module.moduleId,
        'request': _setupHeader(module.setup, 'ATSH'),
        'response': _setupHeader(module.setup, 'ATCRA'),
        'protocol': module.protocol.toString(),
      },
  ],
};

/// Reads the request/response header a module's compiled `setup` sequence
/// carries, by its `ATSH`/`ATCRA` command — the single source of truth
/// [buildModuleSetupCommands] itself compiled it from.
String _setupHeader(List<String> setup, String prefix) {
  for (final command in setup) {
    if (command.startsWith(prefix)) return command.substring(prefix.length);
  }
  throw StateError('module setup has no $prefix command');
}
