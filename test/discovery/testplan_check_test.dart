import 'dart:async';

import 'package:didscout_app/bridge/didscout_policy.dart';
import 'package:didscout_app/discovery/did_order.dart';
import 'package:didscout_app/discovery/probe.dart';
import 'package:didscout_app/discovery/testplan_check.dart';
import 'package:didscout_app/session/session_markers.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_executor.dart';

void main() {
  final now = DateTime.utc(2026, 10, 28, 12, 0);

  group('testplan probe catalogue', () {
    final policy = DidscoutPolicy();

    test('reads no VIN or serial-number DID', () {
      for (final probe in testplanProbes()) {
        final did = probe.did;
        if (did == null) continue;
        expect(vinDids, isNot(contains(did)), reason: probe.signalId);
        expect(did, isNot(serialNumberDid), reason: probe.signalId);
      }
    });

    test('every command is mode 01, UDS ReadDataByIdentifier or the one '
        'fault-memory read', () {
      for (final probe in testplanProbes()) {
        expect(
          probe.command.startsWith('01') ||
              probe.command.startsWith('22') ||
              probe.command == '1902FF',
          isTrue,
          reason: probe.signalId,
        );
      }
    });

    test('never addresses the tyre ECU', () {
      for (final probe in testplanProbes()) {
        expect(probe.requestHeader, isNot('70B'), reason: probe.signalId);
      }
    });

    test('reads every fault memory exactly once, on a distinct header', () {
      final faultMemory = [
        for (final probe in testplanProbes())
          if (probe.group == TestplanGroup.faultMemory) probe,
      ];
      expect(faultMemory, isNotEmpty);
      expect(faultMemory.map((probe) => probe.command).toSet(), {'1902FF'});
      final headers = faultMemory.map((probe) => probe.requestHeader).toList();
      expect(headers.toSet(), hasLength(headers.length));
      expect(headers, containsAll(['710', '17FC007B', '18DA04F1']));
    });

    test('every probe and its module setup passes DidscoutPolicy', () {
      for (final probe in testplanProbes()) {
        expect(policy.allows(probe.command), isTrue, reason: probe.signalId);
        expect(
          policy.allows(probe.protocol == 6 ? 'ATSP6' : 'ATSP7'),
          isTrue,
          reason: probe.signalId,
        );
        expect(
          policy.allows('ATSH${probe.requestHeader}'),
          isTrue,
          reason: probe.signalId,
        );
        if (probe.responseHeader case final responseHeader?) {
          expect(
            policy.allows('ATCRA$responseHeader'),
            isTrue,
            reason: probe.signalId,
          );
          expect(
            policy.allows('ATFCSH${probe.requestHeader}'),
            isTrue,
            reason: probe.signalId,
          );
        }
        if (probe.receiveFilter case final receiveFilter?) {
          expect(
            policy.allows('ATCF$receiveFilter'),
            isTrue,
            reason: probe.signalId,
          );
        }
        if (probe.receiveMask case final receiveMask?) {
          expect(
            policy.allows('ATCM$receiveMask'),
            isTrue,
            reason: probe.signalId,
          );
        }
      }
    });

    test(
      'every signal id round-trips through moduleIdOf/commandOf and is unique',
      () {
        final ids = <String>[];
        for (final probe in testplanProbes()) {
          expect(probe.moduleId.contains('_'), isFalse, reason: probe.moduleId);
          expect(moduleIdOf(probe.signalId), probe.moduleId);
          expect(commandOf(probe.signalId), probe.command);
          ids.add(probe.signalId);
        }
        expect(ids.toSet(), hasLength(ids.length));
      },
    );
  });

  group('TestplanCheck', () {
    TestplanProbe probe(String command, {bool countsTowardSurvey = false}) =>
        TestplanProbe(
          group: TestplanGroup.hypotheses,
          moduleId: 'tp',
          requestHeader: '710',
          responseHeader: '77A',
          protocol: 6,
          command: command,
          description: 'test probe',
          countsTowardSurvey: countsTowardSurvey,
        );

    test('runs once per phase, and a cancelled/missing probe is retried on '
        'the next run', () async {
      final executor = FakeExecutor();
      final probeA = probe('222AF7');
      final probeB = probe('222AB2');
      executor.droppedSignalIds.add(probeB.signalId);
      final check = TestplanCheck(
        executor: executor,
        probes: [probeA, probeB],
        delay: (_) => Future<void>.delayed(Duration.zero),
      );

      await check.runForPhase(MarkerPhase.drive);
      expect(
        executor.submittedSteps.where((s) => s.signalId == probeA.signalId),
        hasLength(1),
      );
      expect(
        executor.submittedSteps.where((s) => s.signalId == probeB.signalId),
        hasLength(1),
      );
      expect(check.states[probeA.signalId]!.answered, isTrue);
      expect(check.states[probeB.signalId]!.answered, isFalse);

      // Same phase again -- a no-op even though B is still missing.
      await check.runForPhase(MarkerPhase.drive);
      expect(
        executor.submittedSteps.where((s) => s.signalId == probeB.signalId),
        hasLength(1),
      );

      // A new phase retries B (still missing) but not A (already
      // answered).
      await check.runForPhase(MarkerPhase.charge);
      expect(
        executor.submittedSteps.where((s) => s.signalId == probeA.signalId),
        hasLength(1),
      );
      expect(
        executor.submittedSteps.where((s) => s.signalId == probeB.signalId),
        hasLength(2),
      );
    });

    test(
      'a rejected submit leaves the whole group due for the next run',
      () async {
        final executor = FakeExecutor();
        final probeA = probe('222AF7');
        executor.rejectionsToThrow.add(
          const FakeRejection(SubmitRejectionReason.queueFull),
        );
        final check = TestplanCheck(
          executor: executor,
          probes: [probeA],
          delay: (_) => Future<void>.delayed(Duration.zero),
        );

        await check.runForPhase(MarkerPhase.drive);
        expect(executor.submittedSteps, isEmpty);
        expect(check.states[probeA.signalId]!.answered, isFalse);

        await check.runForPhase(MarkerPhase.charge);
        expect(
          executor.submittedSteps.where((s) => s.signalId == probeA.signalId),
          hasLength(1),
        );
      },
    );

    test('a lost session skips the remaining groups and retries the same '
        'phase after testplanRetryDelay', () async {
      final executor = FakeExecutor();
      final first = TestplanProbe(
        group: TestplanGroup.mode01,
        moduleId: 'tp',
        requestHeader: '7DF',
        protocol: 6,
        command: '0100',
        description: 'test probe',
      );
      final second = probe('222AF7');
      var cancelNext = true;
      executor.respond = (step) {
        final cancel = cancelNext;
        cancelNext = false;
        return ProbeResult(
          signalId: step.signalId,
          status: cancel ? const ProbeCancelled() : const ProbeOk(),
          at: now,
        );
      };
      final retry = Completer<void>();
      final check = TestplanCheck(
        executor: executor,
        probes: [first, second],
        delay: (duration) => duration == testplanRetryDelay
            ? retry.future
            : Future<void>.delayed(Duration.zero),
      );

      await check.runForPhase(MarkerPhase.drive);
      expect(executor.submittedSteps.map((s) => s.signalId), [first.signalId]);
      expect(check.lastRunPhase, isNull);

      retry.complete();
      await pumpEventQueue();
      expect(executor.submittedSteps.map((s) => s.signalId), [
        first.signalId,
        first.signalId,
        second.signalId,
      ]);
      expect(check.lastRunPhase, MarkerPhase.drive);
    });

    test(
      'a pending retry is dropped once another phase was asked for',
      () async {
        final executor = FakeExecutor();
        final probeA = probe('222AF7');
        executor.rejectionsToThrow.add(
          const FakeRejection(SubmitRejectionReason.noActiveRecording),
        );
        final retry = Completer<void>();
        final check = TestplanCheck(
          executor: executor,
          probes: [probeA],
          delay: (duration) => duration == testplanRetryDelay
              ? retry.future
              : Future<void>.delayed(Duration.zero),
        );

        await check.runForPhase(MarkerPhase.drive);
        await check.runForPhase(MarkerPhase.park);
        retry.complete();
        await pumpEventQueue();

        expect(
          executor.submittedSteps.where((s) => s.signalId == probeA.signalId),
          hasLength(1),
        );
        expect(check.lastRunPhase, MarkerPhase.park);
      },
    );

    test('a group\'s deadline grows with the reads already queued ahead of '
        'it', () async {
      final executor = FakeExecutor();
      final queued = [
        for (var i = 0; i < 10; i++)
          ProbeStep(signalId: 'other_22000$i', command: '22000$i'),
      ];
      executor.droppedSignalIds.addAll(queued.map((step) => step.signalId));
      await executor.submit(const [], queued);
      final probeA = probe('222AF7');
      final waits = <Duration>[];
      final check = TestplanCheck(
        executor: executor,
        probes: [probeA],
        delay: (duration) {
          waits.add(duration);
          return Future<void>.delayed(Duration.zero);
        },
      );

      await check.runForPhase(MarkerPhase.drive);

      expect(waits, [testplanDeadlineBase + testplanDeadlinePerStep * 11]);
    });

    test('a group with a probe on a chassis ECU waits three minutes longer '
        'for its results, any other group does not', () async {
      TestplanProbe faultMemory(String moduleId, String request) =>
          TestplanProbe(
            group: TestplanGroup.faultMemory,
            moduleId: moduleId,
            requestHeader: request,
            responseHeader: '7FF',
            protocol: 6,
            command: '1902FF',
            description: 'test probe',
          );
      final waits = <Duration>[];
      final check = TestplanCheck(
        executor: FakeExecutor(),
        probes: [
          probe('222AF7'),
          faultMemory('tpAirbag', '715'),
          faultMemory('tpCluster', '714'),
        ],
        delay: (duration) {
          waits.add(duration);
          return Future<void>.delayed(Duration.zero);
        },
      );

      await check.runForPhase(MarkerPhase.drive);

      expect(waits, [
        const Duration(seconds: 15 + 2),
        const Duration(seconds: 15 + 2 * 2 + 180),
        const Duration(seconds: 15 + 2 * 2 + 180),
      ]);
    });

    test('a timed-out probe is answered and never resent again', () async {
      final executor = FakeExecutor();
      final probeA = probe('222AF7');
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: const ProbeTimeout(),
        at: now,
      );
      final check = TestplanCheck(
        executor: executor,
        probes: [probeA],
        delay: (_) => Future<void>.delayed(Duration.zero),
      );

      await check.runForPhase(MarkerPhase.drive);
      expect(check.states[probeA.signalId]!.outcome, TestplanOutcome.timeout);

      await check.runForPhase(MarkerPhase.charge);
      expect(
        executor.submittedSteps.where((s) => s.signalId == probeA.signalId),
        hasLength(1),
      );
    });

    test('onResult is called once per completed probe, with its catalogue '
        'entry and result', () async {
      final executor = FakeExecutor();
      final probeA = probe('222AB2', countsTowardSurvey: true);
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: const ProbeOk(),
        payload: const [0xAB],
        at: now,
      );
      final results = <(TestplanProbe, ProbeResult)>[];
      final check = TestplanCheck(
        executor: executor,
        probes: [probeA],
        onResult: (probe, result) => results.add((probe, result)),
        delay: (_) => Future<void>.delayed(Duration.zero),
      );

      await check.runForPhase(MarkerPhase.drive);

      expect(results, hasLength(1));
      expect(results.single.$1, same(probeA));
      expect(results.single.$2.payload, [0xAB]);
    });

    test('faultMemories decodes every answered fault memory probe and names '
        'its ECU', () async {
      final executor = FakeExecutor();
      final probes = [
        for (final probe in testplanProbes())
          if (probe.group == TestplanGroup.faultMemory &&
              [
                '710',
                '17FC007B',
                '18DA04F1',
                '17FC00B3',
              ].contains(probe.requestHeader))
            probe,
      ];
      executor.respond = (step) => switch (step.signalId) {
        final id when id.contains('gateway') => ProbeResult(
          signalId: id,
          status: const ProbeOk(),
          payload: const [0xFF, 0x0A, 0x1B, 0x62, 0x09],
          at: now,
        ),
        final id when id.contains('bms') => ProbeResult(
          signalId: id,
          status: const ProbeOk(),
          payload: const [0xFF, 0x0A, 0x1B],
          at: now,
        ),
        final id when id.contains('module7') => ProbeResult(
          signalId: id,
          status: const ProbeNrc(0x12),
          at: now,
        ),
        final id => ProbeResult(
          signalId: id,
          status: const ProbeCancelled(),
          at: now,
        ),
      };
      final check = TestplanCheck(
        executor: executor,
        probes: probes,
        delay: (_) => Future<void>.delayed(Duration.zero),
      );

      await check.runForPhase(MarkerPhase.drive);

      final memories = {
        for (final memory in check.faultMemories) memory.ecu: memory,
      };
      expect(memories.keys, unorderedEquals(['gateway', 'bms', 'module7']));
      expect(memories['gateway']!.requestHeader, '710');
      expect(memories['gateway']!.report!.dtcs.single.code, 'P0A1B-62');
      expect(memories['bms']!.report, isNull);
      expect(memories['bms']!.status, 'reply cut off');
      expect(memories['module7']!.report, isNull);
      expect(memories['module7']!.status, 'NRC 12');
    });

    test(
      'answeredCount/okCount/lastRunPhase summarize the catalogue',
      () async {
        final executor = FakeExecutor();
        final probeA = probe('222AF7');
        final probeB = probe('222AB2');
        executor.respond = (step) => ProbeResult(
          signalId: step.signalId,
          status: step.signalId == probeA.signalId
              ? const ProbeOk()
              : const ProbeNoData(),
          at: now,
        );
        final check = TestplanCheck(
          executor: executor,
          probes: [probeA, probeB],
          delay: (_) => Future<void>.delayed(Duration.zero),
        );

        await check.runForPhase(MarkerPhase.drive);

        expect(check.totalCount, 2);
        expect(check.answeredCount, 2);
        expect(check.okCount, 1);
        expect(check.lastRunPhase, MarkerPhase.drive);
      },
    );
  });
}
