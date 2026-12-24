import 'package:didscout_app/bridge/bridge_read_executor.dart';
import 'package:didscout_app/bridge/didscout_policy.dart';
import 'package:didscout_app/bridge/src/gated_groups.dart';
import 'package:didscout_app/discovery/discovery_engine.dart';
import 'package:didscout_app/discovery/discovery_state.dart';
import 'package:didscout_app/discovery/probe.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:obdbridge/obdbridge.dart';
// `NativeObdApi` is deliberately not re-exported from `obdbridge.dart` --
// this test needs it anyway, to build a fake in place of the real native
// channel (same pattern as `recording_controller_test.dart`).
import 'package:obdbridge/src/obdbridge_api.g.dart' show NativeObdApi;

import '../discovery/fake_executor.dart';

class _FakeNativeObdApi extends NativeObdApi {
  List<ObdModuleMessage>? lastModules;
  List<ObdStepMessage>? lastSteps;
  ObdOneShotEnqueueResultMessage enqueueResult =
      ObdOneShotEnqueueResultMessage.accepted;

  @override
  Future<ObdOneShotEnqueueResultMessage> enqueueOneShot(
    List<ObdModuleMessage> modules,
    List<ObdStepMessage> steps,
  ) async {
    lastModules = modules;
    lastSteps = steps;
    return enqueueResult;
  }
}

ObdSignalExchangeMessage _exchange({
  required String signalId,
  ObdTransportStatusMessage transport = ObdTransportStatusMessage.ok,
  String? rawResponseText,
}) => ObdSignalExchangeMessage(
  signalId: signalId,
  transport: transport,
  rawResponseText: rawResponseText,
);

void main() {
  late _FakeNativeObdApi fakeNative;
  late BridgeReadExecutor executor;

  setUp(() {
    learnedChassisRequestHeaders.clear();
    fakeNative = _FakeNativeObdApi();
    executor = BridgeReadExecutor(
      ObdBridge(DidscoutPolicy(), nativeApi: fakeNative),
    );
  });

  tearDown(() {
    executor.dispose();
    learnedChassisRequestHeaders.clear();
  });

  group('submit', () {
    test('compiles a known-responder module with flow control', () async {
      await executor.submit(
        [
          ProbeModule(
            id: 'ecu1',
            requestHeader: '710',
            responseHeader: '77A',
            protocol: 6,
          ),
        ],
        [ProbeStep(signalId: 'ecu1_22f189', command: '22F189')],
      );

      final module = fakeNative.lastModules!.single;
      expect(module.moduleId, 'ecu1');
      expect(module.setup, [
        'ATSP6',
        'ATSH710',
        'ATCRA77A',
        'ATFCSH710',
        'ATFCSD300000',
        'ATFCSM1',
      ]);
      final step = fakeNative.lastSteps!.single;
      expect(step.moduleId, 'ecu1');
      expect(step.command, '22F189');
      expect(executor.queueDepth, 1);
    });

    test(
      'compiles a sweep module (no known responder) with a receive filter, no flow control',
      () async {
        await executor.submit(
          [
            ProbeModule(
              id: 'ecu11-700',
              requestHeader: '700',
              protocol: 6,
              receiveFilter: '700',
              receiveMask: '700',
            ),
          ],
          [ProbeStep(signalId: 'ecu11-700_22f189', command: '22F189')],
        );

        final module = fakeNative.lastModules!.single;
        expect(module.setup, ['ATSP6', 'ATSH700', 'ATCF700', 'ATCM700']);
      },
    );

    test('a module of the chassis group and one that shuts it reach the '
        'bridge with their roles, any other module without one', () async {
      await executor.submit(
        [
          ProbeModule(
            id: 'ecu1',
            requestHeader: '70B',
            responseHeader: '775',
            protocol: 6,
          ),
          ProbeModule(
            id: 'ecu2',
            requestHeader: '18DA06F1',
            responseHeader: '18DAF106',
            protocol: 7,
          ),
          ProbeModule(
            id: 'ecu3',
            requestHeader: '710',
            responseHeader: '77A',
            protocol: 6,
          ),
          ProbeModule(
            id: 'ecu11-713',
            requestHeader: '713',
            protocol: 6,
            receiveFilter: '700',
            receiveMask: '700',
          ),
        ],
        [
          ProbeStep(signalId: 'ecu1_22f189', command: '22F189'),
          ProbeStep(signalId: 'ecu2_22f189', command: '22F189'),
          ProbeStep(signalId: 'ecu3_22f189', command: '22F189'),
          ProbeStep(signalId: 'ecu11-713_22f189', command: '22F189'),
        ],
      );

      final modules = {for (final m in fakeNative.lastModules!) m.moduleId: m};
      expect(modules['ecu1']!.gatedGroupId, 'chassis');
      expect(modules['ecu1']!.shutsGatedGroupIds, isNull);
      expect(modules['ecu2']!.gatedGroupId, isNull);
      expect(modules['ecu2']!.shutsGatedGroupIds, ['chassis']);
      expect(modules['ecu3']!.gatedGroupId, isNull);
      expect(modules['ecu3']!.shutsGatedGroupIds, isNull);
      expect(modules['ecu11-713']!.gatedGroupId, 'chassis');
    });

    test('a module that names its gated group reaches the bridge in that '
        'group, whatever its request header', () async {
      await executor.submit(
        [
          ProbeModule(
            id: 'ecu11-7A1',
            requestHeader: '7A1',
            protocol: 6,
            receiveFilter: '700',
            receiveMask: '700',
            gatedGroupId: 'chassis',
          ),
          ProbeModule(
            id: 'ecus11-7A1',
            requestHeader: '7A1',
            responseHeader: '7A9',
            protocol: 6,
            gatedGroupId: 'chassis',
          ),
          ProbeModule(
            id: 'ecu11-7A2',
            requestHeader: '7A2',
            protocol: 6,
            receiveFilter: '700',
            receiveMask: '700',
          ),
        ],
        [
          ProbeStep(signalId: 'ecu11-7A1_22f189', command: '22F189'),
          ProbeStep(signalId: 'ecus11-7A1_22f187', command: '22F187'),
          ProbeStep(signalId: 'ecu11-7A2_22f189', command: '22F189'),
        ],
      );

      final modules = {for (final m in fakeNative.lastModules!) m.moduleId: m};
      for (final id in ['ecu11-7A1', 'ecus11-7A1']) {
        expect(modules[id]!.gatedGroupId, 'chassis', reason: id);
        expect(modules[id]!.shutsGatedGroupIds, isNull, reason: id);
      }
      expect(modules['ecu11-7A1']!.setup, [
        'ATSP6',
        'ATSH7A1',
        'ATCF700',
        'ATCM700',
      ]);
      expect(modules['ecu11-7A2']!.gatedGroupId, isNull);
    });

    test('a module addressing an ECU learned to be a chassis ECU reaches the '
        'bridge in the group', () async {
      learnedChassisRequestHeaders.add('7A1');

      await executor.submit(
        [
          ProbeModule(
            id: 'ecus11-7A1',
            requestHeader: '7A1',
            responseHeader: '7A9',
            protocol: 6,
          ),
          ProbeModule(
            id: 'ecus11-7A2',
            requestHeader: '7A2',
            responseHeader: '7AA',
            protocol: 6,
          ),
        ],
        [
          ProbeStep(signalId: 'ecus11-7A1_22f189', command: '22F189'),
          ProbeStep(signalId: 'ecus11-7A2_22f189', command: '22F189'),
        ],
      );

      final modules = {for (final m in fakeNative.lastModules!) m.moduleId: m};
      expect(modules['ecus11-7A1']!.gatedGroupId, 'chassis');
      expect(modules['ecus11-7A2']!.gatedGroupId, isNull);
    });

    test('a batch rejected by native throws, queueDepth stays 0', () async {
      fakeNative.enqueueResult = ObdOneShotEnqueueResultMessage.queueFull;
      await expectLater(
        executor.submit(
          [
            ProbeModule(
              id: 'ecu1',
              requestHeader: '710',
              responseHeader: '77A',
              protocol: 6,
            ),
          ],
          [ProbeStep(signalId: 'ecu1_22f189', command: '22F189')],
        ),
        throwsA(isA<BridgeReadExecutorException>()),
      );
      expect(executor.queueDepth, 0);
    });

    test('an empty step list is a no-op', () async {
      await executor.submit([], []);
      expect(fakeNative.lastModules, isNull);
    });

    test('reports an accepted batch\'s modules to onAccepted', () async {
      final accepted = <List<ProbeModule>>[];
      final reporting = BridgeReadExecutor(
        ObdBridge(DidscoutPolicy(), nativeApi: fakeNative),
        onAccepted: accepted.add,
      );
      addTearDown(reporting.dispose);
      final modules = [
        ProbeModule(
          id: 'ecu1',
          requestHeader: '710',
          responseHeader: '77A',
          protocol: 6,
        ),
      ];

      await reporting.submit(modules, [
        ProbeStep(signalId: 'ecu1_22f189', command: '22F189'),
      ]);
      await reporting.submit(modules, []);
      fakeNative.enqueueResult = ObdOneShotEnqueueResultMessage.queueFull;
      await expectLater(
        reporting.submit(modules, [
          ProbeStep(signalId: 'ecu1_22f189', command: '22F189'),
        ]),
        throwsA(isA<BridgeReadExecutorException>()),
      );

      expect(accepted, [modules]);
    });

    test('exposes the rejection reason the discovery engine acts on', () async {
      fakeNative.enqueueResult =
          ObdOneShotEnqueueResultMessage.noActiveRecording;
      try {
        await executor.submit(
          [
            ProbeModule(
              id: 'ecu1',
              requestHeader: '710',
              responseHeader: '77A',
              protocol: 6,
            ),
          ],
          [ProbeStep(signalId: 'ecu1_22f189', command: '22F189')],
        );
        fail('expected a rejection');
      } on BridgeReadExecutorException catch (e) {
        expect(e.reason, SubmitRejectionReason.noActiveRecording);
      }
    });
  });

  test(
    'every command the VW/Audi 29-bit inventory emits passes the policy',
    () async {
      final recorder = FakeExecutor();
      final engine = DiscoveryEngine(
        executor: recorder,
        state: DiscoveryState(),
        onHit: (_, _, _) {},
      );
      recorder.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: moduleIdOf(step.signalId) == 'vag29-7B'
            ? const ProbeOk()
            : const ProbeNoData(),
        at: DateTime.utc(2026, 10, 28),
      );
      await engine.runVag29Inventory();
      engine.dispose();

      await executor.submit(recorder.submittedModules, recorder.submittedSteps);

      final filter = GuardedCommandFilter(DidscoutPolicy());
      final commands = {
        for (final module in fakeNative.lastModules!) ...module.setup,
        for (final step in fakeNative.lastSteps!) step.command,
      };
      expect(commands.where((c) => filter.check(c) is! GuardAllowed), isEmpty);
      expect(commands, containsAll(['22F187', '22F189', '22F191', '22F197']));
      expect(
        fakeNative.lastModules!
            .lastWhere((m) => m.moduleId == 'vag29-7B')
            .setup,
        [
          'ATSP7',
          'ATSH17FC007B',
          'ATCRA17FE007B',
          'ATFCSH17FC007B',
          'ATFCSD300000',
          'ATFCSM1',
        ],
      );
      expect(fakeNative.lastModules, hasLength(256 + 4));
    },
  );

  group('deliverOneShotResult', () {
    test(
      'a positive reply decodes into ProbeOk with its payload and header',
      () async {
        final results = <ProbeResult>[];
        executor.results.listen(results.add);
        await executor.submit(
          [
            ProbeModule(
              id: 'ecu1',
              requestHeader: '710',
              responseHeader: '77A',
              protocol: 6,
            ),
          ],
          [ProbeStep(signalId: 'ecu1_22f189', command: '22F189')],
        );

        executor.deliverOneShotResult(
          _exchange(
            signalId: 'ecu1_22f189',
            rawResponseText: '77A 04 62F189 01',
          ),
        );
        await Future<void>.delayed(Duration.zero);

        expect(results.single.status, isA<ProbeOk>());
        expect(results.single.payload, [0x01]);
        expect(results.single.responderHeader, '77A');
        expect(executor.queueDepth, 0);
      },
    );

    test(
      'a multi-DID positive reply keeps every byte after the response SID',
      () async {
        final results = <ProbeResult>[];
        executor.results.listen(results.add);

        executor.deliverOneShotResult(
          _exchange(
            signalId: 'ecu1_22f18902a10311',
            rawResponseText: '77A 10 08 62 F1 89 01 03 11\n77A 21 AB CD',
          ),
        );
        await Future<void>.delayed(Duration.zero);

        expect(results.single.status, isA<ProbeOk>());
        expect(results.single.payload, [
          0xF1,
          0x89,
          0x01,
          0x03,
          0x11,
          0xAB,
          0xCD,
        ]);
        expect(results.single.responderHeader, '77A');
      },
    );

    test(
      'a multi-DID positive reply may start with any requested DID',
      () async {
        final results = <ProbeResult>[];
        executor.results.listen(results.add);

        executor.deliverOneShotResult(
          _exchange(
            signalId: 'ecu1_22f18902a10311',
            rawResponseText: '77A 04 62 03 11 2A',
          ),
        );
        await Future<void>.delayed(Duration.zero);

        expect(results.single.status, isA<ProbeOk>());
        expect(results.single.payload, [0x03, 0x11, 0x2A]);
      },
    );

    test(
      'a multi-DID reply not starting with a requested DID is no positive reply',
      () async {
        final results = <ProbeResult>[];
        executor.results.listen(results.add);

        executor.deliverOneShotResult(
          _exchange(
            signalId: 'ecu1_22f18902a10311',
            rawResponseText: '77A 04 62 F1 97 2A',
          ),
        );
        await Future<void>.delayed(Duration.zero);

        expect(results.single.status, isA<ProbeNoData>());
      },
    );

    test('a multi-DID negative reply decodes into ProbeNrc', () async {
      final results = <ProbeResult>[];
      executor.results.listen(results.add);

      executor.deliverOneShotResult(
        _exchange(
          signalId: 'ecu1_22f18902a10311',
          rawResponseText: '77A 03 7F22 13',
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect((results.single.status as ProbeNrc).code, 0x13);
    });

    test('a fault memory reply decodes with the ECU\'s own availability '
        'mask, whatever it is', () async {
      final results = <ProbeResult>[];
      executor.results.listen(results.add);

      executor.deliverOneShotResult(
        _exchange(
          signalId: 'ecu1_1902ff',
          rawResponseText: '77A 07 59 02 2F 01 23 45 28',
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(results.single.status, isA<ProbeOk>());
      expect(results.single.payload, [0x2F, 0x01, 0x23, 0x45, 0x28]);
    });

    test('a single-DID reply still has to echo the requested DID', () async {
      final results = <ProbeResult>[];
      executor.results.listen(results.add);

      executor.deliverOneShotResult(
        _exchange(signalId: 'ecu1_22f189', rawResponseText: '77A 04 62F197 01'),
      );
      await Future<void>.delayed(Duration.zero);

      expect(results.single.status, isA<ProbeNoData>());
    });

    test('a negative reply decodes into ProbeNrc with its code', () async {
      final results = <ProbeResult>[];
      executor.results.listen(results.add);

      executor.deliverOneShotResult(
        _exchange(signalId: 'ecu1_22f189', rawResponseText: '77A 03 7F22 31'),
      );
      await Future<void>.delayed(Duration.zero);

      final status = results.single.status;
      expect(status, isA<ProbeNrc>());
      expect((status as ProbeNrc).code, 0x31);
    });

    test('"NO DATA" decodes into ProbeNoData', () async {
      final results = <ProbeResult>[];
      executor.results.listen(results.add);

      executor.deliverOneShotResult(
        _exchange(signalId: 'ecu1_22f189', rawResponseText: 'NO DATA'),
      );
      await Future<void>.delayed(Duration.zero);

      expect(results.single.status, isA<ProbeNoData>());
    });

    test('a transport timeout decodes into ProbeTimeout', () async {
      final results = <ProbeResult>[];
      executor.results.listen(results.add);

      executor.deliverOneShotResult(
        _exchange(
          signalId: 'ecu1_22f189',
          transport: ObdTransportStatusMessage.timeout,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(results.single.status, isA<ProbeTimeout>());
    });

    test('an overflowing reply decodes into ProbeOverflow', () async {
      final results = <ProbeResult>[];
      executor.results.listen(results.add);

      executor.deliverOneShotResult(
        _exchange(
          signalId: 'ecu1_22019d',
          transport: ObdTransportStatusMessage.overflow,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(results.single.status, isA<ProbeOverflow>());
    });

    test('a cancelled transport decodes into ProbeCancelled', () async {
      final results = <ProbeResult>[];
      executor.results.listen(results.add);

      executor.deliverOneShotResult(
        _exchange(
          signalId: 'ecu1_22f189',
          transport: ObdTransportStatusMessage.cancelled,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(results.single.status, isA<ProbeCancelled>());
    });

    test(
      'any other non-ok transport decodes into ProbeTransportError',
      () async {
        final results = <ProbeResult>[];
        executor.results.listen(results.add);

        executor.deliverOneShotResult(
          _exchange(
            signalId: 'ecu1_22f189',
            transport: ObdTransportStatusMessage.disconnected,
          ),
        );
        await Future<void>.delayed(Duration.zero);

        expect(results.single.status, isA<ProbeTransportError>());
      },
    );

    test(
      'unrecognisable framing falls back to ProbeNoData, not a crash',
      () async {
        final results = <ProbeResult>[];
        executor.results.listen(results.add);

        executor.deliverOneShotResult(
          _exchange(signalId: 'ecu1_22f189', rawResponseText: 'garbage!!'),
        );
        await Future<void>.delayed(Duration.zero);

        expect(results.single.status, isA<ProbeNoData>());
      },
    );
  });

  test(
    'applyRecordingState overrides the locally tracked queue depth',
    () async {
      await executor.submit(
        [
          ProbeModule(
            id: 'ecu1',
            requestHeader: '710',
            responseHeader: '77A',
            protocol: 6,
          ),
        ],
        [ProbeStep(signalId: 'ecu1_22f189', command: '22F189')],
      );
      expect(executor.queueDepth, 1);
      executor.applyRecordingState(42);
      expect(executor.queueDepth, 42);
    },
  );
}
