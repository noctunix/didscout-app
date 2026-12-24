import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:didscout_app/bridge/connection_status.dart';
import 'package:didscout_app/bridge/didscout_policy.dart';
import 'package:didscout_app/bridge/recording_controller.dart';
import 'package:didscout_app/bridge/vag_ppe_plan_data.dart';
import 'package:didscout_app/capture/readings.dart';
import 'package:didscout_app/capture/vehicle_data.dart';
import 'package:didscout_app/discovery/discovery_state.dart';
import 'package:didscout_app/discovery/probe.dart';
import 'package:didscout_app/session/session_markers.dart';
import 'package:didscout_app/settings/app_settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:obdbridge/obdbridge.dart';
// `NativeObdApi` is deliberately not re-exported from `obdbridge.dart` — this
// test needs it anyway, to build a fake in place of the real native channel.
import 'package:didscout_app/bridge/src/recording_signals.dart'
    show
        battery12vSignalId,
        finSignalId,
        onDemandSignals,
        readingSourceSignalIds,
        tyresCommands;
import 'package:obdbridge/src/obdbridge_api.g.dart' show NativeObdApi;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:permission_handler/permission_handler.dart' as ph;

import '../support/wait_for.dart';

/// Records every call made through it instead of ever reaching a real
/// native channel. All results are the "everything works" case unless a
/// test overrides a field below before calling [RecordingController.start].
class _FakeNativeObdApi extends NativeObdApi {
  ObdPermissionStatusMessage permissionStatusResult =
      ObdPermissionStatusMessage.granted;
  ObdPermissionStatusMessage requestPermissionsResult =
      ObdPermissionStatusMessage.granted;
  List<ObdAdapterMessage> scanResult = [
    ObdAdapterMessage(handle: 'weak', advertisedName: 'weak CX', rssi: -80),
    ObdAdapterMessage(handle: 'strong', advertisedName: 'strong CX', rssi: -40),
  ];
  ObdLinkStateValueMessage connectResult = ObdLinkStateValueMessage.connected;
  bool startRecordingResult = true;

  /// Consumed by the next [connect] call, which then returns
  /// [ObdLinkStateValueMessage.disconnected] instead of [connectResult] --
  /// lets a test make one specific connect attempt fail (e.g. a remembered
  /// adapter that is no longer reachable) without changing every other one.
  bool failNextConnect = false;

  int scanAdaptersCallCount = 0;
  int connectCallCount = 0;
  int disconnectCallCount = 0;

  /// When true, [disconnect] throws instead of succeeding -- lets a test
  /// prove a disconnect failure during [RecordingController.stop] is
  /// swallowed as best-effort rather than blocking it.
  bool disconnectShouldThrow = false;

  /// Overridden by tests that exercise [RecordingController]'s connection
  /// status polling; left null makes [liveState] throw, same as a real
  /// channel would with nothing mocked.
  ObdLiveStateMessage? liveStateResult;

  /// Overridden by tests that exercise connection-status/native-stop
  /// polling; left null makes [recordingState] throw.
  ObdRecordingStateMessage? recordingStateResult;

  ObdBridgeConfigMessage? lastConfig;
  String? lastConnectedHandle;
  ObdStartRecordingRequest? lastStartRecordingRequest;
  String? lastStoppedSessionId;

  @override
  Future<void> configure(ObdBridgeConfigMessage config) async {
    lastConfig = config;
  }

  @override
  Future<ObdPermissionStatusMessage> permissionStatus() async =>
      permissionStatusResult;

  @override
  Future<ObdPermissionStatusMessage> requestPermissions() async =>
      requestPermissionsResult;

  @override
  Future<List<ObdAdapterMessage>> scanAdapters(int durationMs) async {
    scanAdaptersCallCount++;
    return scanResult;
  }

  @override
  Future<ObdLinkStateMessage> connect(String handle) async {
    connectCallCount++;
    lastConnectedHandle = handle;
    if (failNextConnect) {
      failNextConnect = false;
      return ObdLinkStateMessage(
        state: ObdLinkStateValueMessage.disconnected,
        adapterHandle: handle,
      );
    }
    return ObdLinkStateMessage(state: connectResult, adapterHandle: handle);
  }

  @override
  Future<void> disconnect() async {
    disconnectCallCount++;
    if (disconnectShouldThrow) {
      throw StateError('disconnect failed');
    }
  }

  @override
  Future<bool> startRecording(ObdStartRecordingRequest request) async {
    lastStartRecordingRequest = request;
    return startRecordingResult;
  }

  @override
  Future<void> stopRecording(String sessionId) async {
    lastStoppedSessionId = sessionId;
  }

  /// When set, [liveState] waits for it before answering -- holds a poll in
  /// flight for as long as a test needs.
  Completer<void>? liveStateGate;

  /// The signal ids of the latest [liveState] query.
  List<String>? lastLiveStateSignalIds;

  /// The signal ids of every [liveState] query so far, oldest first.
  final List<List<String>> liveStateQueries = [];

  @override
  Future<ObdLiveStateMessage> liveState(List<String> signalIds) async {
    lastLiveStateSignalIds = signalIds;
    liveStateQueries.add(signalIds);
    await liveStateGate?.future;
    final result = liveStateResult;
    if (result == null) throw StateError('no liveState result set');
    return result;
  }

  /// Every module/step batch handed to [enqueueOneShot], whatever it
  /// answered, except the recording's own identification-number read,
  /// which [finReads] counts instead.
  final List<(List<ObdModuleMessage>, List<ObdStepMessage>)> enqueued = [];

  /// The identification-number reads [enqueueOneShot] was asked for.
  final List<ObdStepMessage> finReads = [];

  /// When set, [enqueueOneShot] waits for it before answering -- holds an
  /// enqueue in flight for as long as a test needs.
  Completer<void>? enqueueGate;

  @override
  Future<ObdOneShotEnqueueResultMessage> enqueueOneShot(
    List<ObdModuleMessage> modules,
    List<ObdStepMessage> steps,
  ) async {
    if (steps.length == 1 && steps.single.signalId == finSignalId) {
      finReads.add(steps.single);
      return enqueueResult;
    }
    enqueued.add((modules, steps));
    final gate = enqueueGate;
    if (gate != null) await gate.future;
    return enqueueResult;
  }

  ObdOneShotEnqueueResultMessage enqueueResult =
      ObdOneShotEnqueueResultMessage.accepted;

  int recordingStateCallCount = 0;

  @override
  Future<ObdRecordingStateMessage> recordingState() async {
    recordingStateCallCount++;
    final result = recordingStateResult;
    if (result == null) throw StateError('no recordingState result set');
    return result;
  }
}

/// didscout's policy, except that it also refuses [refused].
class _PolicyWithout implements CommandPolicy {
  _PolicyWithout(this.refused);

  final String refused;
  final DidscoutPolicy _policy = DidscoutPolicy();

  @override
  bool allows(String canonicalCommand) =>
      canonicalCommand != refused && _policy.allows(canonicalCommand);
}

ObdLiveStateMessage _liveStateWithLink(ObdLinkStateValueMessage link) =>
    ObdLiveStateMessage(
      link: ObdLinkStateMessage(state: link),
      timebaseId: 't1',
      exchanges: const [],
    );

void main() {
  setUpAll(() {
    PackageInfo.setMockInitialValues(
      appName: 'didscout',
      packageName: 'de.noctunix.didscout_app',
      version: '1.0.0-test',
      buildNumber: '1',
      buildSignature: '',
    );
  });

  // `RecordingController.start` wires `ObdEventsApi` (for discovery
  // results) through a real `BasicMessageChannel`, which needs a binding.
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late _FakeNativeObdApi fakeNative;
  late RecordingController controller;
  late List<List<ph.Permission>> requestedPermissions;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('didscout_test_');
    fakeNative = _FakeNativeObdApi();
    requestedPermissions = [];
    controller = RecordingController(
      requestRuntimePermissions: (permissions) async =>
          requestedPermissions.add(permissions),
      bridge: ObdBridge(DidscoutPolicy(), nativeApi: fakeNative),
      recordingsDirectory: () async => tempDir,
      sessionIdFactory: () => 'fixed-session-id',
      clock: () => DateTime.utc(2026, 1, 1, 12),
      loadAppVersion: () async => '1.0.0-abc1234',
    );
  });

  tearDown(() async {
    // Disposes whatever discovery timer `start()` may have armed -- a test
    // that never calls `stop()` would otherwise leave it running past this
    // test, free to fire against a later test's unmocked `enqueueOneShot`
    // channel.
    controller.dispose();
    await tempDir.delete(recursive: true);
  });

  test(
    'a live-state poll that finishes after dispose notifies nobody',
    () async {
      final gate = Completer<void>();
      fakeNative
        ..liveStateGate = gate
        ..liveStateResult = _liveStateWithLink(
          ObdLinkStateValueMessage.connected,
        );
      final disposed = RecordingController(
        requestRuntimePermissions: (_) async {},
        bridge: ObdBridge(DidscoutPolicy(), nativeApi: fakeNative),
        recordingsDirectory: () async => tempDir,
        sessionIdFactory: () => 'disposed-session-id',
        tickInterval: const Duration(milliseconds: 1),
        loadDiscoveryState: () async => DiscoveryState(),
        saveDiscoveryState: (_) async {},
      );
      await disposed.start();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      disposed.dispose();
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    },
  );

  test('starts idle, able to start, unable to stop or share', () {
    expect(controller.phase, RecordingPhase.idle);
    expect(controller.canStart, isTrue);
    expect(controller.canStop, isFalse);
    expect(controller.canShare, isFalse);
  });

  test(
    'a full connect-and-record flow picks the strongest-RSSI adapter',
    () async {
      await controller.start();

      expect(controller.phase, RecordingPhase.recording);
      expect(fakeNative.lastConnectedHandle, 'strong');
      expect(controller.canStart, isFalse);
      expect(controller.canStop, isTrue);
      expect(controller.canShare, isFalse);
    },
  );

  test('configures the bridge with didscout-specific values', () async {
    await controller.start();

    final config = fakeNative.lastConfig;
    expect(config, isNotNull);
    expect(config!.activityClassName, 'de.noctunix.didscout_app.MainActivity');
    expect(config.smallIconResourceName, 'ic_stat_didscout');
    expect(config.sharedPreferencesName, 'didscout_bridge');
    expect(config.bufferFormatId, 'didscout-buffer');
  });

  test('sends a plan whose commands all pass didscout\'s own policy', () async {
    await controller.start();

    final plan = fakeNative.lastStartRecordingRequest!.plan;
    final policy = DidscoutPolicy();
    final filter = GuardedCommandFilter(policy);
    void checkAll(Iterable<String> commands) {
      for (final command in commands) {
        expect(
          filter.check(command),
          isA<GuardAllowed>(),
          reason: 'expected $command to be allowed',
        );
      }
    }

    checkAll(plan.init);
    checkAll(plan.resync);
    for (final module in plan.modules) {
      checkAll(module.setup);
    }
    checkAll(plan.steps.map((step) => step.command));
  });

  test('holds the wake lock for the duration of the recording', () async {
    await controller.start();

    expect(fakeNative.lastStartRecordingRequest!.options.holdWakeLock, isTrue);
  });

  test('stop → finished, shareable buffer file', () async {
    await controller.start();
    await controller.stop();

    expect(controller.phase, RecordingPhase.finished);
    expect(controller.canStart, isTrue);
    expect(controller.canStop, isFalse);
    expect(controller.canShare, isTrue);
    expect(fakeNative.lastStoppedSessionId, isNotNull);
    expect(controller.bufferFilePath, isNotNull);
    expect(controller.shareableFiles, contains(controller.bufferFilePath));
  });

  test(
    'stop disconnects the BLE link once stopRecording has succeeded',
    () async {
      await controller.start();
      await controller.stop();

      expect(fakeNative.disconnectCallCount, 1);
    },
  );

  test('a disconnect failure during stop still reaches finished', () async {
    await controller.start();
    fakeNative.disconnectShouldThrow = true;

    await controller.stop();

    expect(controller.phase, RecordingPhase.finished);
    expect(controller.canShare, isTrue);
  });

  group('adapter reuse across stop/start', () {
    test('a start right after a stop reconnects to the remembered adapter '
        'without scanning again', () async {
      await controller.start();
      final firstScanCount = fakeNative.scanAdaptersCallCount;
      expect(fakeNative.lastConnectedHandle, 'strong');
      await controller.stop();

      await controller.start();

      expect(fakeNative.scanAdaptersCallCount, firstScanCount);
      expect(fakeNative.lastConnectedHandle, 'strong');
      expect(controller.phase, RecordingPhase.recording);
    });

    test('a successful fast-path reuse calls connect exactly once, proving '
        'the scan was really skipped', () async {
      await controller.start();
      await controller.stop();
      final scanCountBefore = fakeNative.scanAdaptersCallCount;
      final connectCountBefore = fakeNative.connectCallCount;

      await controller.start();

      expect(fakeNative.scanAdaptersCallCount, scanCountBefore);
      expect(fakeNative.connectCallCount, connectCountBefore + 1);
      expect(controller.phase, RecordingPhase.recording);
    });

    test('a remembered adapter that no longer connects falls back to a full '
        'scan', () async {
      await controller.start();
      final firstScanCount = fakeNative.scanAdaptersCallCount;
      await controller.stop();

      fakeNative.failNextConnect = true;
      await controller.start();

      expect(fakeNative.scanAdaptersCallCount, greaterThan(firstScanCount));
      expect(controller.phase, RecordingPhase.recording);
    });

    test(
      'a remembered adapter that fails to connect, with no adapter found '
      'by the following scan, reports noAdapterFound rather than error',
      () async {
        await controller.start();
        await controller.stop();

        fakeNative.failNextConnect = true;
        fakeNative.scanResult = [];
        await controller.start();

        expect(controller.phase, RecordingPhase.noAdapterFound);
        expect(controller.canStart, isTrue);
      },
    );

    test('after a fast-path failure, the scan finds a different adapter, and '
        'the following start reconnects fast to that new handle', () async {
      await controller.start();
      expect(fakeNative.lastConnectedHandle, 'strong');
      await controller.stop();

      fakeNative.failNextConnect = true;
      fakeNative.scanResult = [
        ObdAdapterMessage(
          handle: 'fresh',
          advertisedName: 'fresh CX',
          rssi: -30,
        ),
      ];
      await controller.start();
      expect(fakeNative.lastConnectedHandle, 'fresh');
      await controller.stop();
      final scanCountAfterRediscovery = fakeNative.scanAdaptersCallCount;

      await controller.start();

      expect(fakeNative.lastConnectedHandle, 'fresh');
      expect(fakeNative.scanAdaptersCallCount, scanCountAfterRediscovery);
      expect(controller.phase, RecordingPhase.recording);
    });
  });

  group('adopting a recording native is still running', () {
    ObdRecordingStateMessage running(String sessionId) =>
        ObdRecordingStateMessage(
          sessionId: sessionId,
          state: ObdRecordingStateValueMessage.recording,
          lastFlushedSequence: 0,
          bufferBytes: 0,
          gapCount: 0,
          resumedAfterRestart: false,
          oneShotQueueDepth: 0,
        );

    test('adopts its session and sidecar, restoring the last phase past a '
        'torn final line, without scanning or starting a new recording', () async {
      fakeNative.recordingStateResult = running('orphan');
      await File('${tempDir.path}/orphan.jsonl.markers.jsonl').writeAsString(
        '${jsonEncode({
          'type': 'plan',
          'modules': [
            {'id': 'module6'},
          ],
        })}\n'
        '${jsonEncode({'type': 'phase', 'phase': 'drive', 'at': '2026-01-01T10:00:00Z'})}\n'
        '${jsonEncode({'type': 'phase', 'phase': 'park', 'at': '2026-01-01T11:00:00Z'})}\n'
        '{"type":"no',
      );

      expect(await controller.adoptRunningRecording(), isTrue);

      expect(controller.phase, RecordingPhase.recording);
      expect(controller.bufferFilePath, '${tempDir.path}/orphan.jsonl');
      expect(controller.markers.currentPhase, MarkerPhase.park);
      expect(fakeNative.scanAdaptersCallCount, 0);
      expect(fakeNative.lastStartRecordingRequest, isNull);

      await controller.stop();
      expect(fakeNative.lastStoppedSessionId, 'orphan');
    });

    test('start adopts instead of scanning, which native would reject while '
        'its recording holds the adapter', () async {
      fakeNative.recordingStateResult = running('orphan');

      await controller.start();

      expect(controller.phase, RecordingPhase.recording);
      expect(controller.bufferFilePath, '${tempDir.path}/orphan.jsonl');
      expect(fakeNative.scanAdaptersCallCount, 0);
      expect(fakeNative.lastStartRecordingRequest, isNull);
    });

    test('a finished native recording is not adopted', () async {
      fakeNative.recordingStateResult = ObdRecordingStateMessage(
        sessionId: 'old',
        state: ObdRecordingStateValueMessage.stopped,
        lastFlushedSequence: 0,
        bufferBytes: 0,
        gapCount: 0,
        resumedAfterRestart: false,
        oneShotQueueDepth: 0,
      );

      expect(await controller.adoptRunningRecording(), isFalse);
      expect(controller.phase, RecordingPhase.idle);
    });
  });

  test('stop is a no-op unless currently recording', () async {
    await controller.stop();
    expect(controller.phase, RecordingPhase.idle);
  });

  test('no adapter found leaves the controller startable again', () async {
    fakeNative.scanResult = [];

    await controller.start();

    expect(controller.phase, RecordingPhase.noAdapterFound);
    expect(controller.canStart, isTrue);
  });

  test('denied permissions leave the controller startable again', () async {
    fakeNative.permissionStatusResult = ObdPermissionStatusMessage.denied;
    fakeNative.requestPermissionsResult = ObdPermissionStatusMessage.denied;

    await controller.start();

    expect(controller.phase, RecordingPhase.permissionDenied);
    expect(controller.canStart, isTrue);
    expect(requestedPermissions, [
      [
        ph.Permission.bluetoothScan,
        ph.Permission.bluetoothConnect,
        ph.Permission.notification,
      ],
      [ph.Permission.locationWhenInUse],
    ]);
  });

  test(
    'granting nearby devices at the prompt lets the recording start',
    () async {
      fakeNative.permissionStatusResult = ObdPermissionStatusMessage.denied;
      fakeNative.requestPermissionsResult = ObdPermissionStatusMessage.granted;

      await controller.start();

      expect(requestedPermissions, hasLength(1));
      expect(controller.phase, isNot(RecordingPhase.permissionDenied));
    },
  );

  test('already granted permissions show no prompt', () async {
    await controller.start();

    expect(requestedPermissions, isEmpty);
  });

  test('the plan marker records the app build version', () async {
    await controller.start();

    final plan = jsonDecode(
      (await File(controller.markersFilePath!).readAsLines()).first,
    );
    expect(plan['type'], 'plan');
    expect(plan['app_version'], '1.0.0-abc1234');
    expect(plan['obdbridge_version'], obdbridgeVersion);
  });

  test('a connect failure leaves the controller startable again', () async {
    fakeNative.connectResult = ObdLinkStateValueMessage.failed;

    await controller.start();

    expect(controller.phase, RecordingPhase.error);
    expect(controller.canStart, isTrue);
  });

  test(
    'markers added before a session starts are flushed after the plan line',
    () async {
      controller.addPhase(MarkerPhase.drive);
      controller.addNote('voltage reads 402V');

      await controller.start();

      final markersFile = File(controller.markersFilePath!);
      final lines = await markersFile.readAsLines();
      expect(lines, hasLength(3));
      expect(jsonDecode(lines[0])['type'], 'plan');
      expect(jsonDecode(lines[1])['type'], 'phase');
      expect(jsonDecode(lines[1])['phase'], 'drive');
      expect(jsonDecode(lines[2])['type'], 'note');
      expect(jsonDecode(lines[2])['text'], 'voltage reads 402V');
    },
  );

  test(
    "a second recording's sidecar gets only markers no earlier sidecar has",
    () async {
      var sessionCount = 0;
      final twoSessions = RecordingController(
        requestRuntimePermissions: (_) async {},
        bridge: ObdBridge(DidscoutPolicy(), nativeApi: fakeNative),
        recordingsDirectory: () async => tempDir,
        sessionIdFactory: () => 'session-${++sessionCount}',
        clock: () => DateTime.utc(2026, 1, 1, 12),
      );
      addTearDown(twoSessions.dispose);

      await twoSessions.start();
      twoSessions.addNote('first recording');
      await twoSessions.stop();
      twoSessions.addNote('after first stop');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final firstSidecar = twoSessions.markersFilePath!;

      await twoSessions.start();
      await twoSessions.stop();
      final secondSidecar = twoSessions.markersFilePath!;
      expect(secondSidecar, isNot(firstSidecar));

      final first = (await File(firstSidecar).readAsLines())
          .map((line) => jsonDecode(line) as Map<String, dynamic>)
          .toList();
      expect(first.map((line) => line['text']), [
        null,
        'first recording',
        'after first stop',
      ]);
      expect(first[2]['recording_active'], isFalse);

      final second = await File(secondSidecar).readAsLines();
      expect(second, hasLength(1));
      expect(jsonDecode(second[0])['type'], 'plan');
      expect(twoSessions.markers.markers, hasLength(2));
    },
  );

  test(
    'markers added after a failed start are flushed into the next recording',
    () async {
      var sessionCount = 0;
      final retried = RecordingController(
        requestRuntimePermissions: (_) async {},
        bridge: ObdBridge(DidscoutPolicy(), nativeApi: fakeNative),
        recordingsDirectory: () async => tempDir,
        sessionIdFactory: () => 'session-${++sessionCount}',
        clock: () => DateTime.utc(2026, 1, 1, 12),
      );
      addTearDown(retried.dispose);

      await retried.start();
      retried.addNote('first recording');
      await retried.stop();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      fakeNative.startRecordingResult = false;
      await retried.start();
      expect(retried.phase, RecordingPhase.error);
      retried.addNote('before second recording');

      fakeNative.startRecordingResult = true;
      await retried.start();

      final lines = await File(retried.markersFilePath!).readAsLines();
      expect(lines, hasLength(2));
      expect(jsonDecode(lines[1])['text'], 'before second recording');
      expect(jsonDecode(lines[1]).containsKey('recording_active'), isFalse);
    },
  );

  test('markers added while recording are appended live', () async {
    await controller.start();
    controller.addPhase(MarkerPhase.charge);
    // Marker writes are fire-and-forget; give the real file I/O time to land.
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final markersFile = File(controller.markersFilePath!);
    final lines = await markersFile.readAsLines();
    expect(lines, hasLength(2));
    expect(jsonDecode(lines[1])['phase'], 'charge');
  });

  test(
    'a session with no markers still has a sidecar, with just the plan line',
    () async {
      await controller.start();
      await controller.stop();

      expect(controller.markersFilePath, isNotNull);
      expect(controller.shareableFiles, contains(contains('.markers.')));
      final lines = await File(controller.markersFilePath!).readAsLines();
      expect(lines, hasLength(1));
      expect(jsonDecode(lines[0])['type'], 'plan');
    },
  );

  group('marker sidecar plan line', () {
    test('matches the plan actually sent, headers included', () async {
      await controller.start();

      final lines = await File(controller.markersFilePath!).readAsLines();
      final planLine = jsonDecode(lines[0]) as Map<String, dynamic>;
      final sentPlan = fakeNative.lastStartRecordingRequest!.plan;

      expect(planLine['type'], 'plan');
      expect(planLine['planId'], sentPlan.planId);
      expect(planLine['planVersion'], sentPlan.planVersion);
      expect(planLine['at'], isA<String>());
      expect(DateTime.tryParse(planLine['at'] as String), isNotNull);

      final modules = planLine['modules'] as List<dynamic>;
      expect(modules, hasLength(sentPlan.modules.length));
      for (var i = 0; i < modules.length; i++) {
        final module = modules[i] as Map<String, dynamic>;
        final sentModule = sentPlan.modules[i];
        expect(module['id'], sentModule.moduleId);
        expect(module['protocol'], sentModule.protocol.toString());
      }
      // Fixed-plan headers, matching recording_controller.dart's own
      // constants.
      expect(modules[0]['request'], '18DA04F1');
      expect(modules[0]['response'], '18DAF104');
      expect(modules[1]['request'], '18DA06F1');
      expect(modules[1]['response'], '18DAF106');
      expect(modules[2]['request'], '710');
      expect(modules[2]['response'], '77A');
      expect(modules[0]['protocol'], '7');
      expect(modules[2]['protocol'], '6');
    });
  });

  group('reconnect limits', () {
    test('favor a long, interruption-tolerant session', () async {
      await controller.start();

      final limits = fakeNative.lastStartRecordingRequest!.plan.limits;
      expect(limits.maxReconnectAttemptsPerGap, 100000);
      expect(limits.reconnectBackoffMinMs, 2000);
      expect(limits.reconnectBackoffMaxMs, 60000);
      expect(limits.idleVehicleStopAfterMs, 1800000);
      // 0 means "no cap" — already past the 72h floor.
      expect(limits.maxRecordingMs, 0);
    });
  });

  group('live values', () {
    final now = DateTime.utc(2026, 1, 1, 12);

    ObdSignalExchangeMessage exchange(
      String signalId,
      String responseHeader,
      String frame,
      Duration? age,
    ) => ObdSignalExchangeMessage(
      signalId: signalId,
      transport: ObdTransportStatusMessage.ok,
      rawResponseText: '$responseHeader $frame',
      receivedAtEpochMs: age == null
          ? null
          : now.subtract(age).millisecondsSinceEpoch,
    );

    /// Speed 0 km/h, stored energy 61075 Wh (0x098B x 25 Wh) and outside
    /// temp. 20 degC (0x3C minus the 40 degC offset), received
    /// [speedAge]/[energyAge]/[slowAge] before [now].
    ObdLiveStateMessage liveState({
      Duration? speedAge,
      Duration? energyAge,
      Duration? slowAge,
    }) => ObdLiveStateMessage(
      link: ObdLinkStateMessage(state: ObdLinkStateValueMessage.connected),
      timebaseId: 't1',
      exchanges: [
        exchange('module7_22f40d', '18DAF104', '04 62 F4 0D 00', speedAge),
        exchange('module6_222ab8', '77A', '07 62 2A B8 00 00 09 8B', energyAge),
        exchange('module7_22f446', '18DAF104', '04 62 F4 46 3C', slowAge),
      ],
    );

    Future<void> startAndPoll() async {
      controller = RecordingController(
        requestRuntimePermissions: (_) async {},
        bridge: ObdBridge(DidscoutPolicy(), nativeApi: fakeNative),
        recordingsDirectory: () async => tempDir,
        sessionIdFactory: () => 'fixed-session-id',
        clock: () => now,
        tickInterval: const Duration(milliseconds: 1),
        loadSettings: () async => const AppSettings.defaultValues().copyWith(
          scoutWhileRecording: false,
        ),
      );
      await controller.start();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    test('the identification-number DID of the gateway is read once per '
        'recording, as a priority one-shot', () async {
      fakeNative.liveStateResult = liveState();
      await startAndPoll();
      await Future<void>.delayed(const Duration(milliseconds: 30));

      final step = fakeNative.finReads.single;
      expect(step.signalId, 'module6_222c55');
      expect(step.moduleId, 'module6');
      expect(step.command, '222C55');
      expect(step.priority, isTrue);
      expect(fakeNative.enqueued, isEmpty);
    });

    test('a refused identification-number read is tried again on the next '
        'tick', () async {
      fakeNative.liveStateResult = liveState();
      fakeNative.enqueueResult = ObdOneShotEnqueueResultMessage.queueFull;
      await startAndPoll();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(fakeNative.finReads.length, greaterThan(1));

      fakeNative.enqueueResult = ObdOneShotEnqueueResultMessage.accepted;
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final accepted = fakeNative.finReads.length;
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(fakeNative.finReads.length, accepted);
    });

    test('a value received within 2.5 planned intervals is decoded', () async {
      // Speed every 20 s (the default), energy every 15 s, outside temp.
      // every 60 s.
      fakeNative.liveStateResult = liveState(
        speedAge: const Duration(seconds: 49),
        energyAge: const Duration(seconds: 37),
        slowAge: const Duration(seconds: 149),
      );

      await startAndPoll();

      expect(controller.liveInfo.speedKmh, 0);
      expect(controller.liveInfo.storedEnergyWh, 61075);
      expect(controller.liveInfo.outsideTempC, 20);

      await controller.stop();
    });

    test('a value older than 2.5 planned intervals, or without a receive '
        'time, is left out, and a reading carries no stale speed', () async {
      fakeNative.liveStateResult = liveState(
        speedAge: const Duration(seconds: 51),
        energyAge: const Duration(seconds: 38),
      );

      await startAndPoll();

      expect(controller.liveInfo.speedKmh, isNull);
      expect(controller.liveInfo.storedEnergyWh, isNull);
      expect(controller.liveInfo.outsideTempC, isNull);
      controller.addReading(
        quantity: ReadingQuantity.outsideTemp,
        value: 20,
        readAt: now,
        source: ReadingSource.typed,
      );
      final marker = controller.markers.markers.last as ReadingMarker;
      expect(marker.speedKmh, isNull);
      // Lets the marker's sidecar append land before the directory goes.
      await Future<void>.delayed(const Duration(milliseconds: 20));

      await controller.stop();
    });

    test(
      'the 12 V battery is held with its receive time however old',
      () async {
        final readAt = now.subtract(const Duration(minutes: 10));
        fakeNative.liveStateResult = ObdLiveStateMessage(
          link: ObdLinkStateMessage(state: ObdLinkStateValueMessage.connected),
          timebaseId: 't1',
          exchanges: [
            ObdSignalExchangeMessage(
              signalId: 'module6_222af7',
              transport: ObdTransportStatusMessage.ok,
              rawResponseText:
                  '77A 10 0B 62 2A F7 2B 43 00\n77A 21 00 03 91 00 5F',
              receivedAtEpochMs: readAt.millisecondsSinceEpoch,
            ),
          ],
        );

        await startAndPoll();

        final battery = controller.liveInfo.battery12v!;
        expect(battery.reading.voltageV, closeTo(15.075, 1e-9));
        expect(battery.reading.currentA, closeTo(0.913, 1e-9));
        expect(battery.reading.socPercent, 95);
        expect(battery.at.isAtSameMomentAs(readAt), isTrue);

        await controller.stop();
      },
    );

    group('12 V battery read on demand', () {
      ObdSignalExchangeMessage battery12v({
        required String voltageHex,
        required DateTime receivedAt,
        ObdTransportStatusMessage transport = ObdTransportStatusMessage.ok,
      }) => ObdSignalExchangeMessage(
        signalId: 'module6_222af7',
        transport: transport,
        rawResponseText:
            '77A 10 0B 62 2A F7 $voltageHex 00\n'
            '77A 21 00 03 91 00 5F',
        receivedAtEpochMs: receivedAt.millisecondsSinceEpoch,
      );

      test('queues one priority read of 2AF7 on the gateway and stays '
          'pending until it is answered', () async {
        fakeNative.liveStateResult = liveState();
        await startAndPoll();

        await controller.readBattery12vNow();
        await controller.readBattery12vNow();

        final (modules, steps) = fakeNative.enqueued.single;
        expect(modules, isEmpty);
        final step = steps.single;
        expect(step.signalId, 'module6_222af7');
        expect(step.moduleId, 'module6');
        expect(step.command, '222AF7');
        expect(step.responseHeader, '77A');
        expect(step.priority, isTrue);
        expect(controller.battery12vReadPending, isTrue);

        await controller.stop();
      });

      test('the answer is shown at once, and an older recurring sample '
          'does not replace it', () async {
        // 0x2B43 = 11075 mV + 4 V; 0x2000 = 8192 mV + 4 V.
        fakeNative.liveStateResult = ObdLiveStateMessage(
          link: ObdLinkStateMessage(state: ObdLinkStateValueMessage.connected),
          timebaseId: 't1',
          exchanges: [
            battery12v(
              voltageHex: '20 00',
              receivedAt: now.subtract(const Duration(seconds: 50)),
            ),
          ],
        );
        await startAndPoll();
        await controller.readBattery12vNow();

        controller.deliverOneShotResultForTesting(
          battery12v(voltageHex: '2B 43', receivedAt: now),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));

        final battery = controller.liveInfo.battery12v!;
        expect(battery.reading.voltageV, closeTo(15.075, 1e-9));
        expect(battery.at.isAtSameMomentAs(now), isTrue);
        expect(controller.battery12vReadPending, isFalse);

        await controller.stop();
      });

      test('a failed read clears the pending state and keeps the held '
          'value', () async {
        final readAt = now.subtract(const Duration(seconds: 50));
        fakeNative.liveStateResult = ObdLiveStateMessage(
          link: ObdLinkStateMessage(state: ObdLinkStateValueMessage.connected),
          timebaseId: 't1',
          exchanges: [battery12v(voltageHex: '2B 43', receivedAt: readAt)],
        );
        await startAndPoll();
        await controller.readBattery12vNow();

        controller.deliverOneShotResultForTesting(
          battery12v(
            voltageHex: '20 00',
            receivedAt: now,
            transport: ObdTransportStatusMessage.timeout,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(controller.battery12vReadPending, isFalse);
        expect(
          controller.liveInfo.battery12v!.at.isAtSameMomentAs(readAt),
          isTrue,
        );

        await controller.stop();
      });

      test('outside a recording nothing is queued', () async {
        await controller.readBattery12vNow();

        expect(fakeNative.enqueued, isEmpty);
        expect(controller.battery12vReadPending, isFalse);
      });
    });
  });

  group('battery management state of charge', () {
    final now = DateTime.utc(2026, 1, 1, 12);

    ObdSignalExchangeMessage bmsExchange(
      String signalId,
      String raw,
      Duration age,
    ) => ObdSignalExchangeMessage(
      signalId: signalId,
      transport: ObdTransportStatusMessage.ok,
      rawResponseText: raw,
      receivedAtEpochMs: now.subtract(age).millisecondsSinceEpoch,
    );

    String hex(int v) => v.toRadixString(16).padLeft(2, '0').toUpperCase();

    /// The adapter text of a reply carrying [data] from the battery
    /// management: one single frame, or a first frame plus consecutive ones.
    String bmsReply(List<int> data) {
      const header = '17FE007B';
      if (data.length <= 7) {
        return [header, hex(data.length), ...data.map(hex)].join(' ');
      }
      final lines = [
        [header, '10', hex(data.length), ...data.take(6).map(hex)].join(' '),
      ];
      for (var i = 6, n = 1; i < data.length; i += 7, n++) {
        final chunk = data.skip(i).take(7);
        lines.add([header, hex(0x20 + n), ...chunk.map(hex)].join(' '));
      }
      return lines.join('\n');
    }

    /// 0319 raw 1590 (59.44 %) and 0340 raw 590 at byte 18 (59.28 %).
    ObdSignalExchangeMessage soc0319(Duration age) => bmsExchange(
      'vag29-7B_220319',
      bmsReply([0x62, 0x03, 0x19, 1590 >> 8, 1590 & 0xFF]),
      age,
    );

    ObdSignalExchangeMessage soc0340(Duration age) => bmsExchange(
      'vag29-7B_220340',
      bmsReply([0x62, 0x03, 0x40, ...List.filled(18, 0), 590 >> 8, 590 & 0xFF]),
      age,
    );

    Future<void> pollWith(List<ObdSignalExchangeMessage> exchanges) async {
      fakeNative.liveStateResult = ObdLiveStateMessage(
        link: ObdLinkStateMessage(state: ObdLinkStateValueMessage.connected),
        timebaseId: 't1',
        exchanges: exchanges,
      );
      controller = RecordingController(
        requestRuntimePermissions: (_) async {},
        bridge: ObdBridge(DidscoutPolicy(), nativeApi: fakeNative),
        recordingsDirectory: () async => tempDir,
        sessionIdFactory: () => 'fixed-session-id',
        clock: () => now,
        tickInterval: const Duration(milliseconds: 1),
        loadSettings: () async => const AppSettings.defaultValues().copyWith(
          scoutWhileRecording: false,
        ),
      );
      await controller.start();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    test('fresh 0319 and 0340 samples decode to the displayed value', () async {
      await pollWith([
        soc0319(const Duration(seconds: 74)),
        soc0340(const Duration(seconds: 74)),
      ]);

      expect(controller.liveInfo.socBms0319Percent, 60);
      expect(controller.liveInfo.socBms0340Percent, 60);
      expect(controller.liveInfo.liveSoc()?.source, SocSource.bms0319);

      await controller.stop();
    });

    test('a 0319 sample older than 2.5 steps falls back to 0340', () async {
      await pollWith([
        soc0319(const Duration(seconds: 76)),
        soc0340(const Duration(seconds: 30)),
      ]);

      expect(controller.liveInfo.socBms0319Percent, isNull);
      expect(controller.liveInfo.liveSoc()?.percent, 60);
      expect(controller.liveInfo.liveSoc()?.source, SocSource.bms0340);

      await controller.stop();
    });

    test('without either sample there is no battery management SoC', () async {
      await pollWith([]);

      expect(controller.liveInfo.liveSoc(), isNull);

      await controller.stop();
    });

    group('vehicle data', () {
      ObdSignalExchangeMessage netCharge(int ampereSeconds, Duration age) {
        final raw = 0x80000000 + ampereSeconds;
        return bmsExchange(
          VehicleSignalIds.netCharge,
          bmsReply([
            0x62,
            0x05,
            0x88,
            raw >> 24 & 0xFF,
            raw >> 16 & 0xFF,
            raw >> 8 & 0xFF,
            raw & 0xFF,
          ]),
          age,
        );
      }

      ObdSignalExchangeMessage chargePowerMaxRaw(int raw, Duration age) =>
          bmsExchange(
            VehicleSignalIds.chargePowerMaxRaw,
            bmsReply([0x62, 0x06, 0xC7, raw >> 8, raw & 0xFF]),
            age,
          );

      /// 40 kWh stored energy (1600 * 25 Wh) from the gateway.
      ObdSignalExchangeMessage gatewayEnergy(Duration age) =>
          ObdSignalExchangeMessage(
            signalId: VehicleSignalIds.gatewayEnergy,
            transport: ObdTransportStatusMessage.ok,
            rawResponseText: '77A 07 62 2A B8 00 00 06 40',
            receivedAtEpochMs: now.subtract(age).millisecondsSinceEpoch,
          );

      /// 25 degC battery temperature ((25 + 40) * 8 = 520).
      ObdSignalExchangeMessage batteryTemp(Duration age) => bmsExchange(
        VehicleSignalIds.batteryTemp,
        bmsReply([0x62, 0x1E, 0x10, 0x02, 0x08]),
        age,
      );

      Future<void> pollAgainWith(
        List<ObdSignalExchangeMessage> exchanges,
      ) async {
        fakeNative.liveStateResult = ObdLiveStateMessage(
          link: ObdLinkStateMessage(state: ObdLinkStateValueMessage.connected),
          timebaseId: 't1',
          exchanges: exchanges,
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      test('a sample older than its freshness window is held, though '
          'liveInfo drops it', () async {
        await pollWith([soc0319(const Duration(seconds: 76))]);

        expect(controller.liveInfo.socBms0319Percent, isNull);
        final sample = controller.vehicleData.samples[VehicleSignalIds.soc0319];
        expect(sample, isNotNull);
        expect(
          sample!.receivedAt.toUtc(),
          now.subtract(const Duration(seconds: 76)),
        );
        expect(decodeBmsSocPercent0319(sample.payload), closeTo(59.32, 0.01));

        await controller.stop();
      });

      test('a later poll without an answer keeps the held sample', () async {
        await pollWith([soc0319(const Duration(seconds: 10))]);
        expect(controller.liveInfo.socBms0319Percent, 60);

        await pollAgainWith([]);

        expect(controller.liveInfo.socBms0319Percent, isNull);
        expect(
          controller.vehicleData.samples[VehicleSignalIds.soc0319]?.receivedAt
              .toUtc(),
          now.subtract(const Duration(seconds: 10)),
        );

        await controller.stop();
      });

      test('a failed exchange does not replace the held sample', () async {
        await pollWith([soc0319(const Duration(seconds: 10))]);

        await pollAgainWith([
          ObdSignalExchangeMessage(
            signalId: VehicleSignalIds.soc0319,
            transport: ObdTransportStatusMessage.timeout,
            receivedAtEpochMs: now.millisecondsSinceEpoch,
          ),
        ]);

        expect(
          controller.vehicleData.samples[VehicleSignalIds.soc0319]?.receivedAt
              .toUtc(),
          now.subtract(const Duration(seconds: 10)),
        );

        await controller.stop();
      });

      test('the held samples are emptied when the recording ends', () async {
        await pollWith([soc0319(const Duration(seconds: 10))]);
        expect(controller.vehicleData.samples, isNotEmpty);

        await controller.stop();

        expect(controller.vehicleData.samples, isEmpty);
        expect(controller.vehicleData.hvCurrent, isNull);
      });

      test('carries the planned interval of every live signal', () async {
        await pollWith([]);

        final intervals = controller.vehicleData.plannedIntervals;
        expect(
          intervals[VehicleSignalIds.netCharge],
          const Duration(seconds: 30),
        );
        expect(
          intervals[VehicleSignalIds.speed],
          Duration(
            milliseconds: const AppSettings.defaultValues().speedPollIntervalMs,
          ),
        );

        await controller.stop();
      });

      test('the HV current follows two net charge samples', () async {
        await pollWith([netCharge(0, const Duration(seconds: 20))]);
        expect(controller.vehicleData.hvCurrent, isNull);

        await pollAgainWith([netCharge(1200, const Duration(seconds: 10))]);

        final current = controller.vehicleData.hvCurrent;
        expect(current?.amperes, 120);
        expect(current?.at.toUtc(), now.subtract(const Duration(seconds: 10)));

        await controller.stop();
      });

      test('a net charge counter that restarts gives no current', () async {
        await pollWith([netCharge(36000, const Duration(seconds: 20))]);

        await pollAgainWith([netCharge(30, const Duration(seconds: 10))]);

        expect(controller.vehicleData.hvCurrent, isNull);

        await controller.stop();
      });

      test('the predicted max. charging power is the energy and temperature '
          'fit, whatever 06C7 reads', () async {
        await pollWith([
          // 300 gave 52 kW under the former 06C7 line.
          chargePowerMaxRaw(300, const Duration(seconds: 5)),
          gatewayEnergy(const Duration(seconds: 5)),
          batteryTemp(const Duration(seconds: 5)),
        ]);

        // 40 kWh at 25 degC: 134.77 kW.
        expect(controller.liveInfo.chargePowerMaxEstimateKw, 135);

        await controller.stop();
      });

      test(
        'without a fresh energy and temperature there is no estimate',
        () async {
          await pollWith([
            chargePowerMaxRaw(300, const Duration(seconds: 5)),
            gatewayEnergy(const Duration(seconds: 5)),
          ]);

          expect(controller.liveInfo.chargePowerMaxEstimateKw, isNull);

          await controller.stop();
        },
      );
    });

    group('grouped reads', () {
      const statusLink = ObdLinkStateValueMessage.connected;
      const coreSignalId = 'vag29-7B_221e1003190340';
      const chargeSignalId = 'vag29-7B_2206c7058806c8';

      final batteryTempPayload = [0x02, 0x08];
      final soc0319Payload = [1590 >> 8, 1590 & 0xFF];
      final soc0340Payload = [
        ...List.filled(18, 0),
        590 >> 8,
        590 & 0xFF,
        ...List.filled(5, 0x11),
      ];
      final maxRawPayload = [300 >> 8, 300 & 0xFF];
      final netChargePayload = [0x80, 0x00, 0x04, 0xB0];
      final extraPayload = [0x33, 0x44];

      List<int> records(Map<String, List<int>> payloads) => [
        0x62,
        for (final MapEntry(:key, :value) in payloads.entries) ...[
          int.parse(key.substring(0, 2), radix: 16),
          int.parse(key.substring(2), radix: 16),
          ...value,
        ],
      ];

      ObdSignalExchangeMessage coreExchange(
        Duration age, {
        Map<String, List<int>>? replacing,
      }) => bmsExchange(
        coreSignalId,
        bmsReply(
          records(
            replacing ??
                {
                  '1E10': batteryTempPayload,
                  '0319': soc0319Payload,
                  '0340': soc0340Payload,
                },
          ),
        ),
        age,
      );

      ObdSignalExchangeMessage chargeExchange(Duration age) => bmsExchange(
        chargeSignalId,
        bmsReply(
          records({
            '06C7': maxRawPayload,
            '0588': netChargePayload,
            '06C8': extraPayload,
          }),
        ),
        age,
      );

      RecordingController newController({required bool grouped}) =>
          RecordingController(
            requestRuntimePermissions: (_) async {},
            bridge: ObdBridge(DidscoutPolicy(), nativeApi: fakeNative),
            recordingsDirectory: () async => tempDir,
            sessionIdFactory: () => 'fixed-session-id',
            clock: () => now,
            tickInterval: const Duration(milliseconds: 1),
            loadSettings: () async => const AppSettings.defaultValues()
                .copyWith(scoutWhileRecording: false, groupBmsReads: grouped),
            loadDiscoveryState: () async =>
                DiscoveryState()
                  ..ecus['vag29-7B'] = EcuInfo(
                    requestHeader: '17FC007B',
                    responseHeader: '17FE007B',
                    protocol: 7,
                    multiDid: MultiDidSupport.supported,
                  ),
            saveDiscoveryState: (_) async {},
          );

      void answerWith(List<ObdSignalExchangeMessage> exchanges) {
        fakeNative.liveStateResult = ObdLiveStateMessage(
          link: ObdLinkStateMessage(state: statusLink),
          timebaseId: 't1',
          exchanges: exchanges,
        );
      }

      Future<void> startWith(
        List<ObdSignalExchangeMessage> exchanges, {
        required bool grouped,
      }) async {
        answerWith(exchanges);
        controller.dispose();
        controller = newController(grouped: grouped);
        await controller.start();
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      /// Adopts a recording native is already running, whose plan this
      /// controller never built; [grouped] is only what the settings say.
      Future<void> adoptWith(
        List<ObdSignalExchangeMessage> exchanges, {
        required bool grouped,
      }) async {
        answerWith(exchanges);
        fakeNative.recordingStateResult = ObdRecordingStateMessage(
          sessionId: 'orphan',
          state: ObdRecordingStateValueMessage.recording,
          lastFlushedSequence: 0,
          bufferBytes: 0,
          gapCount: 0,
          resumedAfterRestart: false,
          oneShotQueueDepth: 0,
        );
        controller.dispose();
        controller = newController(grouped: grouped);
        expect(await controller.adoptRunningRecording(), isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      /// 40 kWh stored energy from the gateway, which the charging power
      /// estimate needs next to the battery management's values.
      ObdSignalExchangeMessage gatewayEnergy(Duration age) =>
          ObdSignalExchangeMessage(
            signalId: VehicleSignalIds.gatewayEnergy,
            transport: ObdTransportStatusMessage.ok,
            rawResponseText: '77A 07 62 2A B8 00 00 06 40',
            receivedAtEpochMs: now.subtract(age).millisecondsSinceEpoch,
          );

      ObdSignalExchangeMessage single(
        String signalId,
        List<int> payload,
        Duration age,
      ) {
        final did = signalId.substring(signalId.length - 4).toUpperCase();
        return bmsExchange(signalId, bmsReply(records({did: payload})), age);
      }

      List<ObdSignalExchangeMessage> singles(Duration age) => [
        single(VehicleSignalIds.batteryTemp, batteryTempPayload, age),
        single(VehicleSignalIds.soc0319, soc0319Payload, age),
        single(VehicleSignalIds.soc0340, soc0340Payload, age),
        single(VehicleSignalIds.chargePowerMaxRaw, maxRawPayload, age),
        single(VehicleSignalIds.netCharge, netChargePayload, age),
      ];

      final members = [
        VehicleSignalIds.batteryTemp,
        VehicleSignalIds.soc0319,
        VehicleSignalIds.soc0340,
        VehicleSignalIds.chargePowerMaxRaw,
        VehicleSignalIds.netCharge,
      ];

      Set<String> plannedSignalIds() => {
        for (final step in fakeNative.lastStartRecordingRequest!.plan.steps)
          step.signalId,
      };

      test('the plan carries the grouped reads, and the poll asks for them '
          'and their members', () async {
        await startWith([], grouped: true);

        final planned = plannedSignalIds();
        expect(planned, containsAll([coreSignalId, chargeSignalId]));
        expect(planned, isNot(contains(VehicleSignalIds.soc0319)));
        final queried = fakeNative.lastLiveStateSignalIds!;
        expect(queried, containsAll([coreSignalId, chargeSignalId]));
        expect(queried, containsAll(members));
        expect(queried, contains(VehicleSignalIds.speed));

        await controller.stop();
      });

      test('without grouping the plan keeps the single steps, and the poll '
          'asks for the same ids', () async {
        await startWith([], grouped: true);
        final groupedQuery = fakeNative.lastLiveStateSignalIds;
        await controller.stop();

        await startWith([], grouped: false);

        final planned = plannedSignalIds();
        expect(planned, containsAll(members));
        expect(planned, isNot(contains(coreSignalId)));
        expect(planned, isNot(contains(chargeSignalId)));
        final queried = fakeNative.lastLiveStateSignalIds!;
        expect(queried, containsAll([coreSignalId, chargeSignalId]));
        expect(queried, containsAll(members));
        expect(queried, groupedQuery);

        await controller.stop();
      });

      test('a grouped exchange gives the live values and held samples the '
          'single reads give', () async {
        const age = Duration(seconds: 10);
        await startWith(singles(age), grouped: false);
        final singleInfo = controller.liveInfo;
        final singleSamples = controller.vehicleData.samples;
        await controller.stop();

        await startWith([
          coreExchange(age),
          chargeExchange(age),
        ], grouped: true);
        final info = controller.liveInfo;
        final samples = controller.vehicleData.samples;

        expect(info.batteryTempC, 25);
        expect(info.socBms0319Percent, 60);
        expect(info.socBms0340Percent, 60);
        expect(info.batteryTempC, singleInfo.batteryTempC);
        expect(info.socBms0319Percent, singleInfo.socBms0319Percent);
        expect(info.socBms0340Percent, singleInfo.socBms0340Percent);
        expect(samples.keys.toSet(), singleSamples.keys.toSet());
        for (final MapEntry(:key, :value) in singleSamples.entries) {
          expect(samples[key]!.payload, value.payload, reason: key);
          expect(samples[key]!.receivedAt, value.receivedAt, reason: key);
        }
        expect(samples.keys, contains(VehicleSignalIds.netCharge));
        expect(samples.keys, contains(VehicleSignalIds.chargePowerMaxRaw));

        await controller.stop();
      });

      test('a grouped member older than its freshness window is held but '
          'not shown, like a single read', () async {
        await startWith([
          coreExchange(const Duration(seconds: 76)),
        ], grouped: true);

        expect(controller.liveInfo.socBms0319Percent, isNull);
        expect(controller.liveInfo.batteryTempC, isNull);
        expect(
          controller.vehicleData.samples[VehicleSignalIds.soc0319]?.payload,
          soc0319Payload,
        );

        await controller.stop();
      });

      test('a grouped reply that does not split yields no values and '
          'replaces no held sample', () async {
        await startWith([
          coreExchange(const Duration(seconds: 10)),
        ], grouped: true);
        expect(controller.liveInfo.socBms0319Percent, 60);

        fakeNative.liveStateResult = ObdLiveStateMessage(
          link: ObdLinkStateMessage(state: statusLink),
          timebaseId: 't1',
          exchanges: [
            coreExchange(
              const Duration(seconds: 1),
              replacing: {
                '0319': soc0319Payload,
                '1E10': batteryTempPayload,
                '0340': soc0340Payload,
              },
            ),
          ],
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(controller.liveInfo.socBms0319Percent, isNull);
        expect(controller.liveInfo.socBms0340Percent, isNull);
        expect(controller.liveInfo.batteryTempC, isNull);
        expect(
          controller.vehicleData.samples[VehicleSignalIds.soc0319]?.receivedAt
              .toUtc(),
          now.subtract(const Duration(seconds: 10)),
        );

        await controller.stop();
      });

      test('a grouped reply with a record of the wrong length yields no '
          'values at all', () async {
        await startWith([
          coreExchange(
            const Duration(seconds: 10),
            replacing: {
              '1E10': [...batteryTempPayload, 0x55],
              '0319': soc0319Payload,
              '0340': soc0340Payload,
            },
          ),
        ], grouped: true);

        expect(controller.liveInfo.socBms0319Percent, isNull);
        expect(controller.liveInfo.batteryTempC, isNull);
        expect(controller.vehicleData.samples, isEmpty);

        await controller.stop();
      });

      test('a started recording without grouping decodes its single '
          'exchanges though the group ids are queried too', () async {
        await startWith(singles(const Duration(seconds: 10)), grouped: false);

        expect(
          fakeNative.lastLiveStateSignalIds,
          containsAll([coreSignalId, chargeSignalId]),
        );
        expect(controller.liveInfo.batteryTempC, 25);
        expect(controller.liveInfo.socBms0319Percent, 60);
        expect(controller.liveInfo.socBms0340Percent, 60);
        expect(
          controller.vehicleData.samples.keys,
          containsAll([
            VehicleSignalIds.netCharge,
            VehicleSignalIds.chargePowerMaxRaw,
          ]),
        );

        await controller.stop();
      });

      test('an adopted recording decodes grouped exchanges like a started '
          'one, whatever its settings say', () async {
        const age = Duration(seconds: 10);
        final exchanges = [
          coreExchange(age),
          chargeExchange(age),
          gatewayEnergy(age),
        ];
        await startWith(exchanges, grouped: true);
        final startedInfo = controller.liveInfo;
        final startedSamples = controller.vehicleData.samples;
        await controller.stop();

        await adoptWith(exchanges, grouped: false);
        final info = controller.liveInfo;
        final samples = controller.vehicleData.samples;

        expect(info.batteryTempC, 25);
        expect(info.socBms0319Percent, 60);
        expect(info.socBms0340Percent, 60);
        expect(info.chargePowerMaxEstimateKw, 135);
        expect(info.batteryTempC, startedInfo.batteryTempC);
        expect(info.socBms0319Percent, startedInfo.socBms0319Percent);
        expect(info.socBms0340Percent, startedInfo.socBms0340Percent);
        expect(
          info.chargePowerMaxEstimateKw,
          startedInfo.chargePowerMaxEstimateKw,
        );
        expect(samples.keys.toSet(), startedSamples.keys.toSet());
        expect(samples.keys, contains(VehicleSignalIds.netCharge));
        for (final MapEntry(:key, :value) in startedSamples.entries) {
          expect(samples[key]!.payload, value.payload, reason: key);
          expect(samples[key]!.receivedAt, value.receivedAt, reason: key);
        }

        await controller.stop();
      });

      test('an adopted recording asks for the grouped and the single ids '
          'and decodes single exchanges', () async {
        await adoptWith(singles(const Duration(seconds: 10)), grouped: true);

        expect(
          fakeNative.lastLiveStateSignalIds,
          containsAll([coreSignalId, chargeSignalId, ...members]),
        );
        expect(controller.liveInfo.socBms0319Percent, 60);
        expect(controller.liveInfo.batteryTempC, 25);

        await controller.stop();
      });

      test('a group and a single exchange for one signal give the newer '
          'reception, in either exchange order', () async {
        final newerSingle = single(VehicleSignalIds.batteryTemp, [
          0x02,
          0x10,
        ], const Duration(seconds: 5));
        final olderGroup = coreExchange(const Duration(seconds: 10));
        final newerGroup = coreExchange(const Duration(seconds: 5));
        final olderSingle = single(VehicleSignalIds.batteryTemp, [
          0x02,
          0x10,
        ], const Duration(seconds: 10));

        for (final exchanges in [
          [olderGroup, newerSingle],
          [newerSingle, olderGroup],
        ]) {
          await startWith(exchanges, grouped: true);
          expect(controller.liveInfo.batteryTempC, 26);
          expect(
            controller
                .vehicleData
                .samples[VehicleSignalIds.batteryTemp]!
                .receivedAt
                .toUtc(),
            now.subtract(const Duration(seconds: 5)),
          );
          await controller.stop();
        }
        for (final exchanges in [
          [newerGroup, olderSingle],
          [olderSingle, newerGroup],
        ]) {
          await startWith(exchanges, grouped: true);
          expect(controller.liveInfo.batteryTempC, 25);
          await controller.stop();
        }
      });

      test('an extra DID answered in a group is not shown as a live '
          'signal', () async {
        await startWith([
          chargeExchange(const Duration(seconds: 10)),
        ], grouped: true);

        expect(
          controller.vehicleData.samples.keys,
          isNot(contains('vag29-7B_2206c8')),
        );

        await controller.stop();
      });
    });
  });

  group('vehicle data reads on demand', () {
    final now = DateTime.utc(2026, 1, 1, 12);

    const responseHeaders = {
      'vag29-7B': '17FE007B',
      'motor-rear': '18DAF106',
      'motor-front': '18DAF107',
      'hcp1': '18DAF10F',
    };
    const fastSignalIds = {
      VehicleSignalIds.netCharge,
      VehicleSignalIds.energy,
      VehicleSignalIds.packVoltages,
      VehicleSignalIds.rearMotorRpm,
      VehicleSignalIds.rearMotorTorque,
    };

    String hex(int v) => v.toRadixString(16).padLeft(2, '0').toUpperCase();

    /// A single-frame positive reply to [signalId]'s read carrying [data]
    /// after the DID echo.
    ObdSignalExchangeMessage reply(
      String signalId,
      List<int> data, {
      ObdTransportStatusMessage transport = ObdTransportStatusMessage.ok,
      Duration age = Duration.zero,
    }) {
      final did = commandOf(signalId).substring(2);
      final bytes = [
        0x62,
        int.parse(did.substring(0, 2), radix: 16),
        int.parse(did.substring(2), radix: 16),
        ...data,
      ];
      final header = responseHeaders[moduleIdOf(signalId)]!;
      return ObdSignalExchangeMessage(
        signalId: signalId,
        transport: transport,
        rawResponseText:
            '$header ${hex(bytes.length)} ${bytes.map(hex).join(' ')}',
        receivedAtEpochMs: now.subtract(age).millisecondsSinceEpoch,
      );
    }

    /// An answer that carries no value, as a timeout does.
    ObdSignalExchangeMessage timedOut(String signalId) =>
        ObdSignalExchangeMessage(
          signalId: signalId,
          transport: ObdTransportStatusMessage.timeout,
        );

    /// What native reports for a queued read it gives up, as when the
    /// poller stops.
    ObdSignalExchangeMessage cancelled(String signalId) =>
        ObdSignalExchangeMessage(
          signalId: signalId,
          transport: ObdTransportStatusMessage.cancelled,
        );

    /// 0588 at 1200 ampere-seconds net charge.
    ObdSignalExchangeMessage netCharge() =>
        reply(VehicleSignalIds.netCharge, [0x80, 0x00, 0x04, 0xB0]);

    /// A discovery state that knows the battery management ECU and has
    /// found the module voltages DID on it.
    DiscoveryState bmsState() => DiscoveryState()
      ..ecus['vag29-7B'] = EcuInfo(
        requestHeader: '17FC007B',
        responseHeader: '17FE007B',
        protocol: 7,
        discovered: {'2711'},
      );

    RecordingController build({
      bool scout = false,
      DiscoveryState? state,
      Duration interval = const Duration(hours: 1),
      Duration timeout = const Duration(seconds: 15),
      Future<String> Function()? loadAppVersion,
      Future<void> Function(DiscoveryState)? saveDiscoveryState,
      CommandPolicy? policy,
    }) {
      fakeNative.liveStateResult = _liveStateWithLink(
        ObdLinkStateValueMessage.connected,
      );
      return RecordingController(
        requestRuntimePermissions: (_) async {},
        bridge: ObdBridge(policy ?? DidscoutPolicy(), nativeApi: fakeNative),
        recordingsDirectory: () async => tempDir,
        sessionIdFactory: () => 'fixed-session-id',
        clock: () => now,
        vehicleDataInterval: interval,
        vehicleDataRefreshTimeout: timeout,
        // These tests deliver every result themselves; a discovery round
        // of its own would add batches to what they count.
        discoveryPumpInterval: const Duration(hours: 1),
        loadSettings: () async => const AppSettings.defaultValues().copyWith(
          scoutWhileRecording: scout,
        ),
        loadAppVersion: loadAppVersion,
        loadDiscoveryState: () async => state ?? DiscoveryState(),
        saveDiscoveryState: saveDiscoveryState ?? (_) async {},
      );
    }

    Future<void> startRecording({
      bool scout = false,
      DiscoveryState? state,
      Duration interval = const Duration(hours: 1),
      Duration timeout = const Duration(seconds: 15),
      Future<void> Function(DiscoveryState)? saveDiscoveryState,
    }) async {
      controller = build(
        scout: scout,
        state: state,
        interval: interval,
        timeout: timeout,
        saveDiscoveryState: saveDiscoveryState,
      );
      await controller.start();
    }

    /// Runs [body] and returns the periods of the periodic timers armed by
    /// it and by whatever it started.
    Future<List<Duration>> periodicTimersOf(
      Future<void> Function() body,
    ) async {
      final periods = <Duration>[];
      await runZoned(
        body,
        zoneSpecification: ZoneSpecification(
          createPeriodicTimer: (self, parent, zone, period, callback) {
            periods.add(period);
            return parent.createPeriodicTimer(zone, period, callback);
          },
        ),
      );
      return periods;
    }

    Future<void> settle() =>
        Future<void>.delayed(const Duration(milliseconds: 20));

    /// Answers every read of the [index]th batch.
    void answerBatch(int index) {
      for (final step in fakeNative.enqueued[index].$2) {
        controller.deliverOneShotResultForTesting(timedOut(step.signalId));
      }
    }

    Set<String> signalIds(int index) => {
      for (final step in fakeNative.enqueued[index].$2) step.signalId,
    };

    test(
      'a visible page during a recording queues one full batch at once, '
      'one priority step per signal, the reads of a module adjacent',
      () async {
        await startRecording();

        controller.setVehicleDataVisible(true);
        await settle();

        expect(fakeNative.enqueued, hasLength(1));
        final (modules, steps) = fakeNative.enqueued.single;
        expect(
          [for (final m in modules) m.moduleId],
          ['vag29-7B', 'motor-rear', 'motor-front', 'hcp1'],
        );
        expect(steps, hasLength(20));
        expect({for (final s in steps) s.signalId}, hasLength(20));
        expect(
          [for (final s in steps) s.moduleId],
          [
            ...List.filled(16, 'vag29-7B'),
            'motor-rear',
            'motor-rear',
            'motor-front',
            'hcp1',
          ],
        );
        for (final step in steps) {
          expect(step.signalId, signalIdFor(step.moduleId, step.command));
          expect(step.priority, isTrue, reason: step.signalId);
          expect(step.intervalMs, 0, reason: step.signalId);
          expect(
            step.responseHeader,
            responseHeaders[step.moduleId],
            reason: step.signalId,
          );
        }
        final commands = {for (final s in steps) s.signalId: s.command};
        expect(commands[VehicleSignalIds.netCharge], '220588');
        expect(commands[VehicleSignalIds.rearMotorRpm], '221050');
        expect(commands[VehicleSignalIds.rearMotorTorque], '220364');
        expect(commands[VehicleSignalIds.frontMotorDistance], '22086D');
        expect(commands[VehicleSignalIds.hcp1Voltage], '222008');

        final byId = {for (final m in modules) m.moduleId: m};
        expect(
          byId['vag29-7B']!.readDeadlineMs,
          const AppSettings.defaultValues().readTimeoutMs + 10000,
        );
        expect(byId['motor-rear']!.setup, contains('ATSH18DA06F1'));
        expect(byId['motor-front']!.setup, contains('ATSH18DA07F1'));
        expect(byId['hcp1']!.setup, contains('ATSH18DA0FF1'));
        for (final id in ['motor-rear', 'motor-front']) {
          expect(byId[id]!.shutsGatedGroupIds, ['chassis'], reason: id);
        }
        for (final id in ['vag29-7B', 'hcp1']) {
          expect(byId[id]!.shutsGatedGroupIds, isNull, reason: id);
        }
      },
    );

    test('a batch with a command the policy refuses does not reach native, '
        'not even in part', () async {
      controller = build(policy: _PolicyWithout('221050'));
      await controller.start();
      expect(controller.phase, RecordingPhase.recording);

      controller.setVehicleDataVisible(true);
      await settle();
      await controller.refreshVehicleData();

      expect(fakeNative.enqueued, isEmpty);
      expect(controller.vehicleDataRefreshPending, isFalse);
    });

    test('the following ticks queue the fast signals, the sixth the full '
        'set again', () async {
      await startRecording();
      controller.setVehicleDataVisible(true);
      await settle();

      for (var tick = 1; tick <= 6; tick++) {
        answerBatch(tick - 1);
        controller.vehicleDataTickForTesting();
        await settle();
        expect(fakeNative.enqueued, hasLength(tick + 1));
      }

      expect(signalIds(0), hasLength(20));
      for (var batch = 1; batch <= 5; batch++) {
        expect(signalIds(batch), fastSignalIds, reason: 'batch $batch');
      }
      expect(signalIds(6), hasLength(20));
    });

    test('a signal whose read is unanswered is not queued again, and the '
        'full batch that fell due meanwhile follows without it', () async {
      await startRecording();
      controller.setVehicleDataVisible(true);
      await settle();

      for (var tick = 1; tick <= 6; tick++) {
        controller.vehicleDataTickForTesting();
      }
      await settle();
      expect(fakeNative.enqueued, hasLength(1));

      final answered = signalIds(0)..remove(VehicleSignalIds.moduleVoltages);
      for (final signalId in answered) {
        controller.deliverOneShotResultForTesting(timedOut(signalId));
      }
      controller.vehicleDataTickForTesting();
      await settle();

      expect(fakeNative.enqueued, hasLength(2));
      expect(fakeNative.enqueued[1].$2, hasLength(19));
      expect(signalIds(1), answered);
    });

    test('after a refresh timed out the next tick queues nothing while its '
        'reads are unanswered', () async {
      await startRecording(timeout: const Duration(milliseconds: 40));
      controller.setVehicleDataVisible(true);

      await controller.refreshVehicleData();
      expect(fakeNative.enqueued, hasLength(1));

      controller.vehicleDataTickForTesting();
      await settle();
      expect(fakeNative.enqueued, hasLength(1));
    });

    test('a full batch the bridge refuses is tried again on every tick until '
        'one is accepted', () async {
      await startRecording();
      fakeNative.enqueueResult =
          ObdOneShotEnqueueResultMessage.noActiveRecording;
      controller.setVehicleDataVisible(true);
      await settle();
      expect(fakeNative.enqueued, hasLength(1));

      controller.vehicleDataTickForTesting();
      await settle();
      expect(fakeNative.enqueued, hasLength(2));
      expect(signalIds(1), hasLength(20));

      fakeNative.enqueueResult = ObdOneShotEnqueueResultMessage.accepted;
      controller.vehicleDataTickForTesting();
      await settle();
      expect(fakeNative.enqueued, hasLength(3));
      expect(signalIds(2), hasLength(20));

      answerBatch(2);
      controller.vehicleDataTickForTesting();
      await settle();
      expect(fakeNative.enqueued, hasLength(4));
      expect(signalIds(3), fastSignalIds);
    });

    test('the timer queues batches by itself while the page is visible and '
        'stops when it is hidden', () async {
      await startRecording(interval: const Duration(milliseconds: 10));
      controller.setVehicleDataVisible(true);
      await settle();
      expect(fakeNative.enqueued, hasLength(1));
      answerBatch(0);

      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(fakeNative.enqueued.length, greaterThan(1));
      expect(signalIds(1), fastSignalIds);

      controller.setVehicleDataVisible(false);
      await settle();
      final queued = fakeNative.enqueued.length;
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(fakeNative.enqueued, hasLength(queued));
    });

    test('nothing is queued while the page is hidden', () async {
      await startRecording(interval: const Duration(milliseconds: 5));

      controller.vehicleDataTickForTesting();
      await Future<void>.delayed(const Duration(milliseconds: 40));

      expect(fakeNative.enqueued, isEmpty);
      expect(controller.vehicleDataRefreshPending, isFalse);
    });

    test('a visible page without a recording queues nothing, and starts '
        'reading once a recording starts', () async {
      controller.setVehicleDataVisible(true);
      await controller.refreshVehicleData();
      await settle();
      expect(fakeNative.enqueued, isEmpty);
      expect(controller.vehicleDataRefreshPending, isFalse);

      fakeNative.liveStateResult = _liveStateWithLink(
        ObdLinkStateValueMessage.connected,
      );
      await controller.start();
      await settle();

      expect(fakeNative.enqueued, hasLength(1));
      expect(signalIds(0), hasLength(20));
    });

    test('the timer stops when the recording ends', () async {
      await startRecording(interval: const Duration(milliseconds: 10));
      controller.setVehicleDataVisible(true);
      await settle();
      answerBatch(0);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      await controller.stop();
      final queued = fakeNative.enqueued.length;
      await Future<void>.delayed(const Duration(milliseconds: 60));

      expect(fakeNative.enqueued, hasLength(queued));
      expect(controller.vehicleDataRefreshPending, isFalse);
    });

    test('a disposed controller told that the page is visible queues nothing '
        'and arms no timer', () async {
      final disposed = build();
      await disposed.start();
      disposed.dispose();

      final periods = await periodicTimersOf(
        () async => disposed.setVehicleDataVisible(true),
      );
      await settle();

      expect(periods, isEmpty);
      expect(fakeNative.enqueued, isEmpty);
    });

    test('a start still in flight when the controller is disposed arms no '
        'vehicle data timer', () async {
      const interval = Duration(milliseconds: 7);
      final appVersion = Completer<String>();
      final disposed = build(
        interval: interval,
        loadAppVersion: () => appVersion.future,
      );

      final periods = await periodicTimersOf(() async {
        disposed.setVehicleDataVisible(true);
        final started = disposed.start();
        await waitFor(() => fakeNative.lastStartRecordingRequest != null);
        disposed.dispose();
        appVersion.complete('1.0.0-test');
        await started;
      });

      expect(disposed.phase, RecordingPhase.recording);
      expect(periods, isNot(contains(interval)));
      expect(fakeNative.enqueued, isEmpty);
      // Ends the polling the late start armed.
      await disposed.stop();
    });

    test(
      'while stop tears the recording down nothing more is queued',
      () async {
        final saved = Completer<void>();
        var holdSave = false;
        await startRecording(
          scout: true,
          saveDiscoveryState: (_) async {
            if (holdSave) await saved.future;
          },
        );
        controller.setVehicleDataVisible(true);
        await settle();
        answerBatch(0);
        expect(fakeNative.enqueued, hasLength(1));

        holdSave = true;
        final stopped = controller.stop();
        await settle();
        expect(controller.phase, RecordingPhase.recording);
        controller
          ..setVehicleDataVisible(false)
          ..setVehicleDataVisible(true);
        await controller.refreshVehicleData();
        await settle();

        expect(fakeNative.enqueued, hasLength(1));
        expect(controller.vehicleDataRefreshPending, isFalse);
        saved.complete();
        await stopped;
        expect(controller.phase, RecordingPhase.finished);
      },
    );

    test('the batches the timer queues are no refresh and notify '
        'nobody', () async {
      await startRecording();
      var notified = 0;
      controller.addListener(() => notified++);

      controller.setVehicleDataVisible(true);
      expect(notified, 0);
      await settle();
      expect(fakeNative.enqueued, hasLength(1));
      expect(controller.vehicleDataRefreshPending, isFalse);

      answerBatch(0);
      controller.vehicleDataTickForTesting();
      await settle();
      expect(fakeNative.enqueued, hasLength(2));
      expect(controller.vehicleDataRefreshPending, isFalse);
      expect(notified, 0);
    });

    test('a refresh notifies when it starts and when it ends', () async {
      await startRecording();
      final pending = <bool>[];
      controller.addListener(
        () => pending.add(controller.vehicleDataRefreshPending),
      );

      final refresh = controller.refreshVehicleData();
      expect(pending, [true]);
      await settle();
      answerBatch(0);
      await refresh;

      expect(pending, [true, false]);
    });

    test('a refresh queues only the signals without an unanswered read and '
        'waits for those reads as well', () async {
      await startRecording();
      controller.setVehicleDataVisible(true);
      await settle();
      final slowSignalIds = signalIds(0).difference(fastSignalIds);
      for (final signalId in slowSignalIds) {
        controller.deliverOneShotResultForTesting(timedOut(signalId));
      }
      var completed = false;

      final refresh = controller.refreshVehicleData().then(
        (_) => completed = true,
      );
      await settle();
      expect(controller.vehicleDataRefreshPending, isTrue);
      expect(fakeNative.enqueued, hasLength(2));
      expect(signalIds(1), slowSignalIds);

      answerBatch(1);
      await settle();
      expect(completed, isFalse);
      expect(controller.vehicleDataRefreshPending, isTrue);

      for (final signalId in fastSignalIds) {
        controller.deliverOneShotResultForTesting(timedOut(signalId));
      }
      await refresh;
      expect(controller.vehicleDataRefreshPending, isFalse);
      expect(fakeNative.enqueued, hasLength(2));
    });

    test('a refresh completes with the last result of its batch, whatever '
        'the outcome', () async {
      await startRecording();
      var completed = false;

      final refresh = controller.refreshVehicleData().then(
        (_) => completed = true,
      );
      await settle();
      expect(controller.vehicleDataRefreshPending, isTrue);
      final ids = signalIds(0).toList();
      for (final id in ids.take(ids.length - 1)) {
        controller.deliverOneShotResultForTesting(timedOut(id));
      }
      await settle();
      expect(completed, isFalse);
      expect(controller.vehicleDataRefreshPending, isTrue);

      controller.deliverOneShotResultForTesting(timedOut(ids.last));
      await refresh;

      expect(completed, isTrue);
      expect(controller.vehicleDataRefreshPending, isFalse);
      expect(fakeNative.enqueued, hasLength(1));
    });

    test('a refresh while one is pending queues nothing more', () async {
      await startRecording();

      final first = controller.refreshVehicleData();
      await settle();
      final second = controller.refreshVehicleData();
      await settle();
      expect(fakeNative.enqueued, hasLength(1));

      answerBatch(0);
      await Future.wait([first, second]);
      expect(controller.vehicleDataRefreshPending, isFalse);
    });

    test('a refresh completes after the timeout when results are missing, '
        'and a late timeout of its read is still its own: discovery, which '
        'would book the DID as slow, does not get it', () async {
      final state = bmsState();
      await startRecording(
        scout: true,
        state: state,
        timeout: const Duration(milliseconds: 40),
      );
      final passedOn = <ProbeResult>[];
      controller.discoveryExecutorForTesting!.results.listen(passedOn.add);
      final bms = state.ecus['vag29-7B']!;

      await controller.refreshVehicleData();

      expect(controller.vehicleDataRefreshPending, isFalse);
      controller.deliverOneShotResultForTesting(
        timedOut(VehicleSignalIds.moduleVoltages),
      );
      await settle();
      expect(passedOn, isEmpty);
      expect(bms.slow, isEmpty);
      expect(bms.discovered, contains('2711'));

      // With no own read left, the same result is discovery's.
      controller.deliverOneShotResultForTesting(
        timedOut(VehicleSignalIds.moduleVoltages),
      );
      await settle();
      expect(
        [for (final r in passedOn) r.signalId],
        [VehicleSignalIds.moduleVoltages],
      );
      expect(bms.slow, contains('2711'));
    });

    test('a read is own only once the bridge accepted it: a result arriving '
        'while a refused enqueue is in flight goes to discovery', () async {
      await startRecording(scout: true);
      final passedOn = <ProbeResult>[];
      controller.discoveryExecutorForTesting!.results.listen(passedOn.add);
      fakeNative
        ..enqueueGate = Completer<void>()
        ..enqueueResult = ObdOneShotEnqueueResultMessage.noActiveRecording;

      final refresh = controller.refreshVehicleData();
      await settle();
      expect(fakeNative.enqueued, hasLength(1));
      controller.deliverOneShotResultForTesting(
        cancelled(VehicleSignalIds.moduleVoltages),
      );
      await settle();

      expect(
        [for (final r in passedOn) r.signalId],
        [VehicleSignalIds.moduleVoltages],
      );
      expect(passedOn.single.status, isA<ProbeCancelled>());

      fakeNative.enqueueGate!.complete();
      await refresh;
      expect(controller.vehicleDataRefreshPending, isFalse);
    });

    test('a refresh the bridge refuses completes at once', () async {
      await startRecording();
      fakeNative.enqueueResult = ObdOneShotEnqueueResultMessage.queueFull;

      await controller.refreshVehicleData();

      expect(controller.vehicleDataRefreshPending, isFalse);
    });

    test('a refresh completes when ending the recording abandons it', () async {
      await startRecording();
      final refresh = controller.refreshVehicleData();
      await settle();

      await controller.stop();
      await refresh;

      expect(controller.vehicleDataRefreshPending, isFalse);
    });

    test("an own result is held and not passed on to discovery", () async {
      await startRecording(scout: true);
      final passedOn = <ProbeResult>[];
      controller.discoveryExecutorForTesting!.results.listen(passedOn.add);
      final refresh = controller.refreshVehicleData();
      await settle();

      controller.deliverOneShotResultForTesting(netCharge());
      await settle();

      final sample = controller.vehicleData.samples[VehicleSignalIds.netCharge];
      expect(sample?.payload, [0x80, 0x00, 0x04, 0xB0]);
      expect(sample?.receivedAt.toUtc(), now);
      expect(passedOn, isEmpty);
      answerBatch(0);
      await refresh;
    });

    test('a result nobody here asked for is held and passed on to '
        'discovery', () async {
      await startRecording(scout: true);
      final passedOn = <ProbeResult>[];
      controller.discoveryExecutorForTesting!.results.listen(passedOn.add);

      controller.deliverOneShotResultForTesting(netCharge());
      await settle();

      expect(
        controller.vehicleData.samples,
        contains(VehicleSignalIds.netCharge),
      );
      expect(passedOn, hasLength(1));
      expect(passedOn.single.signalId, VehicleSignalIds.netCharge);
      expect(passedOn.single.status, isA<ProbeOk>());
    });

    test('with the same DID queued on both sides the first result is ours '
        'and the second goes to discovery', () async {
      await startRecording(scout: true);
      final passedOn = <ProbeResult>[];
      controller.discoveryExecutorForTesting!.results.listen(passedOn.add);
      final refresh = controller.refreshVehicleData();
      await settle();

      controller
        ..deliverOneShotResultForTesting(netCharge())
        ..deliverOneShotResultForTesting(netCharge());
      await settle();

      expect(passedOn, hasLength(1));
      answerBatch(0);
      await refresh;
    });

    test('an own read that failed is counted but holds nothing', () async {
      await startRecording(scout: true);
      final passedOn = <ProbeResult>[];
      controller.discoveryExecutorForTesting!.results.listen(passedOn.add);
      final refresh = controller.refreshVehicleData();
      await settle();

      controller.deliverOneShotResultForTesting(
        timedOut(VehicleSignalIds.netCharge),
      );
      await settle();

      expect(controller.vehicleData.samples, isEmpty);
      expect(passedOn, isEmpty);
      answerBatch(0);
      await refresh;
    });

    test('the held samples reach the page and its notifications', () async {
      await startRecording();
      var notified = 0;
      controller.addListener(() => notified++);

      controller.deliverOneShotResultForTesting(
        reply(VehicleSignalIds.rearMotorRpm, [0x20, 0xCB]),
      );

      expect(notified, 1);
      final groups = buildVehicleData(
        info: controller.liveInfo,
        snapshot: controller.vehicleData,
        now: now,
      );
      final drive = groups.first.rows;
      expect(
        drive.singleWhere((r) => r.label == 'Rear motor speed').valueText,
        '8395 rpm',
      );
    });

    test(
      'a fast signal is stale 25 s after its sample, a slow one after '
      '150 s, and the net charge counter by its fixed step of 30 s',
      () async {
        await startRecording();
        controller
          ..deliverOneShotResultForTesting(
            reply(VehicleSignalIds.rearMotorRpm, [0x20, 0xCB]),
          )
          ..deliverOneShotResultForTesting(
            reply(VehicleSignalIds.hcp1Voltage, [0, 149]),
          )
          ..deliverOneShotResultForTesting(
            reply(VehicleSignalIds.netCharge, [
              0x80,
              0x00,
              0x00,
              0x00,
            ], age: const Duration(seconds: 10)),
          )
          ..deliverOneShotResultForTesting(netCharge());

        bool stale(String label, int seconds) =>
            buildVehicleData(
                  info: controller.liveInfo,
                  snapshot: controller.vehicleData,
                  now: now.add(Duration(seconds: seconds)),
                )
                .expand((group) => group.rows)
                .singleWhere((row) => row.label == label)
                .stale;

        expect(stale('Rear motor speed', 25), isFalse);
        expect(stale('Rear motor speed', 26), isTrue);
        expect(stale('Voltage, HCP1', 150), isFalse);
        expect(stale('Voltage, HCP1', 151), isTrue);
        expect(stale('HV current', 75), isFalse);
        expect(stale('HV current', 76), isTrue);
      },
    );

    test('the sidecar names the modules the plan does not', () async {
      await startRecording();
      final refresh = controller.refreshVehicleData();
      await settle();
      answerBatch(0);
      await refresh;
      await settle();

      final lines = [
        for (final line in await File(
          controller.markersFilePath!,
        ).readAsLines())
          jsonDecode(line) as Map<String, dynamic>,
      ];
      final added = [
        for (final line in lines.where((l) => l['type'] == 'modules'))
          for (final module in line['modules'] as List<dynamic>)
            (module as Map<String, dynamic>)['id'],
      ];
      expect(added, ['motor-rear', 'motor-front', 'hcp1']);
    });
  });

  group('tyre reads', () {
    final now = DateTime.utc(2026, 1, 1, 12);
    var clockNow = now;
    setUp(() => clockNow = now);

    /// How long a batch's results are waited for: 30 s, 2 s per read and
    /// the 3 min a read on a chassis ECU gets on top.
    const resultTimeout = Duration(seconds: 30 + 2 * 4 + 180);

    Map<ReadingQuantity, num> tyreValues() => {
      for (final MapEntry(:key, :value)
          in controller.liveInfo.tyreValues.entries)
        key: value.value,
    };

    /// Reply to `2218A<index>`: after the DID come four filler bytes, the
    /// wheel id (by default the one matching the slot), the pressure
    /// (98 = 2.45 bar) and the temperature (63 = 23 C).
    String tyreReply(
      int index, {
      int? wheel,
      int pressure = 98,
      int temp = 63,
    }) {
      String hex(int v) => v.toRadixString(16).padLeft(2, '0').toUpperCase();
      return [
        '775 10 0A 62 18 ${hex(0xA0 + index)} 01 02 03',
        '775 21 04 ${hex(wheel ?? 0x20 + index)} ${hex(pressure)} ${hex(temp)}',
      ].join('\n');
    }

    /// The result of slot [index]'s read carrying [raw].
    ObdSignalExchangeMessage slotResult(int index, String raw) =>
        ObdSignalExchangeMessage(
          signalId: 'tyres_2218a$index',
          transport: ObdTransportStatusMessage.ok,
          rawResponseText: raw,
          receivedAtEpochMs: clockNow.millisecondsSinceEpoch,
        );

    /// What native reports for a queued read it gives up.
    ObdSignalExchangeMessage cancelled(String signalId) =>
        ObdSignalExchangeMessage(
          signalId: signalId,
          transport: ObdTransportStatusMessage.cancelled,
        );

    /// Reports every read of the latest batch as given up.
    void answerLatestBatch() {
      for (final step in fakeNative.enqueued.last.$2) {
        controller.deliverOneShotResultForTesting(cancelled(step.signalId));
      }
    }

    /// A live state whose speed step read [kmh] [age] before [clockNow];
    /// without a speed exchange for a null [kmh].
    ObdLiveStateMessage speedState(
      int? kmh, {
      Duration age = Duration.zero,
    }) => ObdLiveStateMessage(
      link: ObdLinkStateMessage(state: ObdLinkStateValueMessage.connected),
      timebaseId: 't1',
      exchanges: [
        if (kmh != null)
          ObdSignalExchangeMessage(
            signalId: 'module7_22f40d',
            transport: ObdTransportStatusMessage.ok,
            rawResponseText:
                '18DAF104 04 62 F4 0D ${kmh.toRadixString(16).padLeft(2, '0')}',
            receivedAtEpochMs: clockNow.subtract(age).millisecondsSinceEpoch,
          ),
      ],
    );

    /// Waits until three more ticks have polled the live state. A fixed
    /// delay does not do: when the isolate stalls past it, the delay and
    /// the first tick fall due together and the test resumes before that
    /// tick's awaits have run. A tick is through once the next one starts,
    /// so two whole ticks have passed when this returns.
    Future<void> ticks() async {
      final polled = fakeNative.liveStateQueries.length;
      await waitFor(() => fakeNative.liveStateQueries.length >= polled + 3);
    }

    /// Moves the clock to [at] after [now], serves a speed of [kmh] read
    /// [age] before that moment and lets the ticks run.
    Future<void> drive(
      int? kmh, {
      Duration at = Duration.zero,
      Duration age = Duration.zero,
    }) async {
      clockNow = now.add(at);
      fakeNative.liveStateResult = speedState(kmh, age: age);
      await ticks();
    }

    RecordingController build({
      Duration tickInterval = const Duration(milliseconds: 1),
    }) => RecordingController(
      requestRuntimePermissions: (_) async {},
      bridge: ObdBridge(DidscoutPolicy(), nativeApi: fakeNative),
      recordingsDirectory: () async => tempDir,
      sessionIdFactory: () => 'fixed-session-id',
      clock: () => clockNow,
      tickInterval: tickInterval,
      loadSettings: () async => const AppSettings.defaultValues().copyWith(
        scoutWhileRecording: false,
      ),
    );

    /// Starts a recording of a vehicle doing [kmh] and lets the ticks run.
    Future<void> startAt(int? kmh) async {
      fakeNative.liveStateResult = speedState(kmh);
      controller = build();
      await controller.start();
      await ticks();
    }

    test('nothing is queued while the speed is unknown, stale or below '
        '25 km/h', () async {
      await startAt(null);
      expect(fakeNative.enqueued, isEmpty);

      // The speed is read every 20 s and counts for 2.5 times that.
      await drive(30, age: const Duration(seconds: 51));
      expect(controller.liveInfo.speedKmh, isNull);
      expect(fakeNative.enqueued, isEmpty);

      await drive(24);
      expect(controller.liveInfo.speedKmh, 24);
      expect(fakeNative.enqueued, isEmpty);

      await controller.stop();
    });

    test('at 25 km/h the four slots are queued as one batch of priority '
        'one-shots on the tyre module of the chassis group', () async {
      await startAt(25);

      final (modules, steps) = fakeNative.enqueued.single;
      final module = modules.single;
      expect(module.moduleId, 'tyres');
      expect(module.gatedGroupId, 'chassis');
      expect(module.setup, containsAll(['ATSH70B', 'ATCRA775']));
      expect(
        {for (final step in steps) step.signalId: step.command},
        {
          'tyres_2218a0': '2218A0',
          'tyres_2218a1': '2218A1',
          'tyres_2218a2': '2218A2',
          'tyres_2218a3': '2218A3',
        },
      );
      for (final step in steps) {
        expect(step.moduleId, 'tyres', reason: step.signalId);
        expect(step.responseHeader, '775', reason: step.signalId);
        expect(step.priority, isTrue, reason: step.signalId);
        expect(step.followUpOf, isNull, reason: step.signalId);
      }

      await controller.stop();
    });

    test('a fresh speed at the edge of its 50 s still counts', () async {
      await startAt(null);

      await drive(30, age: const Duration(seconds: 49));

      expect(fakeNative.enqueued, hasLength(1));

      await controller.stop();
    });

    test('the next batch waits for the results of the one before and for '
        '120 s since that one was accepted', () async {
      await startAt(30);
      expect(fakeNative.enqueued, hasLength(1));

      await drive(30, at: const Duration(seconds: 121));
      expect(fakeNative.enqueued, hasLength(1));

      answerLatestBatch();
      await ticks();
      expect(fakeNative.enqueued, hasLength(2));

      answerLatestBatch();
      await drive(30, at: const Duration(seconds: 121 + 119));
      expect(fakeNative.enqueued, hasLength(2));

      await drive(30, at: const Duration(seconds: 121 + 120));
      expect(fakeNative.enqueued, hasLength(3));

      await controller.stop();
    });

    test('one result still missing keeps the next batch back', () async {
      await startAt(30);
      for (final step in fakeNative.enqueued.single.$2.skip(1)) {
        controller.deliverOneShotResultForTesting(cancelled(step.signalId));
      }

      await drive(30, at: const Duration(seconds: 120));

      expect(fakeNative.enqueued, hasLength(1));

      await controller.stop();
    });

    test('a reply with values is held; a placeholder, a cancelled read and '
        'a NO DATA hold nothing, and all four count as done', () async {
      await startAt(30);
      controller
        ..deliverOneShotResultForTesting(slotResult(0, tyreReply(0)))
        ..deliverOneShotResultForTesting(
          slotResult(1, tyreReply(1, pressure: 0xFF, temp: 0xA7)),
        )
        ..deliverOneShotResultForTesting(cancelled('tyres_2218a2'))
        ..deliverOneShotResultForTesting(slotResult(3, 'NO DATA'));
      await ticks();

      expect(tyreValues(), {
        ReadingQuantity.tyrePressureFl: 2.45,
        ReadingQuantity.tyreTempFl: 23,
      });
      expect(fakeNative.enqueued, hasLength(1));

      await drive(30, at: const Duration(seconds: 120));
      expect(fakeNative.enqueued, hasLength(2));

      await controller.stop();
    });

    test('the results of a batch show their wheels', () async {
      await startAt(30);
      controller
        ..deliverOneShotResultForTesting(slotResult(0, tyreReply(0)))
        ..deliverOneShotResultForTesting(slotResult(1, tyreReply(1)))
        ..deliverOneShotResultForTesting(slotResult(2, tyreReply(2, temp: 54)))
        ..deliverOneShotResultForTesting(
          slotResult(3, tyreReply(3, pressure: 100)),
        );
      await ticks();

      expect(tyreValues(), {
        ReadingQuantity.tyrePressureFl: 2.45,
        ReadingQuantity.tyreTempFl: 23,
        ReadingQuantity.tyrePressureFr: 2.45,
        ReadingQuantity.tyreTempFr: 23,
        ReadingQuantity.tyrePressureRl: 2.45,
        ReadingQuantity.tyreTempRl: 14,
        ReadingQuantity.tyrePressureRr: 2.5,
        ReadingQuantity.tyreTempRr: 23,
      });

      await controller.stop();
    });

    test('results that never arrive are forgotten after the time a batch '
        'on a chassis ECU gets', () async {
      await startAt(30);

      await drive(30, at: resultTimeout - const Duration(seconds: 1));
      expect(fakeNative.enqueued, hasLength(1));

      await drive(30, at: resultTimeout);
      expect(fakeNative.enqueued, hasLength(2));

      await controller.stop();
    });

    test(
      'a batch the bridge refuses is tried again on the next tick',
      () async {
        fakeNative.enqueueResult = ObdOneShotEnqueueResultMessage.queueFull;
        await startAt(30);
        expect(fakeNative.enqueued.length, greaterThan(1));

        fakeNative.enqueueResult = ObdOneShotEnqueueResultMessage.accepted;
        await ticks();
        final queued = fakeNative.enqueued.length;
        await ticks();
        expect(fakeNative.enqueued, hasLength(queued));

        await controller.stop();
      },
    );

    test('while a batch is being handed to the bridge no second one is '
        'queued', () async {
      fakeNative.enqueueGate = Completer<void>();
      await startAt(30);
      expect(fakeNative.enqueued, hasLength(1));

      fakeNative.enqueueGate!.complete();
      await ticks();
      expect(fakeNative.enqueued, hasLength(1));

      await controller.stop();
    });

    test('the next recording does not wait for the batch of the one '
        'before', () async {
      await startAt(30);
      expect(fakeNative.enqueued, hasLength(1));
      await controller.stop();

      await controller.start();
      await ticks();

      expect(fakeNative.enqueued, hasLength(2));

      await controller.stop();
    });

    test('a result is shown at once, not only with the next tick', () async {
      fakeNative.liveStateResult = speedState(30);
      controller = build(tickInterval: const Duration(hours: 1));
      await controller.start();
      expect(controller.liveInfo.tyreValues, isEmpty);

      controller.deliverOneShotResultForTesting(slotResult(1, tyreReply(1)));
      await waitFor(() => controller.liveInfo.tyreValues.isNotEmpty);

      expect(tyreValues(), {
        ReadingQuantity.tyrePressureFr: 2.45,
        ReadingQuantity.tyreTempFr: 23,
      });

      await controller.stop();
    });

    test('a result arriving after stop is not shown in the next '
        'recording', () async {
      await startAt(30);
      await controller.stop();
      controller.deliverOneShotResultForTesting(slotResult(1, tyreReply(1)));

      await controller.start();
      await ticks();

      expect(controller.liveInfo.tyreValues, isEmpty);

      await controller.stop();
    });

    test(
      'a slot shows the wheel its reply names, not its slot position',
      () async {
        await startAt(30);
        controller.deliverOneShotResultForTesting(
          slotResult(0, tyreReply(0, wheel: 0x22, temp: 54)),
        );
        await ticks();

        expect(tyreValues(), {
          ReadingQuantity.tyrePressureRl: 2.45,
          ReadingQuantity.tyreTempRl: 14,
        });

        await controller.stop();
      },
    );

    test('a later batch without values keeps the ones held', () async {
      await startAt(30);
      controller
        ..deliverOneShotResultForTesting(slotResult(0, tyreReply(0)))
        ..deliverOneShotResultForTesting(slotResult(1, tyreReply(1)))
        ..deliverOneShotResultForTesting(cancelled('tyres_2218a2'))
        ..deliverOneShotResultForTesting(cancelled('tyres_2218a3'));
      await drive(30, at: const Duration(seconds: 120));
      expect(fakeNative.enqueued, hasLength(2));

      controller
        ..deliverOneShotResultForTesting(
          slotResult(0, tyreReply(0, pressure: 0xFF, temp: 0xA7)),
        )
        ..deliverOneShotResultForTesting(slotResult(1, 'NO DATA'))
        ..deliverOneShotResultForTesting(cancelled('tyres_2218a2'))
        ..deliverOneShotResultForTesting(cancelled('tyres_2218a3'));
      await ticks();

      expect(tyreValues(), {
        ReadingQuantity.tyrePressureFl: 2.45,
        ReadingQuantity.tyreTempFl: 23,
        ReadingQuantity.tyrePressureFr: 2.45,
        ReadingQuantity.tyreTempFr: 23,
      });

      await controller.stop();
    });

    test('tyre values stay with the time they were read at standstill, '
        'where nothing is read, until the recording stops', () async {
      await startAt(30);
      controller.deliverOneShotResultForTesting(slotResult(0, tyreReply(0)));
      answerLatestBatch();

      await drive(0, at: const Duration(minutes: 40));

      final held =
          controller.liveInfo.tyreValues[ReadingQuantity.tyrePressureFl]!;
      expect(held.value, 2.45);
      expect(held.at.isAtSameMomentAs(now), isTrue);
      expect(fakeNative.enqueued, hasLength(1));

      await controller.stop();
      expect(controller.liveInfo.tyreValues, isEmpty);
    });

    test('a reading of any tyre quantity reads the four slots once more, '
        'without waiting for the two minutes', () async {
      await startAt(30);
      expect(fakeNative.enqueued, hasLength(1));

      for (final (index, quantity) in tyreQuantities.indexed) {
        answerLatestBatch();
        await drive(30, at: Duration(seconds: 10 * (index + 1)));
        controller.readSourcesOf(quantity);
        await ticks();

        expect(
          fakeNative.enqueued,
          hasLength(index + 2),
          reason: quantity.name,
        );
        final (modules, steps) = fakeNative.enqueued.last;
        expect(modules.single.gatedGroupId, 'chassis', reason: quantity.name);
        expect(
          [for (final step in steps) step.command],
          ['2218A0', '2218A1', '2218A2', '2218A3'],
          reason: quantity.name,
        );
        expect(steps.every((step) => step.priority), isTrue);
      }

      await controller.stop();
    });

    test('a reading of a tyre quantity reads nothing within 10 s of the '
        'batch before, while that one has results outstanding or below '
        '25 km/h', () async {
      await startAt(30);
      answerLatestBatch();

      await drive(30, at: const Duration(seconds: 9));
      controller.readSourcesOf(ReadingQuantity.tyrePressureFl);
      await ticks();
      expect(fakeNative.enqueued, hasLength(1));

      await drive(30, at: const Duration(seconds: 10));
      controller.readSourcesOf(ReadingQuantity.tyrePressureFl);
      await ticks();
      expect(fakeNative.enqueued, hasLength(2));

      await drive(30, at: const Duration(seconds: 40));
      controller.readSourcesOf(ReadingQuantity.tyreTempRr);
      await ticks();
      expect(fakeNative.enqueued, hasLength(2));

      answerLatestBatch();
      await drive(24, at: const Duration(seconds: 50));
      controller.readSourcesOf(ReadingQuantity.tyreTempRr);
      await ticks();
      expect(fakeNative.enqueued, hasLength(2));

      await controller.stop();
    });
  });

  group('reads of the sources of a reading', () {
    final now = DateTime.utc(2026, 1, 1, 12);
    var clockNow = now;
    setUp(() => clockNow = now);

    Future<void> settle() =>
        Future<void>.delayed(const Duration(milliseconds: 20));

    /// Starts a recording whose controller neither ticks nor pumps
    /// discovery: these tests count every batch.
    Future<void> startRecording({bool scout = false}) async {
      fakeNative.liveStateResult = _liveStateWithLink(
        ObdLinkStateValueMessage.connected,
      );
      controller = RecordingController(
        requestRuntimePermissions: (_) async {},
        bridge: ObdBridge(DidscoutPolicy(), nativeApi: fakeNative),
        recordingsDirectory: () async => tempDir,
        sessionIdFactory: () => 'fixed-session-id',
        clock: () => clockNow,
        tickInterval: const Duration(hours: 1),
        discoveryPumpInterval: const Duration(hours: 1),
        loadSettings: () async => const AppSettings.defaultValues().copyWith(
          scoutWhileRecording: scout,
        ),
        loadDiscoveryState: () async => DiscoveryState(),
        saveDiscoveryState: (_) async {},
      );
      await controller.start();
    }

    /// An answer that carries no value, as a timeout does.
    ObdSignalExchangeMessage timedOut(String signalId) =>
        ObdSignalExchangeMessage(
          signalId: signalId,
          transport: ObdTransportStatusMessage.timeout,
        );

    void answerLatestBatch() {
      for (final step in fakeNative.enqueued.last.$2) {
        controller.deliverOneShotResultForTesting(timedOut(step.signalId));
      }
    }

    List<String> signalIds(int index) => [
      for (final step in fakeNative.enqueued[index].$2) step.signalId,
    ];

    test('each quantity queues its sources as priority one-shots on the '
        "plan's modules, under the signal ids of their plan steps", () async {
      const sources = {
        ReadingQuantity.soc: [
          ('vag29-7B_220319', 'vag29-7B', '220319', '17FE007B'),
          ('vag29-7B_220340', 'vag29-7B', '220340', '17FE007B'),
        ],
        ReadingQuantity.batteryTemp: [
          ('vag29-7B_221e10', 'vag29-7B', '221E10', '17FE007B'),
        ],
        ReadingQuantity.range: [('module6_222ab6', 'module6', '222AB6', '77A')],
        ReadingQuantity.outsideTemp: [
          ('module7_22f446', 'module7', '22F446', '18DAF104'),
        ],
        ReadingQuantity.odometer: [
          ('module8_22f4a6', 'module8', '22F4A6', '18DAF106'),
        ],
        ReadingQuantity.chargePower: [
          ('module6_220311', 'module6', '220311', '77A'),
        ],
        ReadingQuantity.chargePowerMax: [
          ('module6_222ab8', 'module6', '222AB8', '77A'),
          ('vag29-7B_221e10', 'vag29-7B', '221E10', '17FE007B'),
          ('vag29-7B_2206c7', 'vag29-7B', '2206C7', '17FE007B'),
        ],
      };
      await startRecording();
      final plan = fakeNative.lastStartRecordingRequest!.plan;
      final planModuleIds = {
        for (final module in plan.modules) module.moduleId,
      };
      final planCommands = {
        for (final step in plan.steps) step.signalId: step.command,
      };

      for (final MapEntry(key: quantity, value: expected) in sources.entries) {
        final queued = fakeNative.enqueued.length;
        controller.readSourcesOf(quantity);
        await settle();

        expect(
          fakeNative.enqueued,
          hasLength(queued + 1),
          reason: quantity.name,
        );
        final (modules, steps) = fakeNative.enqueued.last;
        expect(modules, isEmpty, reason: quantity.name);
        expect(
          [
            for (final step in steps)
              (step.signalId, step.moduleId, step.command, step.responseHeader),
          ],
          expected,
          reason: quantity.name,
        );
        for (final step in steps) {
          expect(step.priority, isTrue, reason: step.signalId);
          expect(planModuleIds, contains(step.moduleId));
          expect(planCommands[step.signalId], step.command);
        }
        answerLatestBatch();
      }
    });

    test('the inside temperature has no source and queues nothing', () async {
      await startRecording();

      controller.readSourcesOf(ReadingQuantity.insideTemp);
      await settle();

      expect(fakeNative.enqueued, isEmpty);
    });

    test('a source whose read is outstanding is not queued again, the '
        'others of the quantity are', () async {
      await startRecording();

      controller
        ..readSourcesOf(ReadingQuantity.batteryTemp)
        ..readSourcesOf(ReadingQuantity.batteryTemp);
      await settle();
      expect(fakeNative.enqueued, hasLength(1));

      controller.readSourcesOf(ReadingQuantity.chargePowerMax);
      await settle();
      expect(fakeNative.enqueued, hasLength(2));
      expect(signalIds(1), ['module6_222ab8', 'vag29-7B_2206c7']);

      controller.deliverOneShotResultForTesting(timedOut('vag29-7B_221e10'));
      controller.readSourcesOf(ReadingQuantity.batteryTemp);
      await settle();
      expect(fakeNative.enqueued, hasLength(3));
      expect(signalIds(2), ['vag29-7B_221e10']);
    });

    test('an outstanding read is forgotten after 15 s', () async {
      await startRecording();
      controller.readSourcesOf(ReadingQuantity.range);
      await settle();

      clockNow = now.add(const Duration(seconds: 14));
      controller.readSourcesOf(ReadingQuantity.range);
      await settle();
      expect(fakeNative.enqueued, hasLength(1));

      clockNow = now.add(const Duration(seconds: 15));
      controller.readSourcesOf(ReadingQuantity.range);
      await settle();
      expect(fakeNative.enqueued, hasLength(2));
    });

    test('the result of a source read is not handed to discovery, the next '
        'result of that signal is', () async {
      await startRecording(scout: true);
      final passedOn = <ProbeResult>[];
      controller.discoveryExecutorForTesting!.results.listen(passedOn.add);
      controller.readSourcesOf(ReadingQuantity.soc);
      await settle();

      controller
        ..deliverOneShotResultForTesting(timedOut('vag29-7B_220319'))
        ..deliverOneShotResultForTesting(timedOut('vag29-7B_220340'));
      await settle();
      expect(passedOn, isEmpty);

      controller.deliverOneShotResultForTesting(timedOut('vag29-7B_220319'));
      await settle();
      expect(
        [for (final result in passedOn) result.signalId],
        ['vag29-7B_220319'],
      );
    });

    test('a late result is still the source read\'s own', () async {
      await startRecording(scout: true);
      final passedOn = <ProbeResult>[];
      controller.discoveryExecutorForTesting!.results.listen(passedOn.add);
      controller.readSourcesOf(ReadingQuantity.odometer);
      await settle();

      clockNow = now.add(const Duration(minutes: 1));
      controller.deliverOneShotResultForTesting(timedOut('module8_22f4a6'));
      await settle();

      expect(passedOn, isEmpty);
    });

    test('reads the bridge refuses leave nothing outstanding', () async {
      await startRecording(scout: true);
      final passedOn = <ProbeResult>[];
      controller.discoveryExecutorForTesting!.results.listen(passedOn.add);
      fakeNative.enqueueResult = ObdOneShotEnqueueResultMessage.queueFull;
      controller.readSourcesOf(ReadingQuantity.odometer);
      await settle();

      controller.deliverOneShotResultForTesting(timedOut('module8_22f4a6'));
      await settle();
      expect(passedOn, hasLength(1));

      fakeNative.enqueueResult = ObdOneShotEnqueueResultMessage.accepted;
      controller.readSourcesOf(ReadingQuantity.odometer);
      await settle();
      expect(fakeNative.enqueued, hasLength(2));
    });

    test('nothing is queued before a recording runs or after it '
        'stopped', () async {
      controller.readSourcesOf(ReadingQuantity.soc);
      await settle();
      expect(fakeNative.enqueued, isEmpty);

      await startRecording();
      await controller.stop();
      controller
        ..readSourcesOf(ReadingQuantity.soc)
        ..readSourcesOf(ReadingQuantity.tyrePressureFl);
      await settle();

      expect(fakeNative.enqueued, isEmpty);
    });

    test('a read outstanding when the recording stopped does not keep the '
        'next recording from reading the source', () async {
      await startRecording();
      controller.readSourcesOf(ReadingQuantity.range);
      await settle();
      await controller.stop();

      await controller.start();
      controller.readSourcesOf(ReadingQuantity.range);
      await settle();

      expect(fakeNative.enqueued, hasLength(2));
    });

    test('no source is a signal whose results another reader takes', () {
      final sources = {
        for (final signalIds in readingSourceSignalIds.values) ...signalIds,
      };

      expect(sources.intersection({...onDemandSignals.keys}), isEmpty);
      expect(sources.intersection({...tyresCommands.keys}), isEmpty);
      expect(sources, isNot(contains(battery12vSignalId)));
      expect(sources, isNot(contains(finSignalId)));
    });
  });

  group('automatic phases', () {
    final base = DateTime.utc(2026, 1, 1, 12);
    late DateTime clockNow;

    /// A speed reading of [kmh] received [age] before [clockNow]; a null
    /// [age] omits the receive time.
    ObdLiveStateMessage speedState(
      int kmh, {
      Duration? age = Duration.zero,
    }) => ObdLiveStateMessage(
      link: ObdLinkStateMessage(state: ObdLinkStateValueMessage.connected),
      timebaseId: 't1',
      exchanges: [
        ObdSignalExchangeMessage(
          signalId: 'module7_22f40d',
          transport: ObdTransportStatusMessage.ok,
          rawResponseText:
              '18DAF104 04 62 F4 0D ${kmh.toRadixString(16).padLeft(2, '0')}',
          receivedAtEpochMs: age == null
              ? null
              : clockNow.subtract(age).millisecondsSinceEpoch,
        ),
      ],
    );

    /// Moves the clock to [offset] after [base], serves a speed reading of
    /// [kmh] received at that moment and lets one poll run.
    Future<void> readSpeed(
      int kmh, {
      required Duration at,
      Duration? age = Duration.zero,
    }) async {
      clockNow = base.add(at);
      fakeNative.liveStateResult = speedState(kmh, age: age);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    List<MarkerPhase> phases() => [
      for (final marker in controller.markers.markers)
        if (marker is PhaseMarker) marker.phase,
    ];

    /// Moves the clock to [offset] after [base], serves a standing vehicle
    /// whose gateway reports the charging power raw value [raw] (0.1 kW,
    /// offset 500), both received at that moment, and lets one poll run.
    Future<void> readChargePower(int raw, {required Duration at}) async {
      clockNow = base.add(at);
      final standing = speedState(0);
      final rawHex = raw.toRadixString(16).padLeft(4, '0');
      fakeNative.liveStateResult = ObdLiveStateMessage(
        link: standing.link,
        timebaseId: standing.timebaseId,
        exchanges: [
          ...standing.exchanges,
          ObdSignalExchangeMessage(
            signalId: 'module6_220311',
            transport: ObdTransportStatusMessage.ok,
            rawResponseText:
                '77A 05 62 03 11 ${rawHex.substring(0, 2)} '
                '${rawHex.substring(2)}',
            receivedAtEpochMs: clockNow.millisecondsSinceEpoch,
          ),
        ],
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    setUp(() async {
      clockNow = base;
      fakeNative.liveStateResult = speedState(0);
      controller = RecordingController(
        requestRuntimePermissions: (_) async {},
        bridge: ObdBridge(DidscoutPolicy(), nativeApi: fakeNative),
        recordingsDirectory: () async => tempDir,
        sessionIdFactory: () => 'fixed-session-id',
        clock: () => clockNow,
        tickInterval: const Duration(milliseconds: 1),
        loadSettings: () async => const AppSettings.defaultValues().copyWith(
          scoutWhileRecording: false,
        ),
      );
      await controller.start();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });

    tearDown(() async {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await controller.stop();
    });

    test('a speed above zero starts the drive phase once', () async {
      await readSpeed(30, at: const Duration(seconds: 10));
      await readSpeed(35, at: const Duration(seconds: 20));

      expect(phases(), [MarkerPhase.drive]);
    });

    test('standing for 60 s adds stand, standing for less does not', () async {
      await readSpeed(30, at: const Duration(seconds: 1));
      await readSpeed(0, at: const Duration(seconds: 10));
      await readSpeed(0, at: const Duration(seconds: 40));
      await readSpeed(0, at: const Duration(seconds: 69));
      expect(phases(), [MarkerPhase.drive]);

      await readSpeed(0, at: const Duration(seconds: 70));
      expect(phases(), [MarkerPhase.drive, MarkerPhase.stand]);

      await readSpeed(0, at: const Duration(seconds: 100));
      expect(phases(), [MarkerPhase.drive, MarkerPhase.stand]);
    });

    test('a short stop is restarted by moving', () async {
      await readSpeed(0, at: const Duration(seconds: 10));
      await readSpeed(0, at: const Duration(seconds: 40));
      await readSpeed(5, at: const Duration(seconds: 50));
      await readSpeed(0, at: const Duration(seconds: 60));
      await readSpeed(0, at: const Duration(seconds: 100));

      expect(phases(), [MarkerPhase.drive]);
    });

    test('stand never replaces a manual park or charge', () async {
      controller.addPhase(MarkerPhase.park);
      await readSpeed(0, at: const Duration(seconds: 10));
      await readSpeed(0, at: const Duration(seconds: 80));
      expect(phases(), [MarkerPhase.park]);

      controller.addPhase(MarkerPhase.charge);
      await readSpeed(0, at: const Duration(seconds: 160));
      expect(phases(), [MarkerPhase.park, MarkerPhase.charge]);
    });

    test('charging power starts the charge phase and its end stand', () async {
      await readChargePower(8000, at: const Duration(seconds: 10));
      expect(phases(), isEmpty);

      await readChargePower(8000, at: const Duration(seconds: 20));
      expect(phases(), [MarkerPhase.charge]);

      await readChargePower(510, at: const Duration(seconds: 30));
      await readChargePower(8000, at: const Duration(seconds: 40));
      await readChargePower(510, at: const Duration(seconds: 50));
      expect(phases(), [MarkerPhase.charge]);

      await readChargePower(510, at: const Duration(seconds: 60));
      expect(phases(), [MarkerPhase.charge, MarkerPhase.stand]);
    });

    test('driving off ends a manual park', () async {
      controller.addPhase(MarkerPhase.park);
      await readSpeed(12, at: const Duration(seconds: 10));

      expect(phases(), [MarkerPhase.park, MarkerPhase.drive]);
    });

    test(
      'a stale or undated speed adds no marker and resets standing',
      () async {
        await readSpeed(0, at: const Duration(seconds: 10));
        await readSpeed(
          20,
          at: const Duration(seconds: 70),
          age: const Duration(seconds: 51),
        );
        await readSpeed(20, at: const Duration(seconds: 80), age: null);
        expect(phases(), isEmpty);

        await readSpeed(0, at: const Duration(seconds: 90));
        await readSpeed(0, at: const Duration(seconds: 120));
        expect(phases(), isEmpty);
      },
    );
  });

  group('connection status', () {
    test('connected link while recording reports connected', () async {
      fakeNative.liveStateResult = _liveStateWithLink(
        ObdLinkStateValueMessage.connected,
      );
      fakeNative.recordingStateResult = ObdRecordingStateMessage(
        state: ObdRecordingStateValueMessage.recording,
        lastFlushedSequence: 0,
        bufferBytes: 0,
        gapCount: 0,
        resumedAfterRestart: false,
        oneShotQueueDepth: 0,
      );
      controller = RecordingController(
        requestRuntimePermissions: (_) async {},
        bridge: ObdBridge(DidscoutPolicy(), nativeApi: fakeNative),
        recordingsDirectory: () async => tempDir,
        sessionIdFactory: () => 'fixed-session-id',
        tickInterval: const Duration(milliseconds: 1),
      );

      await controller.start();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(controller.connectionStatus, isNotNull);
      expect(
        controller.connectionStatus!.state,
        RecordingConnectionState.connected,
      );

      await controller.stop();
    });

    test('a lost link while recording reports reconnecting, with an '
        'increasing attempt count', () async {
      fakeNative.liveStateResult = _liveStateWithLink(
        ObdLinkStateValueMessage.disconnected,
      );
      fakeNative.recordingStateResult = ObdRecordingStateMessage(
        state: ObdRecordingStateValueMessage.recording,
        lastFlushedSequence: 0,
        bufferBytes: 0,
        gapCount: 1,
        resumedAfterRestart: false,
        oneShotQueueDepth: 0,
      );
      controller = RecordingController(
        requestRuntimePermissions: (_) async {},
        bridge: ObdBridge(DidscoutPolicy(), nativeApi: fakeNative),
        recordingsDirectory: () async => tempDir,
        sessionIdFactory: () => 'fixed-session-id',
        tickInterval: const Duration(milliseconds: 1),
      );

      await controller.start();
      await Future<void>.delayed(const Duration(milliseconds: 30));

      final status = controller.connectionStatus!;
      expect(status.state, RecordingConnectionState.reconnecting);
      expect(status.reconnectingSince, isNotNull);
      expect(status.reconnectAttempt, greaterThan(1));

      await controller.stop();
    });
  });

  group('recording ended by native', () {
    test('switches out of recording immediately, with a banner, and keeps the '
        'buffer shareable', () async {
      fakeNative.liveStateResult = _liveStateWithLink(
        ObdLinkStateValueMessage.connected,
      );
      fakeNative.recordingStateResult = ObdRecordingStateMessage(
        state: ObdRecordingStateValueMessage.interrupted,
        lastFlushedSequence: 12,
        bufferBytes: 1000,
        gapCount: 3,
        writeError: 'reconnect attempts exhausted',
        resumedAfterRestart: false,
        oneShotQueueDepth: 0,
      );
      controller = RecordingController(
        requestRuntimePermissions: (_) async {},
        bridge: ObdBridge(DidscoutPolicy(), nativeApi: fakeNative),
        recordingsDirectory: () async => tempDir,
        sessionIdFactory: () => 'fixed-session-id',
        tickInterval: const Duration(milliseconds: 1),
      );

      await controller.start();
      await waitFor(() => controller.phase == RecordingPhase.finished);

      // The start's own look for a running recording, then the first poll.
      expect(fakeNative.recordingStateCallCount, 2);
      expect(controller.canStart, isTrue);
      expect(controller.canShare, isTrue);
      expect(controller.nativeStopBanner, isNotNull);
      expect(
        controller.nativeStopBanner,
        contains('reconnect attempts exhausted'),
      );
      expect(
        controller.connectionStatus!.state,
        RecordingConnectionState.stopped,
      );
    });

    test('readings entered after native stopped the recording are flagged '
        'recording_active: false', () async {
      fakeNative.liveStateResult = _liveStateWithLink(
        ObdLinkStateValueMessage.connected,
      );
      fakeNative.recordingStateResult = ObdRecordingStateMessage(
        state: ObdRecordingStateValueMessage.interrupted,
        lastFlushedSequence: 0,
        bufferBytes: 0,
        gapCount: 1,
        writeError: 'reconnect attempts exhausted',
        resumedAfterRestart: false,
        oneShotQueueDepth: 0,
      );
      controller = RecordingController(
        requestRuntimePermissions: (_) async {},
        bridge: ObdBridge(DidscoutPolicy(), nativeApi: fakeNative),
        recordingsDirectory: () async => tempDir,
        sessionIdFactory: () => 'fixed-session-id',
        tickInterval: const Duration(milliseconds: 1),
      );

      await controller.start();
      await waitFor(() => controller.phase == RecordingPhase.finished);

      controller.addNote('typed after the fact');
      Map<String, dynamic>? noteLine;
      await waitFor(() {
        noteLine = File(controller.markersFilePath!)
            .readAsLinesSync()
            .map(jsonDecode)
            .whereType<Map<String, dynamic>>()
            .where((m) => m['type'] == 'note')
            .firstOrNull;
        return noteLine != null;
      });
      expect(noteLine!['recording_active'], isFalse);
    });

    test(
      'also disconnects the BLE link, same as an owner-initiated stop',
      () async {
        fakeNative.liveStateResult = _liveStateWithLink(
          ObdLinkStateValueMessage.connected,
        );
        fakeNative.recordingStateResult = ObdRecordingStateMessage(
          state: ObdRecordingStateValueMessage.interrupted,
          lastFlushedSequence: 0,
          bufferBytes: 0,
          gapCount: 1,
          writeError: 'reconnect attempts exhausted',
          resumedAfterRestart: false,
          oneShotQueueDepth: 0,
        );
        controller = RecordingController(
          requestRuntimePermissions: (_) async {},
          bridge: ObdBridge(DidscoutPolicy(), nativeApi: fakeNative),
          recordingsDirectory: () async => tempDir,
          sessionIdFactory: () => 'fixed-session-id',
          tickInterval: const Duration(milliseconds: 1),
        );

        await controller.start();
        await waitFor(() => controller.phase == RecordingPhase.finished);

        expect(fakeNative.disconnectCallCount, 1);
      },
    );
  });

  group('settings applied at start', () {
    const customSettings = AppSettings(
      readTimeoutMs: 7000,
      reconnectBackoffMinS: 5,
      reconnectBackoffMaxS: 90,
      neverGiveUpReconnecting: false,
      reconnectAttempts: 7,
      stopAfterNoVehicleDataMinutes: 10,
      maxReadsPerSecond: 7,
      surveyIntervalMinutes: 8,
      chargeReminderIntervalMinutes: 2,
      autoStartOnPower: false,
      recordOnlyWhilePoweredOn: false,
      scoutWhileRecording: false,
      scoutWhileDriving: false,
      recordingMode: RecordingMode.scoutAndRecordKnown,
      keepSamplingFoundDids: true,
      speedPollIntervalS: 20,
      discoveryBatchSize: 32,
    );

    RecordingController controllerWithSettings(AppSettings settings) =>
        RecordingController(
          requestRuntimePermissions: (permissions) async =>
              requestedPermissions.add(permissions),
          bridge: ObdBridge(DidscoutPolicy(), nativeApi: fakeNative),
          recordingsDirectory: () async => tempDir,
          sessionIdFactory: () => 'fixed-session-id',
          loadSettings: () async => settings,
        );

    test('applies the loaded settings to the plan limits', () async {
      controller = controllerWithSettings(customSettings);

      await controller.start();

      final limits = fakeNative.lastStartRecordingRequest!.plan.limits;
      expect(limits.adapterStepDeadlineMs, 7000);
      expect(limits.vehicleReadDeadlineMs, 7000);
      expect(limits.reconnectBackoffMinMs, 5000);
      expect(limits.reconnectBackoffMaxMs, 90000);
      expect(limits.maxReconnectAttemptsPerGap, 7);
      expect(limits.idleVehicleStopAfterMs, 10 * 60000);
      expect(limits.maxReadsPerSecond, 7);
      final speedStep = fakeNative.lastStartRecordingRequest!.plan.steps
          .firstWhere((s) => s.signalId == 'module7_22f40d');
      expect(speedStep.intervalMs, 20000);
    });

    test(
      'applies the loaded discovery batch size to the discovery engine',
      () async {
        controller = controllerWithSettings(
          customSettings.copyWith(scoutWhileRecording: true),
        );

        await controller.start();

        expect(controller.discoveryEngineForTesting!.batchSize, 32);
        expect(controller.discoveryEngineForTesting!.minQueueDepth, 64);
        expect(controller.discoveryEngineForTesting!.maxQueueDepth, 256);
      },
    );

    test('overrides only the DID steps generated at the survey interval, '
        'leaving watch/once DIDs at their generated interval', () async {
      controller = controllerWithSettings(customSettings);

      await controller.start();

      final steps = fakeNative.lastStartRecordingRequest!.plan.steps;
      // gateway/F189 is generated at 600000ms (a "once" DID) and must stay
      // untouched by the survey-interval setting.
      final onceStep = steps.firstWhere((s) => s.signalId == 'module6_22f189');
      expect(onceStep.intervalMs, 600000);
      // gateway/2A04 is generated at the survey default (180000ms) and
      // must take the configured 8-minute interval instead.
      final surveyStep = steps.firstWhere(
        (s) => s.signalId == 'module6_222a04',
      );
      expect(surveyStep.intervalMs, customSettings.surveyIntervalMs);
      expect(surveyStep.intervalMs, 8 * 60000);
    });

    test('an unavailable settings store falls back to defaults instead of '
        'failing the start', () async {
      controller = RecordingController(
        requestRuntimePermissions: (_) async {},
        bridge: ObdBridge(DidscoutPolicy(), nativeApi: fakeNative),
        recordingsDirectory: () async => tempDir,
        sessionIdFactory: () => 'fixed-session-id',
        loadSettings: () async => throw StateError('store unavailable'),
      );

      await controller.start();

      expect(controller.phase, RecordingPhase.recording);
      final limits = fakeNative.lastStartRecordingRequest!.plan.limits;
      expect(limits.maxReconnectAttemptsPerGap, 100000);
    });
  });

  test('buildPlanForTesting honors an explicit settings override', () {
    final plan = RecordingController.buildPlanForTesting(
      settings: const AppSettings.defaultValues().copyWith(
        maxReadsPerSecond: 8,
        surveyIntervalMinutes: 7,
        recordingMode: RecordingMode.scoutAndRecordKnown,
      ),
    );

    expect(plan.limits.maxReadsPerSecond, 8);
    final surveyStep = plan.steps.firstWhere(
      (s) => s.signalId == 'module6_222a04',
    );
    expect(surveyStep.intervalMs, 7 * 60000);
    // Sanity check the fixture DID used above is really generated at the
    // survey default, matching vag_ppe_plan_data.dart.
    final gateway = vagPpeModules.firstWhere((m) => m.id == 'gateway');
    final spec = gateway.dids.firstWhere((d) => d.did == '2A04');
    expect(spec.intervalMs, 180000);
  });

  test("the BMS module's read deadline stays ahead of the plan default, "
      'scaling with it', () {
    final plan = RecordingController.buildPlanForTesting(
      settings: const AppSettings.defaultValues().copyWith(readTimeoutMs: 9000),
    );

    final bms = plan.modules.firstWhere((m) => m.moduleId == 'vag29-7B');
    expect(bms.readDeadlineMs, greaterThan(plan.limits.vehicleReadDeadlineMs));
    expect(bms.readDeadlineMs, 9000 + 10000);
  });
}
