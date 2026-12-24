/// Reads on demand, as priority one-shots, the signals of the vehicle data
/// page while it is on screen and a recording runs, and tells the results
/// of these reads from discovery's reads of the same DIDs. Imported only
/// by `recording_controller.dart` and its `src/` siblings.
library;

import 'dart:async';

import 'package:obdbridge/obdbridge.dart';

import '../../capture/isotp.dart';
import '../../capture/vehicle_data.dart';
import '../../discovery/probe.dart' show ProbeModule;
import '../../settings/app_settings.dart';
import 'gated_groups.dart';
import 'recording_signals.dart';

/// A manual refresh of the vehicle data awaiting its results.
class _VehicleDataRefresh {
  _VehicleDataRefresh(this.remaining);

  /// Signal ids the refresh still waits for: their own read is queued or
  /// about to be.
  final Set<String> remaining;
  final Completer<void> done = Completer<void>();
  Timer? timeout;
}

/// The on-demand reads of the vehicle data page.
///
/// [bridge] must be the controller's own guarded bridge, the only way a
/// request leaves the app. Results of the reads are held in [store];
/// [interval] is the period of the refresh timer and [refreshTimeout] how
/// long a manual refresh waits for its results. [readsAllowed] tells
/// whether reads may be queued at all, [settings] returns the settings of
/// the running recording, [recordModules] names the modules of a batch in
/// the recording's sidecar, [forwardToDiscovery] hands on a result that
/// is not one of these reads' own, and [notify] notifies the listeners of
/// the controller.
class VehicleDataReads {
  VehicleDataReads({
    required ObdBridge bridge,
    required VehicleDataStore store,
    required Duration interval,
    required Duration refreshTimeout,
    required bool Function() readsAllowed,
    required AppSettings Function() settings,
    required void Function(List<ProbeModule> modules) recordModules,
    required void Function(ObdSignalExchangeMessage result) forwardToDiscovery,
    required void Function() notify,
  }) : // Named parameters cannot be private, so these cannot be
       // initializing formals.
       // ignore: prefer_initializing_formals
       _bridge = bridge,
       _vehicleData = store,
       _vehicleDataInterval = interval,
       _vehicleDataRefreshTimeout = refreshTimeout,
       // ignore: prefer_initializing_formals
       _readsAllowed = readsAllowed,
       // ignore: prefer_initializing_formals
       _settings = settings,
       // ignore: prefer_initializing_formals
       _recordModules = recordModules,
       // ignore: prefer_initializing_formals
       _forwardToDiscovery = forwardToDiscovery,
       // ignore: prefer_initializing_formals
       _notify = notify;

  final ObdBridge _bridge;
  final VehicleDataStore _vehicleData;
  final Duration _vehicleDataInterval;
  final Duration _vehicleDataRefreshTimeout;
  final bool Function() _readsAllowed;
  final AppSettings Function() _settings;
  final void Function(List<ProbeModule> modules) _recordModules;
  final void Function(ObdSignalExchangeMessage result) _forwardToDiscovery;
  final void Function() _notify;

  /// Whether the vehicle data page is on screen.
  bool visible = false;
  Timer? _vehicleDataTimer;

  /// Timer ticks since the last full batch was accepted.
  int _vehicleDataTicks = 0;

  /// Whether the next batch reads every signal, not only the fast ones;
  /// stays set until the bridge has accepted such a batch.
  bool _vehicleDataFullDue = false;
  _VehicleDataRefresh? _vehicleDataRefresh;

  /// Signal ids of the own on-demand reads the bridge accepted and has not
  /// answered yet: a result is told apart from discovery's read of the
  /// same DID only by this set. A read stays in it until its result
  /// arrives, however late, or the recording ends.
  final Set<String> _ownOnDemandReads = {};

  /// Signal ids of the on-demand reads handed to the bridge whose enqueue
  /// call has not returned yet.
  final Set<String> _onDemandEnqueueing = {};

  /// Counts the recordings ended so far, so that an enqueue call answered
  /// after its recording ended is recognised.
  int _onDemandEpoch = 0;

  /// Holds what [result] (a reply to one of [onDemandSignals]) carries.
  /// A result of this controller's own read ends there. Anything else is
  /// discovery's read of the same DID and goes on to it as well:
  /// results are matched by signal id alone, so when both sides have the
  /// DID queued at once the first result to arrive counts as ours and the
  /// second goes to discovery, each side getting one.
  void handleResult(OnDemandSignal signal, ObdSignalExchangeMessage result) {
    final held = _holdOnDemandExchange(signal, result);
    if (_ownOnDemandReads.remove(result.signalId)) {
      _settleVehicleDataRefresh([result.signalId]);
    } else {
      _forwardToDiscovery(result);
    }
    if (held) _notify();
  }

  /// Holds the sample [exchange] carries for [signal]; whether it held one.
  bool _holdOnDemandExchange(
    OnDemandSignal signal,
    ObdSignalExchangeMessage exchange,
  ) {
    final raw = exchange.rawResponseText;
    final receivedAtEpochMs = exchange.receivedAtEpochMs;
    if (exchange.transport != ObdTransportStatusMessage.ok ||
        raw == null ||
        receivedAtEpochMs == null) {
      return false;
    }
    final payload = decodePositivePayload(
      signal.command,
      raw,
      signal.responseHeader,
    );
    if (payload == null) return false;
    _vehicleData.hold(
      exchange.signalId,
      payload,
      DateTime.fromMillisecondsSinceEpoch(receivedAtEpochMs),
    );
    return true;
  }

  /// Whether a manual [refresh] is under way: neither have all the reads
  /// it waits for reported a result, nor has the refresh timeout passed.
  bool get refreshPending => _vehicleDataRefresh != null;

  /// Reads all of [onDemandSignals] now, as one batch of priority
  /// one-shots; a signal whose previous read has not been answered yet is
  /// not queued again, the refresh waits for that read instead.
  ///
  /// Returns a future that completes once every signal has reported the
  /// result of its read or the refresh timeout has passed; at once when
  /// reads are not allowed, and the pending refresh's future while one is
  /// under way. It never completes with an error.
  Future<void> refresh() {
    if (!_readsAllowed()) return Future.value();
    if (_vehicleDataRefresh case final pending?) return pending.done.future;
    final refresh = _VehicleDataRefresh({...onDemandSignals.keys});
    refresh.timeout = Timer(
      _vehicleDataRefreshTimeout,
      () => _finishVehicleDataRefresh(refresh),
    );
    _vehicleDataRefresh = refresh;
    _vehicleDataFullDue = true;
    _notify();
    unawaited(_requestVehicleData());
    return refresh.done.future;
  }

  /// Starts or stops the refresh timer to match [visible] and whether
  /// reads are allowed; starting it queues a full batch at once. A no-op
  /// while the timer already runs and both hold.
  void sync() {
    if (!visible || !_readsAllowed()) {
      _stopVehicleDataTimer();
      return;
    }
    if (_vehicleDataTimer != null) return;
    _vehicleDataTicks = 0;
    _vehicleDataFullDue = true;
    _vehicleDataTimer = Timer.periodic(
      _vehicleDataInterval,
      (_) => _onVehicleDataTick(),
    );
    unawaited(_requestVehicleData());
  }

  void _stopVehicleDataTimer() {
    _vehicleDataTimer?.cancel();
    _vehicleDataTimer = null;
  }

  void _onVehicleDataTick() {
    _vehicleDataTicks++;
    if (_vehicleDataTicks >= vehicleDataFullEveryTicks) {
      _vehicleDataFullDue = true;
    }
    unawaited(_requestVehicleData());
  }

  /// Queues one batch: every signal when a full batch is due, else the
  /// fast ones, leaving out those whose own read is still outstanding, so
  /// that at most one read per signal is ever queued. Queues nothing when
  /// that leaves no signal. The reads count as own only once the bridge
  /// has accepted them.
  Future<void> _requestVehicleData() async {
    if (!_readsAllowed()) return;
    final full = _vehicleDataFullDue;
    final signals = [
      for (final signal in onDemandSignals.entries)
        if ((full || signal.value.fast) &&
            !_ownOnDemandReads.contains(signal.key) &&
            !_onDemandEnqueueing.contains(signal.key))
          signal,
    ];
    if (signals.isEmpty) return;
    final signalIds = {for (final s in signals) s.key};
    _onDemandEnqueueing.addAll(signalIds);
    final epoch = _onDemandEpoch;
    final moduleIds = {for (final s in signals) s.value.moduleId};
    final modules = [for (final id in moduleIds) _onDemandModule(id)];
    var accepted = false;
    try {
      accepted =
          await _bridge.enqueueOneShot(modules, [
            for (final MapEntry(key: signalId, value: signal) in signals)
              ObdStepMessage(
                signalId: signalId,
                moduleId: signal.moduleId,
                command: signal.command,
                responseHeader: signal.responseHeader,
                intervalMs: 0,
                priority: true,
              ),
          ]) ==
          ObdOneShotEnqueueResultMessage.accepted;
    } catch (_) {
      // Queue full, no link or no recording: nothing to wait for.
    }
    if (epoch != _onDemandEpoch) return;
    _onDemandEnqueueing.removeAll(signalIds);
    if (!accepted) {
      _settleVehicleDataRefresh(signalIds);
      return;
    }
    _ownOnDemandReads.addAll(signalIds);
    if (full) {
      _vehicleDataFullDue = false;
      _vehicleDataTicks = 0;
    }
    _recordOnDemandModules(moduleIds);
  }

  /// Names [moduleIds] in the sidecar when it does not yet, so the batch's
  /// one-shot rows can be mapped to their headers.
  void _recordOnDemandModules(Set<String> moduleIds) {
    _recordModules([
      for (final id in moduleIds)
        ProbeModule(
          id: id,
          requestHeader: onDemandModuleHeaders[id]!.request,
          responseHeader: onDemandModuleHeaders[id]!.response,
          protocol: ObdProtocol.twentyNineBitCan.wireValue,
        ),
    ]);
  }

  /// Tells the pending manual refresh, if any, that it need not wait for
  /// [signalIds] any longer, and ends it once it waits for none.
  void _settleVehicleDataRefresh(Iterable<String> signalIds) {
    final refresh = _vehicleDataRefresh;
    if (refresh == null) return;
    refresh.remaining.removeAll(signalIds);
    if (refresh.remaining.isEmpty) _finishVehicleDataRefresh(refresh);
  }

  /// Ends [refresh], if it is still the pending one. The reads it waited
  /// for stay own until their results arrive.
  void _finishVehicleDataRefresh(_VehicleDataRefresh refresh) {
    if (!identical(_vehicleDataRefresh, refresh)) return;
    refresh.timeout?.cancel();
    _vehicleDataRefresh = null;
    refresh.done.complete();
    _notify();
  }

  ObdModuleMessage _onDemandModule(String moduleId) {
    if (moduleId == bmsModuleId) return bmsModule(_settings());
    final headers = onDemandModuleHeaders[moduleId]!;
    return withGatedGroups(
      ObdModuleMessage(
        moduleId: moduleId,
        protocol: ObdProtocol.twentyNineBitCan.wireValue,
        setup: buildModuleSetupCommands(
          protocol: ObdProtocol.twentyNineBitCan,
          requestHeader: headers.request,
          responseHeader: headers.response,
        ),
      ),
    );
  }

  /// Ends the recording's on-demand reads: stops the timer, ends a pending
  /// refresh and forgets every read still awaiting its answer, so that a
  /// late result counts as discovery's.
  void reset() {
    _stopVehicleDataTimer();
    if (_vehicleDataRefresh case final refresh?) {
      _finishVehicleDataRefresh(refresh);
    }
    _vehicleDataFullDue = false;
    _ownOnDemandReads.clear();
    _onDemandEnqueueing.clear();
    _onDemandEpoch++;
  }

  /// Runs one tick of the refresh timer, if that timer exists, without
  /// waiting for it.
  void tickForTesting() {
    if (_vehicleDataTimer != null) _onVehicleDataTick();
  }
}
