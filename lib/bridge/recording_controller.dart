import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:obdbridge/obdbridge.dart';
import 'package:path_provider/path_provider.dart' as path_provider;
import 'package:permission_handler/permission_handler.dart' as ph;
import 'package:uuid/uuid.dart';

import '../capture/fault_memory.dart';
import '../capture/isotp.dart';
import '../capture/readings.dart';
import '../capture/vehicle_data.dart';
import '../discovery/did_stability.dart';
import '../discovery/discovery_engine.dart';
import '../discovery/discovery_state.dart';
import '../discovery/discovery_state_store.dart';
import '../discovery/discovery_ui_state.dart';
import '../discovery/phase_focus.dart';
import '../discovery/probe.dart'
    show
        ProbeModule,
        ProbeOverflow,
        ProbeResult,
        ProbeTimeout,
        ReadExecutorRejection,
        SubmitRejectionReason;
import '../discovery/profile_export.dart';
import '../discovery/scout_status.dart';
import '../discovery/testplan_check.dart';
import '../session/charge_phase.dart';
import '../session/charge_reminder.dart';
import '../session/experiments.dart';
import '../session/session_markers.dart';
import '../settings/app_settings.dart';
import '../settings/app_version.dart' as app_version;
import '../settings/settings_repository.dart';
import 'bridge_read_executor.dart';
import 'connection_status.dart';
import 'didscout_policy.dart';
import 'src/gated_groups.dart';
import 'src/live_state_decoder.dart';
import 'src/recording_plan.dart';
import 'src/recording_signals.dart';
import 'src/vehicle_data_reads.dart';

export 'src/recording_plan.dart' show quietModuleBackoffMs;

/// Forwards obdbridge's one-shot result events to [_onResult]; registered
/// exclusively while a recording is active, since nothing else in this app
/// listens for [ObdEventsApi] events today.
class _OneShotEventsBridge implements ObdEventsApi {
  _OneShotEventsBridge(this._onResult);

  final void Function(ObdSignalExchangeMessage result) _onResult;

  @override
  void onOneShotResult(ObdSignalExchangeMessage result) => _onResult(result);

  @override
  void onLinkState(ObdLinkStateMessage state) {}
}

/// One capture of a guided experiment run.
class _ExperimentCapture {
  _ExperimentCapture({
    required this.experiment,
    required this.stage,
    required this.pending,
    required this.deadline,
  }) : total = pending.length;

  final Experiment experiment;
  final ExperimentCaptureStage stage;

  /// Request header and DID of each read not answered yet, by signal id.
  final Map<String, ({String header, String did})> pending;

  final int total;

  /// When the capture counts as complete even with reads unanswered.
  final DateTime deadline;

  final DidSnapshot snapshot = {};

  ExperimentCapturing get progress => ExperimentCapturing(
    experiment,
    stage: stage,
    answered: total - pending.length,
    total: total,
  );
}

/// How long an on-demand 12 V read ([RecordingController.readBattery12vNow])
/// counts as pending without an answer; a read the adapter dropped (a
/// session reset discards the queue) must not block the next tap forever.
const Duration _battery12vRequestTimeout = Duration(seconds: 15);

/// How long the results of a tyre batch are waited for before another one
/// may be queued: the deadline a discovery batch that size on a chassis
/// ECU gets. The batch can wait about a minute for the group's next burst,
/// and a result that never arrives (a session reset discards the queue)
/// must not block tyre reads forever.
final Duration _tyresResultTimeout =
    defaultBatchDeadlineBase +
    defaultBatchDeadlinePerStep * tyresCommands.length +
    gatedBatchDeadlineExtra;

/// The least time between a tyre batch and one more queued for a reading
/// ([RecordingController.readSourcesOf]): opening the entry sheet and
/// saving it right away must not cost the chassis group two bursts.
const Duration _tyresReadingMinInterval = Duration(seconds: 10);

/// How long a read queued by [RecordingController.readSourcesOf] counts as
/// outstanding without a result; like [_battery12vRequestTimeout], it keeps
/// a read the adapter dropped from holding back the next one forever.
const Duration _sourceReadTimeout = Duration(seconds: 15);

/// [RecordingController]'s state machine. UI code decides what to show and
/// which buttons to enable purely from [RecordingController.phase] (plus
/// [RecordingController.canStart]/[canStop]/[canShare]), never by re-deriving
/// it from lower-level [ObdBridge] state.
enum RecordingPhase {
  idle,
  requestingPermissions,
  permissionDenied,
  scanning,
  noAdapterFound,
  connecting,
  startingRecording,
  recording,
  stopping,
  finished,
  error,
}

/// Orchestrates didscout's fixed, read-only recording plan over [ObdBridge]:
/// request permissions, scan for the strongest-RSSI adapter, connect,
/// configure, and start a buffered recording; later stop it and expose the
/// buffer plus the session's marker sidecar file for sharing.
///
/// [markers] is this controller's own phase/note log (the UI reads it for
/// display); every marker added through [addPhase]/[addNote] is also
/// appended to the session's marker sidecar file once one exists.
class RecordingController extends ChangeNotifier {
  RecordingController({
    ObdBridge? bridge,
    Future<Directory> Function()? recordingsDirectory,
    String Function()? sessionIdFactory,
    DateTime Function()? clock,
    this._scanDurationMs = 8000,
    Duration tickInterval = const Duration(seconds: 5),
    this._discoveryPumpInterval = const Duration(seconds: 2),
    this._focusSampleInterval = phaseFocusSampleInterval,
    Duration testplanInitialDelay = const Duration(seconds: 8),
    this._vehicleDataInterval = vehicleDataFastInterval,
    this._vehicleDataRefreshTimeout = defaultVehicleDataRefreshTimeout,
    Future<void> Function(List<ph.Permission>)? requestRuntimePermissions,
    Future<AppSettings> Function()? loadSettings,
    Future<String> Function()? loadAppVersion,
    Future<DiscoveryState> Function()? loadDiscoveryState,
    Future<void> Function(DiscoveryState)? saveDiscoveryState,
  }) : _bridge = bridge ?? ObdBridge(DidscoutPolicy()),
       _requestRuntimePermissions =
           requestRuntimePermissions ?? _defaultRequestRuntimePermissions,
       _recordingsDirectory =
           recordingsDirectory ?? _defaultRecordingsDirectory,
       _sessionIdFactory = sessionIdFactory ?? (() => const Uuid().v7()),
       // Can't be `this._tickInterval` — the field is private but the
       // constructor parameter name must stay public for tests to pass it.
       // ignore: prefer_initializing_formals
       _tickInterval = tickInterval,
       // ignore: prefer_initializing_formals
       _testplanInitialDelay = testplanInitialDelay,
       _loadSettings = loadSettings ?? const SettingsRepository().load,
       _loadAppVersion = loadAppVersion ?? app_version.loadAppVersion,
       _loadDiscoveryState = loadDiscoveryState ?? _defaultLoadDiscoveryState,
       _saveDiscoveryState = saveDiscoveryState ?? _defaultSaveDiscoveryState,
       _clock = clock,
       markers = SessionMarkerLog(clock: clock),
       _chargeReminder = ChargeReminderScheduler(clock: clock);

  final ObdBridge _bridge;
  final Future<void> Function(List<ph.Permission>) _requestRuntimePermissions;
  final Future<Directory> Function() _recordingsDirectory;
  final String Function() _sessionIdFactory;
  final int _scanDurationMs;

  /// Bound on the fast-reconnect attempt to [_lastAdapter] in [start] --
  /// shorter than native's own connect timeout (~20s), so a remembered
  /// adapter that is no longer in range doesn't delay the scan-path
  /// fallback this optimization exists to avoid slowing down.
  static const Duration _fastReconnectTimeout = Duration(seconds: 5);
  final Duration _tickInterval;
  final Duration _discoveryPumpInterval;
  final Duration _focusSampleInterval;
  final Duration _testplanInitialDelay;
  final Future<AppSettings> Function() _loadSettings;
  final Future<String> Function() _loadAppVersion;
  final Future<DiscoveryState> Function() _loadDiscoveryState;
  final Future<void> Function(DiscoveryState) _saveDiscoveryState;
  final DateTime Function()? _clock;

  DateTime _now() => (_clock ?? DateTime.now)();

  bool _oneShotEventsAttached = false;

  /// Tyre values by quantity with the time they were read, kept until the
  /// recording stops: below [tyresMinSpeedKmh] the slots are not read, and
  /// a read without values must not erase what an earlier one measured.
  final Map<ReadingQuantity, ({num value, DateTime at})> _tyreHeld = {};

  /// Signal ids of the last accepted tyre batch whose results have not
  /// arrived yet.
  final Set<String> _tyresPending = {};

  /// When the bridge accepted the last tyre batch of this recording.
  DateTime? _tyresAcceptedAt;

  /// Whether a tyre batch's enqueue call has not returned yet.
  bool _tyresQueuing = false;

  /// When each read queued by [readSourcesOf] that has not returned a
  /// result yet was handed to the bridge, by signal id.
  final Map<String, DateTime> _sourceReadsPending = {};

  /// The latest 12 V battery state, kept when a later read fails.
  ({Battery12vReading reading, DateTime at})? _battery12vHeld;

  /// When [readBattery12vNow] queued the read still awaiting its answer.
  DateTime? _battery12vRequestedAt;

  final VehicleDataStore _vehicleData = VehicleDataStore();

  /// The last sample of every live signal read during this recording,
  /// however old, with the planned intervals that tell when a sample went
  /// stale. Unlike [liveInfo] it survives reads that fail or answer late;
  /// like the held tyre and 12 V values it is emptied when the recording
  /// ends.
  VehicleDataSnapshot get vehicleData => _vehicleData.snapshot({
    for (final MapEntry(:key, :value) in onDemandSignals.entries)
      key: value.fast ? vehicleDataFastInterval : vehicleDataSlowInterval,
    // A fixed step keeps its own interval where both read the signal.
    for (final MapEntry(:key, :value) in liveSignalSpecs.entries)
      key: Duration(milliseconds: value.plannedIntervalMs(_settings)),
  });

  final Duration _vehicleDataInterval;
  final Duration _vehicleDataRefreshTimeout;
  late final VehicleDataReads _vehicleDataReads = VehicleDataReads(
    bridge: _bridge,
    store: _vehicleData,
    interval: _vehicleDataInterval,
    refreshTimeout: _vehicleDataRefreshTimeout,
    readsAllowed: () => _vehicleDataReadsAllowed,
    settings: () => _settings,
    recordModules: _recordOnDemandModules,
    forwardToDiscovery: (result) =>
        _discoveryExecutor?.deliverOneShotResult(result),
    notify: notifyListeners,
  );

  /// Set while [stop] awaits the teardown, during which [phase] still
  /// reads [RecordingPhase.recording].
  bool _stopInFlight = false;

  /// The ids of the modules the running recording's sidecar names.
  Set<String>? _sidecarModuleIds;

  BridgeReadExecutor? _discoveryExecutor;
  DiscoveryEngine? _discoveryEngine;
  DiscoveryState? _discoveryState;
  Timer? _discoveryTimer;
  int _sessionDiscoveryHits = 0;
  DiscoveryUiState? _discoveryUiState;
  Timer? _focusTimer;
  TestplanCheck? _testplanCheck;

  /// Debounces [_scheduleTestplanRun]: the latest connect or phase-change
  /// trigger always wins, so flipping through phases quickly schedules
  /// one run rather than one per flip.
  Timer? _testplanTimer;

  /// The testplan check's own probe states for the recording currently in
  /// progress, for the "Testplan check" card -- null under the same
  /// conditions as [discoveryUiState].
  TestplanCheck? get testplanCheck => _testplanCheck;

  /// The fault memories read during the current recording, or, between
  /// recordings, those of the last one.
  List<EcuFaultMemory> get faultMemories =>
      _testplanCheck?.faultMemories ?? _lastFaultMemories;
  List<EcuFaultMemory> _lastFaultMemories = const [];

  /// Signal ids of the last focus sample's reads still unanswered, until
  /// [_focusDeadline] -- their results are claimed from the discovery
  /// executor, never handed to the discovery engine.
  final Set<String> _focusPending = {};
  DateTime? _focusDeadline;

  /// Where among the moving and the other reads of the current phase's
  /// [phaseFocusReads] the next focus sample ([nextFocusSample])
  /// continues.
  int _focusMoverCursor = 0;
  int _focusRestCursor = 0;

  /// Per focus read's signal id, the hash of its last positive payload and
  /// when that payload last differed from the one before.
  final Map<String, int> _focusPayloadHashes = {};
  final Map<String, DateTime> _focusMovedAt = {};

  /// The discovery state as last persisted while discovery runs.
  String? _savedDiscoveryJson;

  ExperimentRun? _experimentRun;

  /// The reads each capture of the current experiment run queues, fixed
  /// when it starts so the snapshots cover the same DIDs.
  List<EcuDidRead> _experimentReads = const [];

  _ExperimentCapture? _experimentCapture;
  DidSnapshot _experimentBefore = const {};
  DidSnapshot _experimentAfter = const {};

  /// Signal ids of the toggle series round in flight that have not
  /// returned yet.
  Set<String> _seriesPending = {};

  /// When the round in flight counts as complete even with reads
  /// unanswered.
  DateTime? _seriesDeadline;

  /// Whether a round's submit call has not returned yet.
  bool _seriesQueuing = false;

  /// Rounds completed and switches tapped in the current toggle series.
  int _seriesRounds = 0;
  int _seriesToggles = 0;

  /// Whether this recording's one read of the vehicle identification
  /// number was accepted by the bridge.
  bool _finReadQueued = false;

  /// The guided experiment run of this recording, in progress or last
  /// finished; null before one was started or once dismissed.
  ExperimentRun? get experimentRun => _experimentRun;

  bool get _experimentActive => switch (_experimentRun) {
    ExperimentCapturing() ||
    ExperimentAwaitingAction() ||
    ExperimentAwaitingUndo() ||
    ExperimentWatching() => true,
    ExperimentDone() ||
    ExperimentSeriesDone() ||
    ExperimentFailed() ||
    null => false,
  };

  /// Snapshot for the recording page's "Scouting" card -- null whenever
  /// discovery isn't currently running (not recording, or "scout while
  /// recording" is off).
  DiscoveryUiState? get discoveryUiState => _discoveryUiState;

  /// Live scouting activity for the recording page's compact status line --
  /// null under the same conditions as [discoveryUiState].
  ScoutStatus? get scoutStatus => _discoveryEngine?.scoutStatus(_now());

  /// The discovery engine's own scouting event log, newest first -- empty
  /// whenever discovery isn't currently running.
  List<ScoutEvent> get scoutEventLog => _discoveryEngine?.eventLog ?? const [];

  /// The discovery executor currently serving a recording, if any -- tests
  /// use this to simulate [ObdEventsApi.onOneShotResult] via
  /// [BridgeReadExecutor.deliverOneShotResult] without reaching into the
  /// real platform channel.
  @visibleForTesting
  BridgeReadExecutor? get discoveryExecutorForTesting => _discoveryExecutor;

  /// Feeds [result] through the handler of obdbridge's one-shot result
  /// events, as the platform channel would.
  @visibleForTesting
  void deliverOneShotResultForTesting(ObdSignalExchangeMessage result) =>
      _handleOneShotResult(result);

  /// Runs one tick of the vehicle data timer, if that timer exists, without
  /// waiting for it.
  @visibleForTesting
  void vehicleDataTickForTesting() => _vehicleDataReads.tickForTesting();

  /// The discovery engine currently serving a recording, if any -- tests
  /// use this to inspect scan progress/hits directly.
  @visibleForTesting
  DiscoveryEngine? get discoveryEngineForTesting => _discoveryEngine;

  /// The settings in effect for the recording currently in progress (or the
  /// one most recently started) — reloaded by [start] every time, never
  /// cached across app launches.
  AppSettings _settings = const AppSettings.defaultValues();

  final SessionMarkerLog markers;

  /// Markers added while no sidecar existed, in order, awaiting the next
  /// one [start] creates.
  final List<SessionMarker> _unflushedMarkers = [];
  ChargeReminderScheduler _chargeReminder;
  ChargePhaseDetector _chargePhase = ChargePhaseDetector();
  Timer? _tickTimer;

  LiveVehicleInfo _liveInfo = LiveVehicleInfo.empty;

  /// The vehicle's own live values, polled from [ObdBridge.liveState] while
  /// recording. Stays [LiveVehicleInfo.empty] whenever no live source is
  /// available (not recording, or the query failed) — tiles then simply
  /// show no live info.
  LiveVehicleInfo get liveInfo => _liveInfo;

  /// When the `module7_22f40d` (speed) exchange behind [_liveInfo.speedKmh]
  /// was actually received, per [ObdSignalExchangeMessage.receivedAtEpochMs]
  /// -- null whenever no successful speed read has ever been decoded.
  DateTime? _speedReadAt;

  /// True only when the vehicle is both reporting zero speed and that
  /// reading is still fresh ([AppSettings.speedFreshnessWindow]) -- unknown
  /// or stale speed (no live source yet, or a read that is older than the
  /// window) is treated as moving, never as stationary, since discovery
  /// must not assume it's safe to scan a potentially-safety-relevant ECU
  /// just because speed hasn't been read recently.
  bool get isStationary => _isStationary(_now());

  /// Start of the current unbroken run of fresh zero-speed readings, or
  /// null while the vehicle moves or its speed is unknown.
  DateTime? _stationarySince;

  /// How long the vehicle must stay stationary before an automatic
  /// [MarkerPhase.stand] marker is recorded.
  static const Duration standAfter = Duration(seconds: 60);

  /// Records [MarkerPhase.drive] on a fresh speed above zero and
  /// [MarkerPhase.stand] once the vehicle has stood still for
  /// [standAfter]. A manual park or charge phase is not ended by standing.
  /// [readAt] is the reception time of a speed reading not seen
  /// before, or null when this poll brought none.
  void _updateAutomaticPhase(int? speedKmh, DateTime? readAt) {
    if (speedKmh == null) {
      _stationarySince = null;
      return;
    }
    if (readAt == null) return;
    final current = markers.currentPhase;
    if (speedKmh > 0) {
      _stationarySince = null;
      if (current != MarkerPhase.drive) addPhase(MarkerPhase.drive);
      return;
    }
    final since = _stationarySince ??= readAt;
    if ((current == null || current == MarkerPhase.drive) &&
        readAt.difference(since) >= standAfter) {
      addPhase(MarkerPhase.stand);
    }
  }

  bool _isStationary(DateTime now) => _freshSpeedKmh(now) == 0;

  /// The vehicle's speed while its reading is still fresh
  /// ([AppSettings.speedFreshnessWindow]) at [now]; null otherwise.
  int? _freshSpeedKmh(DateTime now) {
    final readAt = _speedReadAt;
    if (readAt == null ||
        now.difference(readAt) > _settings.speedFreshnessWindow) {
      return null;
    }
    return _liveInfo.speedKmh;
  }

  /// The adapter [start] last connected to — kept across a stop→start
  /// cycle so the next [start] can retry a direct [ObdBridge.connect] to it
  /// before falling back to a full [ObdBridge.scanAdapters], skipping that
  /// scan's [_scanDurationMs] wait whenever the same adapter answers.
  ObdAdapterMessage? _lastAdapter;

  /// The most recently observed link state, from [ObdBridge.liveState]'s own
  /// link snapshot — used by [_pollConnectionStatus] to tell a live
  /// connection apart from a reconnect in progress.
  ObdLinkStateValueMessage? _linkState;

  DateTime? _reconnectingSince;
  int _reconnectPollAttempts = 0;

  ConnectionStatus? _connectionStatus;

  /// The recording's connection status while [phase] is [RecordingPhase.recording],
  /// plus the final [RecordingConnectionState.stopped] value for the instant native
  /// ends a recording on its own; null at every other time.
  ConnectionStatus? get connectionStatus => _connectionStatus;

  DateTime? _nativeStopAt;
  String? _nativeStopReason;

  /// Set once native has ended a recording on its own (connection lost and
  /// the reconnect budget exhausted, idle vehicle, write failure, …) rather
  /// than the owner tapping Stop — a persistent banner until the next
  /// [start] clears it. Null otherwise, including after an ordinary
  /// owner-initiated stop.
  String? get nativeStopBanner {
    final at = _nativeStopAt;
    final reason = _nativeStopReason;
    if (at == null || reason == null) return null;
    final local = at.toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    return 'Recording stopped at ${two(local.hour)}:${two(local.minute)}: '
        '$reason';
  }

  /// The buffer file of the recording currently in progress — null unless
  /// [phase] is [RecordingPhase.recording]. Distinct from [bufferFilePath],
  /// which stays set through [RecordingPhase.finished] so it can still be
  /// shared.
  String? get currentRecordingPath =>
      _phase == RecordingPhase.recording ? _bufferFilePath : null;

  bool _chargeReminderVisible = false;

  /// Whether the charging-round reminder banner should be shown right now.
  bool get chargeReminderVisible => _chargeReminderVisible;

  /// Dismisses the current reminder banner; the next one still fires on
  /// schedule, [ChargeReminderScheduler.interval] after the last one.
  void dismissChargeReminder() {
    if (!_chargeReminderVisible) return;
    _chargeReminderVisible = false;
    notifyListeners();
  }

  static const _blePermissions = [
    ph.Permission.bluetoothScan,
    ph.Permission.bluetoothConnect,
    ph.Permission.notification,
  ];

  static Future<void> _defaultRequestRuntimePermissions(
    List<ph.Permission> permissions,
  ) async {
    await permissions.request();
  }

  RecordingPhase _phase = RecordingPhase.idle;
  RecordingPhase get phase => _phase;

  /// Extra human-readable detail for the current [phase] (adapter name,
  /// rejection/error reason) — null when the phase needs none.
  String? _statusDetail;
  String? get statusDetail => _statusDetail;

  String? _sessionId;
  String? _bufferFilePath;

  /// Set once a recording has been started; also the file shared when
  /// [canShare].
  String? get bufferFilePath => _bufferFilePath;

  /// The session's marker sidecar path, next to [bufferFilePath]. Created at
  /// [start] (with the plan line as its first entry) and so set for as long
  /// as [bufferFilePath] is — never null for a session that has started.
  String? get markersFilePath =>
      _bufferFilePath != null ? '${_bufferFilePath!}.markers.jsonl' : null;

  /// Where [start] creates recording buffers, for anything (e.g. the
  /// Recordings list) that needs to enumerate past recordings too.
  Future<Directory> resolveRecordingsDirectory() => _recordingsDirectory();

  /// Writes whatever discovery has found so far -- the recording currently
  /// in progress's own in-memory state if discovery is running, otherwise
  /// whatever was last persisted -- as a profile-draft TOML file, ready for
  /// a share sheet. Returns the written file's path, or null if nothing
  /// has ever been discovered (including when no discovery state exists
  /// at all).
  Future<String?> writeProfileDraft() async {
    DiscoveryState state;
    final active = _discoveryState;
    if (active != null) {
      state = active;
    } else {
      try {
        state = await _loadDiscoveryState();
      } catch (_) {
        return null;
      }
    }
    if (state.ecus.values.every((ecu) => ecu.discovered.isEmpty)) {
      return null;
    }
    final draft = exportProfileDraft(
      state,
      id: 'didscout-draft',
      name: 'didscout discovery draft',
      description: 'Draft profile from on-device discovery, unverified.',
    );
    final directory = await _recordingsDirectory();
    final path =
        '${directory.path}/profile-draft-'
        '${DateTime.now().toUtc().millisecondsSinceEpoch}.toml';
    await File(path).writeAsString(draft);
    return path;
  }

  bool get canStart =>
      _phase == RecordingPhase.idle ||
      _phase == RecordingPhase.permissionDenied ||
      _phase == RecordingPhase.noAdapterFound ||
      _phase == RecordingPhase.finished ||
      _phase == RecordingPhase.error;

  bool get canStop => _phase == RecordingPhase.recording;

  bool get canShare =>
      _phase == RecordingPhase.finished && _bufferFilePath != null;

  /// The buffer file, plus the marker sidecar if any marker was recorded,
  /// ready to hand to a share sheet once [canShare].
  List<String> get shareableFiles => [?_bufferFilePath, ?markersFilePath];

  void _setPhase(RecordingPhase phase, [String? detail]) {
    _phase = phase;
    _statusDetail = detail;
    _vehicleDataReads.sync();
    notifyListeners();
  }

  /// Records a phase marker, mirroring [SessionMarkerLog.addPhase]; appended
  /// to the session's marker sidecar file once one exists. Entering or
  /// leaving [MarkerPhase.charge] arms/disarms the charging-round reminder;
  /// [phase]'s focus ECUs replace the previous phase's in discovery and
  /// focus sampling.
  void addPhase(MarkerPhase phase) {
    markers.addPhase(phase);
    _chargeReminder.phaseChanged(phase);
    if (phase != MarkerPhase.charge) {
      _chargeReminderVisible = false;
    }
    _discoveryEngine
      ?..handlePhaseChange()
      ..focusRequestHeaders = _focusRequestHeaders;
    _focusMoverCursor = 0;
    _focusRestCursor = 0;
    _scheduleTestplanRun();
    unawaited(_appendLatestMarker());
  }

  /// Records a free-text note marker, mirroring [SessionMarkerLog.addNote];
  /// appended to the session's marker sidecar file once one exists.
  void addNote(String text) {
    markers.addNote(text);
    unawaited(_appendLatestMarker());
  }

  /// Records a short-label event marker, mirroring [SessionMarkerLog.addEvent].
  void addEvent(String label) {
    markers.addEvent(label);
    unawaited(_appendLatestMarker());
  }

  /// Records a tile reading, mirroring [SessionMarkerLog.addReading]; the
  /// vehicle's live speed at read time, if any, is attached automatically.
  void addReading({
    required ReadingQuantity quantity,
    required num value,
    required DateTime readAt,
    required ReadingSource source,
    num? prefill,
    PrefillOrigin? prefillOrigin,
    num? liveValue,
    DateTime? liveReadAt,
    String? liveSource,
  }) {
    markers.addReading(
      quantity: quantity,
      value: value,
      unit: quantity.unit,
      readAt: readAt,
      source: source,
      prefill: prefill,
      prefillOrigin: prefillOrigin,
      liveValue: liveValue,
      liveReadAt: liveReadAt,
      liveSource: liveSource,
      speedKmh: _liveInfo.speedKmh,
    );
    unawaited(_appendLatestMarker());
  }

  /// The F197 name of an ECU addressed by [requestHeader], or null when
  /// none has one or discovery isn't running.
  String? ecuName(String requestHeader) => _discoveryState?.ecus.values
      .where((ecu) => ecu.requestHeader == requestHeader)
      .map((ecu) => ecu.f197Name)
      .nonNulls
      .firstOrNull;

  /// The experiments worth suggesting right now ([suggestedExperiments]):
  /// for the current phase, while stationary, whose target ECUs include
  /// one with found DIDs that is not paused asleep, least often completed
  /// on this vehicle first. Empty while discovery isn't running (not
  /// recording, or [AppSettings.scoutWhileRecording] off).
  List<Experiment> get experimentSuggestions {
    final state = _discoveryState;
    if (state == null) return const [];
    final now = _now();
    return suggestedExperiments(
      phase: markers.currentPhase,
      stationary: _isStationary(now),
      answeringRequestHeaders: {
        for (final ecu in state.ecus.values)
          if (ecu.discovered.isNotEmpty &&
              !(ecu.asleepUntil?.isAfter(now) ?? false))
            ecu.requestHeader,
      },
      completedCounts: state.experimentCompletions,
    );
  }

  /// Starts the experiment [id] from [experimentSuggestions]: records its
  /// `before` marker and reads [experimentReads] of its target ECUs, as
  /// [experimentRun] reports. Once those reads are in, [experimentRun]
  /// asks the owner for the action and the `action` marker is recorded. A
  /// no-op while another run is in progress or when [id] is not suggested
  /// right now.
  void startExperiment(String id) {
    final state = _discoveryState;
    if (_experimentActive || state == null) return;
    final experiment = experimentSuggestions
        .where((suggestion) => suggestion.id == id)
        .firstOrNull;
    if (experiment == null) return;
    if (experiment.isSeries) {
      _startSeries(experiment, state);
      return;
    }
    final now = _now();
    _experimentReads = experimentReads(
      state,
      experiment,
      includeProfileDids:
          _settings.recordingMode == RecordingMode.scoutAndRecordKnown,
      stationary: _isStationary(now),
      now: now,
    );
    _forgetFocusPayloads(_experimentReads);
    unawaited(
      _beginExperimentCapture(experiment, ExperimentCaptureStage.before),
    );
  }

  /// The owner took the action: records the `after` marker and reads the
  /// same DIDs again; once those reads are in, [experimentRun] asks the
  /// owner to undo the action and the `undo` marker is recorded. Fails
  /// the run instead when the vehicle is no longer stationary. A no-op
  /// unless [experimentRun] is waiting for the action.
  void confirmExperimentAction() {
    if (_experimentRun case ExperimentAwaitingAction(:final experiment)) {
      _resumeExperiment(experiment, ExperimentCaptureStage.after);
    }
  }

  /// The owner undid the action: records the `undone` marker and reads
  /// the same DIDs a third time; [experimentRun] then reports the
  /// changes. Fails the run instead when the vehicle is no longer
  /// stationary. A no-op unless [experimentRun] is waiting for the undo.
  void confirmExperimentUndo() {
    if (_experimentRun case ExperimentAwaitingUndo(:final experiment)) {
      _resumeExperiment(experiment, ExperimentCaptureStage.undone);
    }
  }

  /// Starts the [stage] capture of [experiment] after the owner's step,
  /// or fails the run when the vehicle is no longer stationary.
  void _resumeExperiment(Experiment experiment, ExperimentCaptureStage stage) {
    if (!_isStationary(_now())) {
      _failExperiment(ExperimentFailure.moving);
      return;
    }
    unawaited(_beginExperimentCapture(experiment, stage));
  }

  /// Starts the toggle series [experiment]: records its `before` marker and
  /// reads its [Experiment.watch] DIDs round after round, ahead of
  /// everything else, until the owner finishes or cancels. Fails the run
  /// when none of the DIDs has been found on an ECU that can be read now.
  void _startSeries(Experiment experiment, DiscoveryState state) {
    final now = _now();
    _experimentReads = seriesReads(
      state,
      experiment,
      stationary: _isStationary(now),
      now: now,
    );
    if (_experimentReads.isEmpty) {
      _experimentRun = ExperimentFailed(experiment, ExperimentFailure.noAnswer);
      notifyListeners();
      return;
    }
    _seriesPending = {};
    _seriesDeadline = null;
    _seriesRounds = 0;
    _seriesToggles = 0;
    _addExperimentStep(experiment.id, ExperimentStep.before);
    _experimentRun = ExperimentWatching(experiment, toggles: 0, rounds: 0);
    notifyListeners();
    unawaited(_queueSeriesRound());
  }

  /// The owner switched the thing under test: records a `toggle` marker at
  /// this moment. A no-op unless a toggle series is running.
  void toggleExperiment() {
    if (_experimentRun case ExperimentWatching(:final experiment)) {
      _seriesToggles++;
      _addExperimentStep(experiment.id, ExperimentStep.toggle);
      _experimentRun = ExperimentWatching(
        experiment,
        toggles: _seriesToggles,
        rounds: _seriesRounds,
      );
      notifyListeners();
    }
  }

  /// Ends the toggle series with a `finish` marker and counts the
  /// experiment as completed. A no-op unless a toggle series is running
  /// with at least [minSeriesToggles] switches.
  void finishExperiment() {
    if (_experimentRun case ExperimentWatching(
      :final experiment,
      :final toggles,
    ) when toggles >= minSeriesToggles) {
      _seriesPending = {};
      _addExperimentStep(experiment.id, ExperimentStep.finish);
      _discoveryState?.experimentCompletions.update(
        experiment.id,
        (count) => count + 1,
        ifAbsent: () => 1,
      );
      _experimentRun = ExperimentSeriesDone(
        experiment,
        toggles: toggles,
        rounds: _seriesRounds,
      );
      notifyListeners();
    }
  }

  /// Queues one round of the running series' reads as priority one-shots,
  /// unless one is in flight. A round the bridge finds too full is left to
  /// the next supervision tick; any other rejection ends the run.
  Future<void> _queueSeriesRound() async {
    final executor = _discoveryExecutor;
    if (executor == null ||
        _experimentRun is! ExperimentWatching ||
        _seriesPending.isNotEmpty ||
        _seriesQueuing) {
      return;
    }
    final (modules, steps) = probeBatch(_experimentReads);
    _seriesPending = {for (final step in steps) step.signalId};
    _seriesDeadline = _now().add(
      defaultBatchDeadlineBase +
          defaultBatchDeadlinePerStep * steps.length +
          _experimentBurstWait,
    );
    _seriesQueuing = true;
    try {
      await executor.submit(modules, steps, priority: true);
    } on ReadExecutorRejection catch (rejection) {
      _seriesPending = {};
      if (rejection.reason != SubmitRejectionReason.queueFull &&
          _experimentRun is ExperimentWatching) {
        _failExperiment(ExperimentFailure.rejected);
      }
    } finally {
      _seriesQueuing = false;
    }
  }

  /// Takes [result] if the series round in flight waits for it; the round
  /// ends with its last read and the next one is queued at once.
  bool _claimSeriesResult(ProbeResult result) {
    if (!_seriesPending.remove(result.signalId)) return false;
    if (_seriesPending.isEmpty) _finishSeriesRound();
    return true;
  }

  void _finishSeriesRound() {
    if (_experimentRun case ExperimentWatching(:final experiment)) {
      _seriesRounds++;
      _experimentRun = ExperimentWatching(
        experiment,
        toggles: _seriesToggles,
        rounds: _seriesRounds,
      );
      notifyListeners();
      unawaited(_queueSeriesRound());
    }
  }

  /// Abandons the experiment run in progress, recording its `cancelled`
  /// marker with reason [ExperimentFailure.cancelled]; reads already
  /// queued still run, their results are dropped.
  /// A no-op unless a run is in progress.
  void cancelExperiment() => _failExperiment(ExperimentFailure.cancelled);

  /// Clears a finished or failed [experimentRun]; a no-op while one is in
  /// progress.
  void dismissExperiment() {
    if (_experimentRun == null || _experimentActive) return;
    _experimentRun = null;
    notifyListeners();
  }

  void _addExperimentStep(
    String id,
    ExperimentStep step, {
    ExperimentFailure? reason,
  }) {
    markers.addExperimentStep(id, step, reason: reason);
    unawaited(_appendLatestMarker());
  }

  /// What the deadline of [_experimentReads] grows by because one of them
  /// addresses a chassis ECU and waits for that group's next burst.
  Duration get _experimentBurstWait =>
      _experimentReads.any(
        (read) => isChassisGatedRequestHeader(read.requestHeader),
      )
      ? gatedBatchDeadlineExtra
      : Duration.zero;

  /// Records the marker that starts the [stage] capture of [experiment]
  /// (`before`, `after` or `undone`) and queues [_experimentReads] for it.
  /// The capture completes once every read has returned
  /// ([_claimExperimentResult]) or at the deadline a discovery batch that
  /// size would get ([_superviseExperiment]).
  Future<void> _beginExperimentCapture(
    Experiment experiment,
    ExperimentCaptureStage stage,
  ) async {
    _addExperimentStep(experiment.id, switch (stage) {
      ExperimentCaptureStage.before => ExperimentStep.before,
      ExperimentCaptureStage.after => ExperimentStep.after,
      ExperimentCaptureStage.undone => ExperimentStep.undone,
    });
    final executor = _discoveryExecutor!;
    final (modules, steps) = probeBatch(_experimentReads);
    final capture = _ExperimentCapture(
      experiment: experiment,
      stage: stage,
      pending: {
        for (final read in _experimentReads)
          readSignalId(read): (header: read.requestHeader, did: read.did),
      },
      deadline: _now().add(
        defaultBatchDeadlineBase +
            defaultBatchDeadlinePerStep * _experimentReads.length +
            _experimentBurstWait,
      ),
    );
    _experimentCapture = capture;
    _experimentRun = capture.progress;
    notifyListeners();
    if (capture.pending.isEmpty) {
      _finishExperimentCapture();
      return;
    }
    try {
      await executor.submit(modules, steps);
    } on ReadExecutorRejection {
      if (identical(_experimentCapture, capture)) {
        _failExperiment(ExperimentFailure.rejected);
      }
    }
  }

  /// Drops the last focus payload of each of [reads], so the action an
  /// experiment asks for never counts as a value moving on its own.
  void _forgetFocusPayloads(List<EcuDidRead> reads) {
    for (final read in reads) {
      _focusPayloadHashes.remove(readSignalId(read));
    }
  }

  /// Takes [result] if the current focus sample is waiting for it, noting
  /// when its payload differs from that DID's previous focus read.
  bool _claimFocusResult(ProbeResult result) {
    if (!_focusPending.remove(result.signalId)) return false;
    if (result.status is ProbeOverflow) {
      _discoveryEngine?.quarantineOversized(result.signalId);
    }
    if (result.payload case final payload?) {
      final hash = Object.hashAll(payload);
      final previous = _focusPayloadHashes[result.signalId];
      _focusPayloadHashes[result.signalId] = hash;
      if (previous != null && previous != hash) {
        _focusMovedAt[result.signalId] = result.at;
      }
    }
    return true;
  }

  /// Takes [result] if the current experiment capture is waiting for it,
  /// keeping a positive payload in the capture's snapshot; NO DATA, an
  /// NRC, a timeout or a cancelled read just count as returned.
  bool _claimExperimentResult(ProbeResult result) {
    final capture = _experimentCapture;
    final read = capture?.pending.remove(result.signalId);
    if (capture == null || read == null) return false;
    if (result.payload case final payload?) {
      capture.snapshot.putIfAbsent(read.header, () => {})[read.did] =
          Uint8List.fromList(payload);
    }
    if (capture.pending.isEmpty) {
      _finishExperimentCapture();
    } else {
      _experimentRun = capture.progress;
      notifyListeners();
    }
    return true;
  }

  /// Folds one testplan probe result into discovery state, matching its
  /// request header against a known ECU: a survey-eligible positive
  /// reply is booked as discovered and reported through [DiscoveryEngine.
  /// onHit], the same path a regular discovery hit uses, so it enters the
  /// recurring survey; a timeout quarantines the DID into [EcuInfo.slow]
  /// so discovery (and the next run of this check) never requests it
  /// again. A no-op once no known ECU answers [probe]'s request header.
  void _handleTestplanResult(TestplanProbe probe, ProbeResult result) {
    final did = probe.did;
    final discoveryState = _discoveryState;
    if (did == null || discoveryState == null) return;
    final hit = discoveryState.ecus.entries
        .where((entry) => entry.value.requestHeader == probe.requestHeader)
        .firstOrNull;
    if (hit == null) return;
    final ecu = hit.value;
    if (probe.countsTowardSurvey) {
      if (result.payload case final payload?) {
        ecu.discovered.add(did);
        ecu.conditional.remove(did);
        _discoveryEngine?.onHit(hit.key, did, payload);
        return;
      }
    }
    if (result.status is ProbeTimeout) {
      ecu.slow.add(did);
      ecu.discovered.remove(did);
      ecu.conditional.remove(did);
    }
  }

  /// Ends the current capture with whatever returned: after the before
  /// capture, asks for the action; after the after capture, asks to undo
  /// it; after the undone capture, reports the changes and counts the
  /// experiment as completed. A capture in which no read returned a value
  /// fails the run.
  void _finishExperimentCapture() {
    final capture = _experimentCapture!;
    final experiment = capture.experiment;
    if (capture.snapshot.isEmpty) {
      _failExperiment(ExperimentFailure.noAnswer);
      return;
    }
    _experimentCapture = null;
    switch (capture.stage) {
      case ExperimentCaptureStage.before:
        _experimentBefore = capture.snapshot;
        _experimentRun = ExperimentAwaitingAction(experiment);
        _addExperimentStep(experiment.id, ExperimentStep.action);
      case ExperimentCaptureStage.after:
        _experimentAfter = capture.snapshot;
        _experimentRun = ExperimentAwaitingUndo(experiment);
        _addExperimentStep(experiment.id, ExperimentStep.undo);
      case ExperimentCaptureStage.undone:
        // Persisted by the next discovery tick: saving here could overlap
        // a save already in flight and corrupt the file.
        _discoveryState!.experimentCompletions.update(
          experiment.id,
          (count) => count + 1,
          ifAbsent: () => 1,
        );
        final changes = experimentChanges(
          before: _experimentBefore,
          after: _experimentAfter,
        );
        _experimentRun = ExperimentDone(
          experiment,
          changes: changes,
          notReturned: unreturnedChanges(
            changes: changes,
            undone: capture.snapshot,
          ),
          movingOnTheirOwn: {
            for (final read in _experimentReads)
              if (_focusMovedAt.containsKey(readSignalId(read)))
                (header: read.requestHeader, did: read.did),
          },
        );
        _forgetFocusPayloads(_experimentReads);
        _experimentBefore = const {};
        _experimentAfter = const {};
    }
    notifyListeners();
  }

  /// Ends the run in progress as failed for [failure], recording its
  /// `cancelled` marker with [failure] as the reason; a no-op unless a
  /// run is in progress.
  void _failExperiment(ExperimentFailure failure) {
    final run = _experimentRun;
    if (run == null || !_experimentActive) return;
    _experimentCapture = null;
    _seriesPending = {};
    _experimentBefore = const {};
    _experimentAfter = const {};
    _forgetFocusPayloads(_experimentReads);
    _experimentRun = ExperimentFailed(run.experiment, failure);
    _addExperimentStep(
      run.experiment.id,
      ExperimentStep.cancelled,
      reason: failure,
    );
    notifyListeners();
  }

  /// Fails the run in progress once the vehicle is no longer stationary
  /// -- experiments never run while moving -- and ends a capture whose
  /// deadline passed.
  void _superviseExperiment() {
    if (!_experimentActive) return;
    final now = _now();
    if (!_isStationary(now)) {
      _failExperiment(ExperimentFailure.moving);
      return;
    }
    final capture = _experimentCapture;
    if (capture != null && !now.isBefore(capture.deadline)) {
      _finishExperimentCapture();
    }
    if (_experimentRun is ExperimentWatching) {
      if (_seriesPending.isEmpty) {
        unawaited(_queueSeriesRound());
      } else if (!now.isBefore(_seriesDeadline!)) {
        _seriesPending = {};
        _finishSeriesRound();
      }
    }
  }

  Future<void> _appendLatestMarker() async {
    if (_bufferFilePath == null) {
      // No sidecar exists right now — the marker is held back and flushed
      // to the next one [start] creates.
      _unflushedMarkers.add(markers.markers.last);
      return;
    }
    // Readings/notes/events can still be entered after a recording has
    // ended (deliberately, by the owner, or because native stopped it) —
    // they land in the last recording's sidecar, flagged as not actually
    // belonging to a running recording.
    await _appendMarkerLine(
      markers.markers.last,
      tagInactive: _phase != RecordingPhase.recording,
    );
    notifyListeners();
  }

  Future<void> _appendMarkerLine(
    SessionMarker marker, {
    bool tagInactive = false,
  }) {
    var json = marker.toJson();
    if (tagInactive && marker is! PhaseMarker) {
      json = {...json, 'recording_active': false};
    }
    return _appendSidecarLine(markersFilePath!, json);
  }

  /// Appends [json] to the sidecar at [path] as one whole line. The write
  /// is synchronous: two concurrent async append-mode writes of a long
  /// line do interleave mid-line.
  static Future<void> _appendSidecarLine(
    String path,
    Map<String, dynamic> json,
  ) => Future.sync(
    () => File(
      path,
    ).writeAsStringSync('${jsonEncode(json)}\n', mode: FileMode.append),
  );

  /// Adopts a recording native is still running from before this
  /// controller existed, if any, and returns whether it did. The plugin's
  /// foreground service outlives the Flutter engine: a recreated UI that
  /// stayed idle beside it would never see the adapter again, since
  /// native rejects every scan while the recording holds the link.
  /// A no-op returning false unless [canStart].
  Future<bool> adoptRunningRecording() async {
    if (!canStart) return false;
    final ObdRecordingStateMessage state;
    try {
      state = await _bridge.recordingState();
    } catch (_) {
      // Native state unknown -- proceed as if nothing were running, which
      // is what a start did before adopting existed.
      return false;
    }
    final sessionId = state.sessionId;
    // Re-checked after the await: a concurrent adopt or start may have
    // claimed the controller meanwhile.
    if (state.state != ObdRecordingStateValueMessage.recording ||
        sessionId == null ||
        !canStart) {
      return false;
    }
    _setPhase(RecordingPhase.startingRecording);
    try {
      await _adoptSession(sessionId);
    } catch (error) {
      // Still reported as adopted: a scan instead would only fail again
      // while native holds the adapter.
      _setPhase(RecordingPhase.error, 'could not resume recording: $error');
    }
    return true;
  }

  Future<void> _adoptSession(String sessionId) async {
    try {
      _settings = await _loadSettings();
    } catch (_) {
      // Advisory, as in [start].
    }
    _chargeReminder = ChargeReminderScheduler(
      interval: _settings.chargeReminderInterval,
      clock: _clock,
    );
    _chargePhase = ChargePhaseDetector();
    _nativeStopAt = null;
    _nativeStopReason = null;
    _experimentRun = null;
    final directory = await _recordingsDirectory();
    final bufferFilePath = '${directory.path}/$sessionId.jsonl';
    final sidecar = File('$bufferFilePath.markers.jsonl');
    final sidecarModuleIds = <String>{};
    PhaseMarker? lastPhase;
    if (sidecar.existsSync()) {
      for (final line in await sidecar.readAsLines()) {
        try {
          final json = jsonDecode(line) as Map<String, dynamic>;
          switch (json['type']) {
            case 'plan' || 'modules':
              for (final module in json['modules'] as List<dynamic>) {
                sidecarModuleIds.add(
                  (module as Map<String, dynamic>)['id'] as String,
                );
              }
            case 'phase':
              lastPhase = PhaseMarker(
                at: DateTime.parse(json['at'] as String),
                phase: MarkerPhase.values.byName(json['phase'] as String),
              );
          }
        } catch (_) {
          // A line torn by the killed process that wrote it; the rest of
          // the sidecar still holds.
        }
      }
    }
    if (lastPhase != null && markers.currentPhase == null) {
      markers.restorePhase(lastPhase.phase, lastPhase.at);
      _chargeReminder.phaseChanged(lastPhase.phase);
    }
    DiscoveryState discoveryState;
    try {
      discoveryState = await _loadDiscoveryState();
    } catch (_) {
      // As in [start]: no discovered DIDs this time rather than no
      // recording.
      discoveryState = DiscoveryState();
    }
    _restoreLearnedChassisEcus(discoveryState);
    _sessionId = sessionId;
    _bufferFilePath = bufferFilePath;
    final unflushed = List.of(_unflushedMarkers);
    _unflushedMarkers.clear();
    for (final marker in unflushed) {
      await _appendMarkerLine(marker);
    }
    _setPhase(RecordingPhase.recording);
    _startTicking();
    _startDiscovery(discoveryState, sidecarModuleIds);
  }

  /// Runs the whole connect-and-record flow, or adopts a recording native
  /// is still running ([adoptRunningRecording]). A no-op unless
  /// [canStart].
  Future<void> start() async {
    if (!canStart) return;
    if (await adoptRunningRecording() || !canStart) return;
    _sessionId = null;
    _bufferFilePath = null;
    _nativeStopAt = null;
    _nativeStopReason = null;
    _connectionStatus = null;
    _reconnectingSince = null;
    _reconnectPollAttempts = 0;
    _experimentRun = null;
    try {
      _settings = await _loadSettings();
    } catch (_) {
      // Settings are advisory — a store that's unavailable or corrupt must
      // never stop a recording from starting; keep whatever was last
      // applied (the defaults, the first time).
    }
    _chargeReminder = ChargeReminderScheduler(
      interval: _settings.chargeReminderInterval,
      clock: _clock,
    );
    _chargePhase = ChargePhaseDetector();
    try {
      _setPhase(RecordingPhase.requestingPermissions);
      var permission = await _bridge.permissionStatus();
      if (permission == ObdPermissionStatusMessage.denied) {
        // The plugin only reports the current state; the system dialogs have to
        // come from the app.
        await _requestRuntimePermissions(_blePermissions);
        permission = await _bridge.requestPermissions();
      }
      if (permission == ObdPermissionStatusMessage.denied) {
        // Android 11 and older need location for BLE scanning.
        await _requestRuntimePermissions(const [
          ph.Permission.locationWhenInUse,
        ]);
        permission = await _bridge.requestPermissions();
      }
      if (permission != ObdPermissionStatusMessage.granted) {
        _setPhase(RecordingPhase.permissionDenied, permission.name);
        return;
      }

      ObdAdapterMessage? adapter;
      final remembered = _lastAdapter;
      if (remembered != null) {
        _setPhase(
          RecordingPhase.connecting,
          remembered.advertisedName ?? remembered.handle,
        );
        try {
          final fastLink = await _bridge
              .connect(remembered.handle)
              .timeout(_fastReconnectTimeout);
          if (fastLink.state == ObdLinkStateValueMessage.connected) {
            adapter = remembered;
          }
        } on TimeoutException {
          try {
            // Cancels the stuck native connect attempt so its own
            // activeHandle doesn't block the scan path's own connect below.
            await _bridge.disconnect();
          } catch (_) {
            // Best-effort -- see the fast path's own catch below.
          }
        } catch (_) {
          // A failed fast reconnect is never fatal -- fall through to the
          // ordinary scan path exactly as if no adapter had been remembered.
        }
      }
      if (adapter == null) {
        _setPhase(RecordingPhase.scanning);
        final adapters = await _bridge.scanAdapters(_scanDurationMs);
        final found = _strongestAdapter(adapters);
        if (found == null) {
          _setPhase(RecordingPhase.noAdapterFound);
          return;
        }
        adapter = found;

        _setPhase(
          RecordingPhase.connecting,
          adapter.advertisedName ?? adapter.handle,
        );
        final link = await _bridge.connect(adapter.handle);
        if (link.state != ObdLinkStateValueMessage.connected) {
          _setPhase(RecordingPhase.error, 'connect failed: ${link.state.name}');
          return;
        }
      }
      _lastAdapter = adapter;

      await _bridge.configure(
        ObdBridgeConfigMessage(
          activityClassName: 'de.noctunix.didscout_app.MainActivity',
          smallIconResourceName: 'ic_stat_didscout',
          sharedPreferencesName: 'didscout_bridge',
          bufferFormatId: 'didscout-buffer',
        ),
      );

      final directory = await _recordingsDirectory();
      final sessionId = _sessionIdFactory();
      final bufferFilePath = '${directory.path}/$sessionId.jsonl';

      DiscoveryState discoveryState;
      try {
        discoveryState = await _loadDiscoveryState();
      } catch (_) {
        // A corrupt/unavailable discovery state must never stop a
        // recording from starting; the plan simply carries no extra
        // discovered DIDs this time.
        discoveryState = DiscoveryState();
      }
      _restoreLearnedChassisEcus(discoveryState);
      try {
        if (await learnFromRecordings(discoveryState, directory)) {
          await _saveDiscoveryState(discoveryState);
        }
      } on FileSystemException {
        // Learning only stretches sampling intervals; an unreadable
        // recording must never stop a new one from starting.
      }

      _setPhase(RecordingPhase.startingRecording);
      final groupedReads = bmsGroupedReads(_settings, discoveryState);
      final plan = buildRecordingPlan(_settings, discoveryState, groupedReads);
      final started = await _bridge.startRecording(
        ObdStartRecordingRequest(
          sessionId: sessionId,
          vehicleId: sessionId,
          bufferFilePath: bufferFilePath,
          startedAtEpochMs: DateTime.now().millisecondsSinceEpoch,
          plan: plan,
          options: ObdRecordingOptionsMessage(holdWakeLock: true),
          notification: ObdRecordingNotificationMessage(
            channelName: 'didscout recording',
            title: 'didscout recording',
            body: 'Recording a read-only vehicle session',
            stopActionLabel: 'Stop',
          ),
        ),
      );
      if (!started) {
        _setPhase(RecordingPhase.error, 'recording did not start');
        return;
      }

      _sessionId = sessionId;
      _bufferFilePath = bufferFilePath;
      // The sidecar always exists once a recording has started, with the
      // actually-sent plan as its first line — created here, not lazily on
      // the first marker.
      final appVersion = await _loadAppVersion();
      await File('$bufferFilePath.markers.jsonl').writeAsString(
        '${jsonEncode(planSidecarLine(plan, appVersion: appVersion))}\n',
      );
      // [markers] outlives a recording; only what no earlier sidecar has
      // received yet belongs in this one.
      final unflushed = List.of(_unflushedMarkers);
      _unflushedMarkers.clear();
      for (final marker in unflushed) {
        await _appendMarkerLine(marker);
      }
      _setPhase(
        RecordingPhase.recording,
        adapter.advertisedName ?? adapter.handle,
      );
      _startTicking();
      _startDiscovery(discoveryState, {
        for (final module in plan.modules) module.moduleId,
      });
    } catch (error) {
      _setPhase(RecordingPhase.error, error.toString());
    }
  }

  /// Stops the active recording, making it shareable. A no-op unless
  /// [canStop]. [reason], when given (e.g. a power-only setting reacting to
  /// unplugging), is recorded the same way a native-initiated stop is, so
  /// [nativeStopBanner] surfaces it too.
  Future<void> stop({String? reason}) async {
    if (!canStop) return;
    final sessionId = _sessionId;
    if (sessionId == null) {
      _setPhase(RecordingPhase.error, 'no active session');
      return;
    }
    _stopTicking();
    _stopInFlight = true;
    try {
      await _teardownDiscovery();
    } finally {
      _stopInFlight = false;
    }
    _setPhase(RecordingPhase.stopping);
    try {
      await _bridge.stopRecording(sessionId);
      if (reason != null) {
        _nativeStopAt = DateTime.now().toUtc();
        _nativeStopReason = reason;
      }
      try {
        // Native keeps the GATT link up across a stop for its own, unrelated
        // reuse case, but the OBDLink CX stops BLE-advertising once a GATT
        // link to it exists, so the next start's scan would never find it
        // again without this.
        await _bridge.disconnect();
      } catch (_) {
        // Best-effort -- a disconnect failure must never block stopping.
      }
      _setPhase(RecordingPhase.finished);
    } catch (error) {
      _setPhase(RecordingPhase.error, error.toString());
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _stopTicking();
    unawaited(_teardownDiscovery());
    super.dispose();
  }

  bool _disposed = false;

  /// A tick, live-state poll or discovery pump already awaiting the bridge
  /// when [dispose] runs still finishes afterwards; its update has nobody
  /// left to notify.
  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  void _startTicking() {
    _tickTimer?.cancel();
    _tickTimer = Timer.periodic(_tickInterval, (_) => unawaited(_tick()));
  }

  void _stopTicking() {
    _tickTimer?.cancel();
    _tickTimer = null;
    _finReadQueued = false;
    _liveInfo = LiveVehicleInfo.empty;
    _speedReadAt = null;
    _linkState = null;
    _connectionStatus = null;
    _reconnectingSince = null;
    _reconnectPollAttempts = 0;
  }

  void _attachOneShotEvents() {
    if (_oneShotEventsAttached) return;
    ObdEventsApi.setUp(_OneShotEventsBridge(_handleOneShotResult));
    _oneShotEventsAttached = true;
  }

  /// Whether a [readBattery12vNow] read is queued and has not been
  /// answered yet.
  bool get battery12vReadPending {
    final requestedAt = _battery12vRequestedAt;
    return requestedAt != null &&
        _now().difference(requestedAt) < _battery12vRequestTimeout;
  }

  /// Queues one read of the 12 V battery DID ahead of the discovery
  /// backlog, so its tile need not wait for the next one-minute step. A
  /// no-op outside a recording or while such a read is still pending; a
  /// read the bridge refuses (queue full, recording just ended) leaves
  /// nothing pending.
  Future<void> readBattery12vNow() async {
    if (_phase != RecordingPhase.recording || battery12vReadPending) return;
    _battery12vRequestedAt = _now();
    notifyListeners();
    try {
      final result = await _bridge.enqueueOneShot(const [], [
        ObdStepMessage(
          signalId: battery12vSignalId,
          moduleId: 'module6',
          command: battery12vCommand,
          responseHeader: module6ResponseHeader,
          intervalMs: 0,
          priority: true,
        ),
      ]);
      if (result == ObdOneShotEnqueueResultMessage.accepted) return;
    } catch (_) {
      // No link or no recording: there is nothing to wait for.
    }
    _battery12vRequestedAt = null;
    notifyListeners();
  }

  /// Queues the recording's one read of the vehicle identification number
  /// from the gateway, as a priority one-shot; the reply is kept in the
  /// recording's buffer like any other and nowhere else. Tried again on
  /// every tick until the bridge accepts it.
  Future<void> _readFinOnce() async {
    _finReadQueued = true;
    var accepted = false;
    try {
      accepted =
          await _bridge.enqueueOneShot(const [], [
            ObdStepMessage(
              signalId: finSignalId,
              moduleId: 'module6',
              command: finCommand,
              responseHeader: module6ResponseHeader,
              intervalMs: 0,
              priority: true,
            ),
          ]) ==
          ObdOneShotEnqueueResultMessage.accepted;
    } catch (_) {
      // No link or no recording yet: the next tick tries again.
    }
    if (!accepted) _finReadQueued = false;
  }

  /// Queues the reads of the four tyre slots ([tyresCommands]) as one
  /// batch of priority one-shots, which the poller reads in the chassis
  /// group's next burst. Queues nothing unless reads are allowed, the
  /// vehicle's speed is fresh and at least [tyresMinSpeedKmh], the last
  /// accepted batch is at least [minInterval] old and all of its results
  /// have arrived or [_tyresResultTimeout] has passed. A batch the bridge
  /// refuses counts as not queued.
  Future<void> _readTyres({required Duration minInterval}) async {
    if (!_vehicleDataReadsAllowed || _tyresQueuing) return;
    final now = _now();
    final speedKmh = _freshSpeedKmh(now);
    if (speedKmh == null || speedKmh < tyresMinSpeedKmh) return;
    if (_tyresAcceptedAt case final acceptedAt?) {
      final sinceAccepted = now.difference(acceptedAt);
      if (sinceAccepted < minInterval) return;
      if (_tyresPending.isNotEmpty) {
        if (sinceAccepted < _tyresResultTimeout) return;
        _tyresPending.clear();
      }
    }
    _tyresQueuing = true;
    var accepted = false;
    try {
      accepted =
          await _bridge.enqueueOneShot(
            [withGatedGroups(tyresModule())],
            [
              for (final MapEntry(key: signalId, value: command)
                  in tyresCommands.entries)
                ObdStepMessage(
                  signalId: signalId,
                  moduleId: tyresModuleId,
                  command: command,
                  responseHeader: tyresResponseHeader,
                  intervalMs: 0,
                  priority: true,
                ),
            ],
          ) ==
          ObdOneShotEnqueueResultMessage.accepted;
    } catch (_) {
      // No link or no recording: nothing was queued.
    } finally {
      _tyresQueuing = false;
    }
    // A recording that ended meanwhile has dropped the batch with its
    // queue.
    if (!accepted || !_vehicleDataReadsAllowed) return;
    _tyresAcceptedAt = now;
    _tyresPending.addAll(tyresCommands.keys);
  }

  /// Reads what the vehicle itself reports for [quantity] now, ahead of the
  /// discovery backlog: the owner is about to type its reading off a
  /// display, or just did, and the recording should hold vehicle values
  /// from that moment to compare it with.
  ///
  /// The entries of [readingSourceSignalIds] for [quantity] are queued as
  /// priority one-shots under the signal ids of their plan steps, so the
  /// samples land in the same signals of the recording; a signal whose
  /// previous such read has neither returned a result nor is 15 s old is
  /// left out. A tyre quantity queues the four tyre slots instead, while
  /// the vehicle does [tyresMinSpeedKmh] or more, the batch before has
  /// returned its results and was accepted at least 10 s ago. Nothing is
  /// queued for a quantity without a source, outside a recording or while
  /// one stops.
  ///
  /// Returns at once and throws nothing: reads the bridge refuses are
  /// dropped. Listeners are not notified.
  void readSourcesOf(ReadingQuantity quantity) {
    if (quantity.isTyre) {
      unawaited(_readTyres(minInterval: _tyresReadingMinInterval));
    } else if (readingSourceSignalIds[quantity] case final signalIds?) {
      unawaited(_readSources(signalIds));
    }
  }

  /// Queues one priority one-shot for each of [signalIds] (keys of
  /// [liveSignalSpecs]) that has no read of [readSourcesOf] outstanding,
  /// on the plan's own modules. Reads the bridge refuses leave nothing
  /// outstanding.
  Future<void> _readSources(List<String> signalIds) async {
    if (!_vehicleDataReadsAllowed) return;
    final now = _now();
    final due = [
      for (final signalId in signalIds)
        if (switch (_sourceReadsPending[signalId]) {
          final requestedAt? =>
            now.difference(requestedAt) >= _sourceReadTimeout,
          null => true,
        })
          signalId,
    ];
    if (due.isEmpty) return;
    final steps = <ObdStepMessage>[];
    for (final signalId in due) {
      final spec = liveSignalSpecs[signalId]!;
      steps.add(
        ObdStepMessage(
          signalId: signalId,
          moduleId: spec.moduleId,
          command: spec.command,
          responseHeader: spec.responseHeader,
          intervalMs: 0,
          priority: true,
        ),
      );
      _sourceReadsPending[signalId] = now;
    }
    try {
      final result = await _bridge.enqueueOneShot(const [], steps);
      if (result == ObdOneShotEnqueueResultMessage.accepted) return;
    } catch (_) {
      // Queue full, no link or no recording: there is nothing to wait
      // for.
    }
    due.forEach(_sourceReadsPending.remove);
  }

  void _handleOneShotResult(ObdSignalExchangeMessage result) {
    if (result.signalId == finSignalId) {
      return;
    }
    // The sample of a read of [readSourcesOf] is in the recording, which
    // is all it is for. Discovery, which reads some of these DIDs under
    // the same signal ids, must not take the result for one of its own.
    final sourceRead = _sourceReadsPending.remove(result.signalId) != null;
    if (tyresCommands.containsKey(result.signalId)) {
      // Whatever the outcome, this read is done: obdbridge reports the
      // rest of a batch as cancelled once one read on the ECU drew no
      // answer.
      final ownRead = _tyresPending.remove(result.signalId);
      // A result arriving after the recording stopped must not refill
      // what ending it cleared.
      if (_vehicleDataReadsAllowed && _holdTyreExchange(result)) {
        unawaited(_pollLiveState());
      }
      // Discovery scans the tyre ECU under the same signal ids: a result
      // no tyre batch waits for answers a read of its scan.
      if (!ownRead) _discoveryExecutor?.deliverOneShotResult(result);
    } else if (result.signalId == battery12vSignalId &&
        _battery12vRequestedAt != null) {
      _battery12vRequestedAt = null;
      _holdBattery12vExchange(result);
      unawaited(_pollLiveState());
    } else if (onDemandSignals[result.signalId] case final signal?) {
      _vehicleDataReads.handleResult(signal, result);
    } else if (!sourceRead) {
      _discoveryExecutor?.deliverOneShotResult(result);
    }
  }

  /// Reports whether the vehicle data page is on screen, given as
  /// [visible]. While it is and a recording is running, a timer of 10 s
  /// reads the fast signals of [onDemandSignals] on every tick and all of
  /// them on every [vehicleDataFullEveryTicks]th, as priority one-shots;
  /// a full batch is queued at once. A batch leaves out every signal whose
  /// previous read has not been answered yet, and a full batch the bridge
  /// refuses is tried again on every tick until one is accepted. Neither
  /// the timer nor any new read exists while the page is hidden or nothing
  /// is recording, and a recording that starts while the flag is still set
  /// starts them.
  ///
  /// Does not notify listeners before it returns, so it may be called from
  /// a widget's `dispose` or a post-frame callback. Does nothing once the
  /// controller is disposed. Throws nothing: a read the bridge refuses is
  /// dropped.
  void setVehicleDataVisible(bool visible) {
    if (_disposed) return;
    _vehicleDataReads.visible = visible;
    _vehicleDataReads.sync();
  }

  /// Whether a refresh asked for through [refreshVehicleData] is under
  /// way: neither have all the reads it waits for reported a result, nor
  /// has [defaultVehicleDataRefreshTimeout] passed. The batches the timer
  /// of [setVehicleDataVisible] queues by itself never set it. Listeners
  /// are notified when this changes.
  bool get vehicleDataRefreshPending => _vehicleDataReads.refreshPending;

  /// Reads all of [onDemandSignals] now, as one batch of priority
  /// one-shots; a signal whose previous read has not been answered yet is
  /// not queued again, the refresh waits for that read instead. Does
  /// nothing outside a recording. While a refresh is still pending,
  /// returns that refresh's future instead of starting another.
  ///
  /// Returns a future that completes once every signal has reported the
  /// result of its read, whatever its transport outcome, or after 15 s,
  /// whichever is first. It never completes with an error: reads the
  /// bridge refuses (queue full, no recording, a platform exception) are
  /// just not waited for, and are tried again on the next tick of the
  /// timer of [setVehicleDataVisible], if that timer runs.
  Future<void> refreshVehicleData() => _vehicleDataReads.refresh();

  /// Whether on-demand reads may be queued: a disposed controller must
  /// arm no timer, and reads queued while [stop] tears the recording down
  /// would outlive the state that tracks them.
  bool get _vehicleDataReadsAllowed =>
      !_disposed && !_stopInFlight && _phase == RecordingPhase.recording;

  /// Names [modules] in the sidecar when it does not yet, so the batch's
  /// one-shot rows can be mapped to their headers.
  void _recordOnDemandModules(List<ProbeModule> modules) {
    final path = markersFilePath;
    final recordedIds = _sidecarModuleIds;
    if (path == null || recordedIds == null) return;
    _recordOneShotModules(path, recordedIds, modules);
  }

  /// Remembers the tyre values [exchange] (a reply to one tyre DID) carries
  /// until the recording stops; anything but a valid reply changes nothing.
  ///
  /// Returns whether the ECU answered with a positive reply, values or not.
  bool _holdTyreExchange(ObdSignalExchangeMessage exchange) {
    final command = tyresCommands[exchange.signalId];
    final raw = exchange.rawResponseText;
    final receivedAtEpochMs = exchange.receivedAtEpochMs;
    if (command == null ||
        exchange.transport != ObdTransportStatusMessage.ok ||
        raw == null ||
        receivedAtEpochMs == null) {
      return false;
    }
    final payload = decodePositivePayload(command, raw, tyresResponseHeader);
    if (payload == null) return false;
    final tyre = decodeTyreReading(payload);
    if (tyre == null) return true;
    final at = DateTime.fromMillisecondsSinceEpoch(receivedAtEpochMs);
    _tyreHeld[tyre.pressure] = (value: tyre.pressureBar, at: at);
    _tyreHeld[tyre.temp] = (value: tyre.tempC, at: at);
    return true;
  }

  /// Keeps the 12 V battery state [exchange] (a one-shot reply) carries,
  /// see [_holdBattery12v]; anything but a valid reply changes nothing.
  void _holdBattery12vExchange(ObdSignalExchangeMessage exchange) {
    final raw = exchange.rawResponseText;
    final receivedAtEpochMs = exchange.receivedAtEpochMs;
    if (exchange.transport != ObdTransportStatusMessage.ok ||
        raw == null ||
        receivedAtEpochMs == null) {
      return;
    }
    final payload = decodePositivePayload(
      battery12vCommand,
      raw,
      module6ResponseHeader,
    );
    final reading = payload == null ? null : decodeBattery12v(payload);
    if (reading == null) return;
    _holdBattery12v(
      reading,
      DateTime.fromMillisecondsSinceEpoch(receivedAtEpochMs),
    );
  }

  /// Holds [reading], received [at], unless the one already held is newer:
  /// the recurring step's latest sample can be older than an on-demand
  /// read's.
  void _holdBattery12v(Battery12vReading reading, DateTime at) {
    final held = _battery12vHeld;
    if (held != null && held.at.isAfter(at)) return;
    _battery12vHeld = (reading: reading, at: at);
  }

  /// Makes the ECUs [discoveryState] knows to answer only in the chassis
  /// group's bursts members of that group, for every module built from
  /// here on: the plan's and those of the one-shot batches.
  void _restoreLearnedChassisEcus(DiscoveryState discoveryState) {
    learnedChassisRequestHeaders
      ..clear()
      ..addAll(discoveryState.gatedRequestHeaders);
  }

  /// Starts the discovery engine, focus sampling ([_sampleFocus]) and
  /// experiment supervision ([_superviseExperiment]) for the recording
  /// that just started or was adopted, whose sidecar already lists the
  /// modules in [sidecarModuleIds], when [AppSettings.scoutWhileRecording]
  /// is on; a no-op otherwise, and [discoveryUiState] then stays null and
  /// [experimentSuggestions] empty for the whole recording.
  void _startDiscovery(
    DiscoveryState discoveryState,
    Set<String> sidecarModuleIds,
  ) {
    _attachOneShotEvents();
    _sidecarModuleIds = sidecarModuleIds;
    if (!_settings.scoutWhileRecording) return;
    _discoveryState = discoveryState;
    final sidecarPath = markersFilePath!;
    final executor = BridgeReadExecutor(
      _bridge,
      onAccepted: (modules) =>
          _recordOneShotModules(sidecarPath, sidecarModuleIds, modules),
      // Focus first: a focus read queued before an experiment capture
      // must not stand in for the capture's own read of the same DID.
      // The testplan check needs no claim here -- every signal id in its
      // catalogue is unique to it, so it subscribes to `executor.results`
      // directly instead, the same way `DiscoveryEngine` does.
      claimResult: (result) =>
          _claimFocusResult(result) ||
          _claimExperimentResult(result) ||
          _claimSeriesResult(result),
    );
    _discoveryExecutor = executor;
    _sessionDiscoveryHits = 0;
    final engine =
        DiscoveryEngine(
            executor: executor,
            state: discoveryState,
            onHit: (_, _, _) => _sessionDiscoveryHits++,
            batchSize: _settings.discoveryBatchSize,
          )
          ..focusRequestHeaders = _focusRequestHeaders
          ..sweepGatedGroupId = chassisGatedGroupId
          ..gatedRequestHeaders = {
            ...chassisGatedRequestHeaders,
            ...discoveryState.gatedRequestHeaders,
          }
          ..onGatedEcuFound = learnedChassisRequestHeaders.add;
    _discoveryEngine = engine;
    _testplanCheck = TestplanCheck(
      executor: executor,
      onResult: _handleTestplanResult,
    );
    _scheduleTestplanRun();
    _savedDiscoveryJson = jsonEncode(discoveryState.toJson());
    final stationary = _isStationary(_now());
    _discoveryUiState = buildDiscoveryUiState(
      engine: engine,
      stationary: stationary,
      now: _now(),
      sessionHits: _sessionDiscoveryHits,
      allowedToRun: stationary || _settings.scoutWhileDriving,
    );
    _discoveryTimer = Timer.periodic(_discoveryPumpInterval, (_) {
      _superviseExperiment();
      unawaited(_pumpDiscovery());
    });
    _focusTimer = Timer.periodic(
      _focusSampleInterval,
      (_) => unawaited(_sampleFocus()),
    );
  }

  /// Schedules a testplan check run [_testplanInitialDelay] out, for
  /// whatever phase is current once it fires -- called once discovery
  /// starts (the "shortly after connecting" trigger) and again on every
  /// [addPhase], replacing any still-pending timer so a phase flipped
  /// through quickly schedules one run, not one per flip.
  void _scheduleTestplanRun() {
    _testplanTimer?.cancel();
    _testplanTimer = Timer(_testplanInitialDelay, () {
      unawaited(_testplanCheck?.runForPhase(markers.currentPhase));
    });
  }

  /// Request headers of the current phase's focus ECUs; empty while no
  /// phase is set.
  Set<String> get _focusRequestHeaders =>
      phaseFocusRequestHeaders[markers.currentPhase] ?? const {};

  /// Queues the next [maxPhaseFocusReads] of the current phase's
  /// [phaseFocusReads], continuing where the previous sample left off
  /// ([probeBatch]). Skipped while the previous sample's reads are
  /// unanswered, up to the deadline a discovery batch that size would get,
  /// and while [AppSettings.keepSamplingFoundDids] is off; a rejected
  /// batch is simply left to the next sample. The target ECUs of an
  /// experiment capture in progress are left out; the capture reads them
  /// itself.
  Future<void> _sampleFocus() async {
    final executor = _discoveryExecutor;
    final discoveryState = _discoveryState;
    final now = _now();
    if (executor == null ||
        discoveryState == null ||
        !_settings.keepSamplingFoundDids ||
        (_focusPending.isNotEmpty && now.isBefore(_focusDeadline!))) {
      return;
    }
    _focusPending.clear();
    final reads = phaseFocusReads(
      discoveryState,
      // An experiment's target ECUs stay out for the whole run: a focus
      // read between its captures would see the owner's action.
      _focusRequestHeaders.difference({
        if (_experimentActive) ...?_experimentRun?.experiment.targetHeaders,
      }),
      stationary: _isStationary(now),
      now: now,
    );
    final next = nextFocusSample(
      reads,
      isMover: (read) {
        final movedAt = _focusMovedAt[readSignalId(read)];
        return movedAt != null && now.difference(movedAt) < focusMoverWindow;
      },
      moverCursor: _focusMoverCursor,
      restCursor: _focusRestCursor,
    );
    if (next.sample.isEmpty) return;
    final (modules, steps) = probeBatch(next.sample);
    _focusPending.addAll(steps.map((step) => step.signalId));
    _focusDeadline = now.add(
      defaultBatchDeadlineBase +
          defaultBatchDeadlinePerStep * next.sample.length,
    );
    _focusMoverCursor = next.moverCursor;
    _focusRestCursor = next.restCursor;
    try {
      await executor.submit(modules, steps);
    } on ReadExecutorRejection {
      if (identical(_discoveryExecutor, executor)) _focusPending.clear();
    }
  }

  /// Appends a `{"type":"modules",…}` line to the sidecar at [sidecarPath]
  /// for every module in [modules] that has a known responder and is not
  /// in [recordedIds] yet, adding it there. One-shot rows of a module the
  /// plan line doesn't name can then still be mapped to their headers;
  /// a sweep module without a responder can't be, so it is left out.
  void _recordOneShotModules(
    String sidecarPath,
    Set<String> recordedIds,
    List<ProbeModule> modules,
  ) {
    final added = [
      for (final module in modules)
        if (module.responseHeader case final responseHeader?)
          if (recordedIds.add(module.id))
            {
              'id': module.id,
              'request': module.requestHeader,
              'response': responseHeader,
              'protocol': module.protocol.toString(),
            },
    ];
    if (added.isEmpty) return;
    unawaited(
      _appendSidecarLine(sidecarPath, {
        'type': 'modules',
        'at': _now().toUtc().toIso8601String(),
        'modules': added,
      }),
    );
  }

  /// Guards [_pumpDiscovery] against overlapping ticks: [DiscoveryEngine]
  /// isn't designed to have [DiscoveryEngine.pump] called again before a
  /// previous call finished, and the pump interval can be shorter than one
  /// round-trip through a slow or heavily-loaded one-shot queue.
  bool _discoveryPumpInFlight = false;

  /// One discovery scheduler tick: skips [DiscoveryEngine.pump] entirely
  /// while the vehicle is moving and [AppSettings.scoutWhileDriving] is
  /// off (the engine's own safety blocklist in `did_order.dart` applies
  /// regardless of this setting, inside `pump` itself), persists
  /// [_discoveryState] whenever it changed since it was last persisted,
  /// and always refreshes [discoveryUiState].
  Future<void> _pumpDiscovery() async {
    if (_discoveryPumpInFlight) return;
    final engine = _discoveryEngine;
    final discoveryState = _discoveryState;
    if (engine == null || discoveryState == null) return;
    _discoveryPumpInFlight = true;
    try {
      await _pumpDiscoveryOnce(engine, discoveryState);
    } finally {
      _discoveryPumpInFlight = false;
    }
  }

  Future<void> _pumpDiscoveryOnce(
    DiscoveryEngine engine,
    DiscoveryState discoveryState,
  ) async {
    final now = _now();
    final stationary = _isStationary(now);
    final allowedToRun = stationary || _settings.scoutWhileDriving;
    if (allowedToRun) {
      // A rejected enqueue (queue full, or no active recording while the
      // plugin reconnects) is backed off and retried inside `engine.pump`
      // itself until it is accepted or the engine is cancelled, so this
      // never throws.
      await engine.pump(stationary: stationary, now: now);
      // `_teardownDiscovery` may have run while the await above was
      // in flight (it never awaits this call itself -- see `cancel`'s
      // doc comment): once that happened, this engine is no longer
      // `_discoveryEngine` and nothing below may touch persisted state
      // or notify listeners on a controller that could itself be
      // disposed by now.
      if (!identical(_discoveryEngine, engine)) {
        return;
      }
    }
    final json = jsonEncode(discoveryState.toJson());
    if (json != _savedDiscoveryJson) {
      _savedDiscoveryJson = json;
      await _saveDiscoveryState(discoveryState);
    }
    _discoveryUiState = buildDiscoveryUiState(
      engine: engine,
      stationary: stationary,
      now: now,
      sessionHits: _sessionDiscoveryHits,
      allowedToRun: allowedToRun,
    );
    notifyListeners();
  }

  /// Stops and persists discovery for the recording that just ended (or is
  /// ending), failing an experiment run in progress, called from every
  /// exit path ([stop], [_handleNativeStop], [dispose]) -- a no-op if
  /// discovery was never started for it.
  Future<void> _teardownDiscovery() async {
    _failExperiment(ExperimentFailure.recordingStopped);
    _discoveryTimer?.cancel();
    _discoveryTimer = null;
    _focusTimer?.cancel();
    _focusTimer = null;
    _focusPending.clear();
    _focusMoverCursor = 0;
    _focusRestCursor = 0;
    _focusPayloadHashes.clear();
    _focusMovedAt.clear();
    _testplanTimer?.cancel();
    _testplanTimer = null;
    if (_testplanCheck case final check?) {
      _lastFaultMemories = check.faultMemories;
      check.dispose();
    }
    _testplanCheck = null;
    final engine = _discoveryEngine;
    final discoveryState = _discoveryState;
    _discoveryEngine = null;
    _discoveryExecutor?.dispose();
    _discoveryExecutor = null;
    _discoveryState = null;
    _savedDiscoveryJson = null;
    _discoveryUiState = null;
    _sessionDiscoveryHits = 0;
    engine?.dispose();
    if (_oneShotEventsAttached) {
      ObdEventsApi.setUp(null);
      _oneShotEventsAttached = false;
    }
    _vehicleDataReads.reset();
    _sidecarModuleIds = null;
    _tyreHeld.clear();
    _battery12vHeld = null;
    _vehicleData.clear();
    _battery12vRequestedAt = null;
    _tyresPending.clear();
    _tyresAcceptedAt = null;
    _sourceReadsPending.clear();
    if (discoveryState != null) {
      try {
        await _saveDiscoveryState(discoveryState);
      } catch (_) {
        // Best-effort -- a save failure must never block stopping.
      }
    }
  }

  static Future<DiscoveryState> _defaultLoadDiscoveryState() async {
    final file = await discoveryStateFile(defaultVehicleLabel);
    return DiscoveryState.loadFromFile(file);
  }

  static Future<void> _defaultSaveDiscoveryState(DiscoveryState state) async {
    final file = await discoveryStateFile(defaultVehicleLabel);
    await state.saveToFile(file);
  }

  Future<void> _tick() async {
    if (!_finReadQueued) unawaited(_readFinOnce());
    await _pollLiveState();
    unawaited(_readTyres(minInterval: tyresReadInterval));
    await _pollConnectionStatus();
    if (_chargeReminder.checkDue()) {
      _chargeReminderVisible = true;
      notifyListeners();
    }
  }

  /// Queries [ObdBridge.liveState] for this plan's signals and decodes
  /// whatever answered into [_liveInfo]. A value only counts while it was
  /// received within its step's [LiveSignalSpec.freshnessWindow]; an
  /// older one, or one without a receive time, is left null. The 12 V
  /// battery's is held with its receive time instead, however old, and
  /// every signal's last sample goes to [vehicleData] regardless of age. Any
  /// failure (no live-state support, transport error, …) leaves
  /// [_liveInfo] at [LiveVehicleInfo.empty] — the tiles then simply show
  /// no live info, never a stale or fabricated one. Also records the link
  /// state exchanges carry, for [_pollConnectionStatus].
  Future<void> _pollLiveState() async {
    try {
      final state = await _bridge.liveState(liveStateSignalIds());
      // A poll in flight when ticking stopped must not refill what ending
      // the recording just cleared.
      if (_tickTimer == null) return;
      final now = _now();
      _linkState = state.link.state;
      final decoded = decodeLiveState(
        state.exchanges,
        now: now,
        settings: _settings,
        previousSpeedReadAt: _speedReadAt,
      );
      for (final sample in decoded.samples) {
        _vehicleData.hold(sample.signalId, sample.payload, sample.receivedAt);
      }
      _speedReadAt = decoded.speedReadAt;
      if (decoded.battery12v case final held?) {
        _holdBattery12v(held.reading, held.at);
      }
      _liveInfo = decoded.toInfo(
        battery12v: _battery12vHeld,
        tyreValues: Map.unmodifiable(_tyreHeld),
      );
      _updateAutomaticPhase(decoded.speedKmh, decoded.newSpeedReadAt);
      final chargePhase = _chargePhase.update(
        powerKw: decoded.chargePowerKw,
        readAt: decoded.chargePowerReadAt,
        speedKmh: decoded.speedKmh,
        current: markers.currentPhase,
      );
      if (chargePhase != null) addPhase(chargePhase);
    } catch (_) {
      _liveInfo = LiveVehicleInfo.empty;
      _speedReadAt = null;
      _stationarySince = null;
      _linkState = ObdLinkStateValueMessage.disconnected;
    }
    notifyListeners();
  }

  /// Polls [ObdBridge.recordingState] while [phase] is
  /// [RecordingPhase.recording] and derives [connectionStatus] from it, plus
  /// [_linkState] ([_pollLiveState]'s own, already-polled link snapshot).
  /// Native ending the recording on its own (not via [stop]) is handled
  /// here too, via [_handleNativeStop] — the app must never keep showing a
  /// recording as live once native has actually ended it.
  Future<void> _pollConnectionStatus() async {
    if (_phase != RecordingPhase.recording) {
      _connectionStatus = null;
      _reconnectingSince = null;
      _reconnectPollAttempts = 0;
      return;
    }
    try {
      final state = await _bridge.recordingState();
      if (state.state == ObdRecordingStateValueMessage.stopped ||
          state.state == ObdRecordingStateValueMessage.interrupted) {
        _handleNativeStop(state.writeError ?? state.state.name);
        return;
      }
      _discoveryExecutor?.applyRecordingState(state.oneShotQueueDepth);
    } catch (_) {
      // Treated as "link not confirmed" below, same as a bad link state.
    }
    final connected =
        _linkState == ObdLinkStateValueMessage.connected ||
        _linkState == ObdLinkStateValueMessage.running;
    if (connected) {
      _connectionStatus = const ConnectionStatus.connected();
      _reconnectingSince = null;
      _reconnectPollAttempts = 0;
    } else {
      _reconnectingSince ??= DateTime.now();
      _reconnectPollAttempts++;
      _connectionStatus = ConnectionStatus.reconnecting(
        since: _reconnectingSince!,
        attempt: _reconnectPollAttempts,
      );
    }
    notifyListeners();
  }

  /// Native ended the recording by itself — reconnect budget exhausted, a
  /// write failure, etc. Switches [phase] out of [RecordingPhase.recording]
  /// immediately (as [finished], so the buffer up to that point is still
  /// shareable and a new recording can start right away) and records
  /// [reason] for [nativeStopBanner].
  void _handleNativeStop(String reason) {
    _nativeStopAt = DateTime.now().toUtc();
    _nativeStopReason = reason;
    _stopTicking();
    unawaited(_teardownDiscovery());
    // Same best-effort disconnect as `stop()` — see its own comment for why
    // the BLE link needs an explicit disconnect at all.
    unawaited(_bridge.disconnect().catchError((_) {}));
    // After `_stopTicking` (which clears `_connectionStatus` along with the
    // rest of the live polling state) so the final status shown is `stopped`,
    // not `null`.
    _connectionStatus = ConnectionStatus.stopped(reason);
    _setPhase(RecordingPhase.finished, reason);
  }

  static ObdAdapterMessage? _strongestAdapter(
    List<ObdAdapterMessage> adapters,
  ) {
    ObdAdapterMessage? strongest;
    var strongestRssi = -1 << 30;
    for (final adapter in adapters) {
      final rssi = adapter.rssi ?? -1 << 30;
      if (strongest == null || rssi > strongestRssi) {
        strongest = adapter;
        strongestRssi = rssi;
      }
    }
    return strongest;
  }

  @visibleForTesting
  static ObdPlanMessage buildPlanForTesting({
    AppSettings? settings,
    DiscoveryState? discoveryState,
  }) {
    final plannedSettings = settings ?? const AppSettings.defaultValues();
    final state = discoveryState ?? DiscoveryState();
    return buildRecordingPlan(
      plannedSettings,
      state,
      bmsGroupedReads(plannedSettings, state),
    );
  }

  static Future<Directory> _defaultRecordingsDirectory() async {
    final documents = await path_provider.getApplicationDocumentsDirectory();
    final recordings = Directory('${documents.path}/recordings');
    if (!await recordings.exists()) {
      await recordings.create(recursive: true);
    }
    return recordings;
  }
}
