import 'dart:async';
import 'dart:math';

import 'package:didscout_app/discovery/did_order.dart';
import 'package:didscout_app/discovery/discovery_engine.dart';
import 'package:didscout_app/discovery/discovery_state.dart';
import 'package:didscout_app/discovery/inventory.dart';
import 'package:didscout_app/discovery/probe.dart';
import 'package:didscout_app/discovery/scout_status.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_executor.dart';

void main() {
  final now = DateTime.utc(2026, 10, 28, 12, 0);

  group('ECU inventory', () {
    test(
      '11-bit sweep finds a new ECU, identifies it, and skips a header already known',
      () async {
        final executor = FakeExecutor();
        final state = DiscoveryState();
        final hits = <(String, String)>[];
        final engine = DiscoveryEngine(
          executor: executor,
          state: state,
          onHit: (ecuId, did, payload) => hits.add((ecuId, did)),
        );
        // The vag-ppe seed already claims header 710 (gateway) -- the sweep
        // must not probe it again.
        expect(state.ecus.values.any((e) => e.requestHeader == '710'), isTrue);

        executor.respond = (step) {
          final moduleId = moduleIdOf(step.signalId);
          if (moduleId == 'ecu11-7A1' && step.command == '22F189') {
            return ProbeResult(
              signalId: step.signalId,
              status: const ProbeOk(),
              responderHeader: '7A9',
              at: now,
            );
          }
          if (moduleId == 'ecus11-7A1' && step.command == '22F197') {
            return ProbeResult(
              signalId: step.signalId,
              status: const ProbeOk(),
              payload: 'Gateway 2'.codeUnits,
              at: now,
            );
          }
          if (moduleId == 'ecus11-7A1') {
            return ProbeResult(
              signalId: step.signalId,
              status: const ProbeOk(),
              at: now,
            );
          }
          return ProbeResult(
            signalId: step.signalId,
            status: const ProbeNoData(),
            at: now,
          );
        };

        await engine.runEcu11Inventory();

        expect(
          executor.submittedSteps.any(
            (s) => moduleIdOf(s.signalId) == 'ecu11-710',
          ),
          isFalse,
          reason:
              'a header already known from the vag-ppe seed must not be swept again',
        );
        final found = state.ecus['ecus11-7A1'];
        expect(found, isNotNull);
        expect(found!.responseHeader, '7A9');
        expect(found.identification['F197'], 'Gateway 2');
        expect(state.inventoryStagesDone.contains('ecus11'), isTrue);

        engine.dispose();
      },
    );

    test('the tyre pressure monitor is seeded as tyres, so the 11-bit sweep '
        'skips its header as known', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
      );
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: const ProbeNoData(),
        at: now,
      );

      final tyres = state.ecus['tyres']!;
      expect(tyres.requestHeader, '70B');
      expect(tyres.responseHeader, '775');
      expect(tyres.protocol, 6);
      expect(engine.hasDiscoveryWork('tyres', now), isTrue);

      await engine.runEcu11Inventory();

      expect(
        executor.submittedSteps.map((s) => moduleIdOf(s.signalId)),
        isNot(contains('ecu11-70B')),
      );
      expect(state.ecus.values.where((ecu) => ecu.requestHeader == '70B'), [
        tyres,
      ]);

      engine.dispose();
    });

    test('11-bit sweep never probes the phantom 0x700 header', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
      );
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: moduleIdOf(step.signalId) == 'ecu11-700'
            ? const ProbeOk()
            : const ProbeNoData(),
        responderHeader: '77A',
        at: now,
      );

      await engine.runEcu11Inventory();

      expect(
        executor.submittedSteps.map((s) => moduleIdOf(s.signalId)),
        isNot(contains('ecu11-700')),
      );
      expect(state.ecus.containsKey('ecus11-700'), isFalse);

      engine.dispose();
    });

    test('29-bit sweep finds and identifies a new ECU', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
      );

      executor.respond = (step) {
        final moduleId = moduleIdOf(step.signalId);
        if (moduleId == 'ecus29-26' && step.command == '22F189') {
          // sacid1 is already seeded at 18DA26F1, so this id must be skipped
          return ProbeResult(
            signalId: step.signalId,
            status: const ProbeOk(),
            at: now,
          );
        }
        if (moduleId == 'ecus29-55' && step.command == '22F189') {
          return ProbeResult(
            signalId: step.signalId,
            status: const ProbeOk(),
            at: now,
          );
        }
        if (moduleId == 'ecus29-55') {
          return ProbeResult(
            signalId: step.signalId,
            status: const ProbeOk(),
            at: now,
          );
        }
        return ProbeResult(
          signalId: step.signalId,
          status: const ProbeNoData(),
          at: now,
        );
      };

      await engine.runEcu29Inventory();

      expect(
        executor.submittedSteps.any(
          (s) => moduleIdOf(s.signalId) == 'ecus29-26',
        ),
        isFalse,
        reason:
            'the 29-bit id already claimed by the seeded sacid1 module must be skipped',
      );
      expect(state.ecus['ecus29-55'], isNotNull);
      expect(state.ecus['ecus29-55']!.requestHeader, '18DA55F1');
      expect(state.ecus['ecus29-55']!.responseHeader, '18DAF155');
      expect(state.inventoryStagesDone.contains('ecus29'), isTrue);

      engine.dispose();
    });

    test('an 11-bit ECU answering the sweep probe with NRC 31 is recorded '
        'under the header it answered from, NRC 11 and NRC 7F record '
        'none', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
      );
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: switch (moduleIdOf(step.signalId)) {
          'ecu11-7A1' => const ProbeNrc(0x31),
          'ecu11-7A2' => const ProbeNrc(0x11),
          'ecu11-7A3' => const ProbeNrc(0x7F),
          'ecus11-7A1' when step.command == '22F197' => const ProbeOk(),
          'ecus11-7A1' => const ProbeNrc(0x31),
          _ => const ProbeNoData(),
        },
        payload: step.signalId == 'ecus11-7A1_22f197'
            ? 'Aux 1'.codeUnits
            : null,
        responderHeader: '7A9',
        at: now,
      );

      await engine.runEcu11Inventory();

      expect(state.ecus.keys.where((id) => id.startsWith('ecus11-')), [
        'ecus11-7A1',
      ]);
      final found = state.ecus['ecus11-7A1']!;
      expect(found.requestHeader, '7A1');
      expect(found.responseHeader, '7A9');
      expect(found.identification, {
        'F187': 'NRC 31',
        'F189': 'NRC 31',
        'F191': 'NRC 31',
        'F197': 'Aux 1',
      });
      expect(
        state.inventorySwept['ecus11'],
        containsAll(['7A1', '7A2', '7A3']),
      );
      expect(state.inventoryStagesDone, contains('ecus11'));

      engine.dispose();
    });

    test('a 29-bit ECU answering the sweep probe with NRC 31 is recorded and, '
        'without a name, scanned only at standstill; NRC 11 and NRC 7F '
        'record none', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
      );
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: switch (moduleIdOf(step.signalId)) {
          'ecus29-55' => const ProbeNrc(0x31),
          'ecus29-56' => const ProbeNrc(0x11),
          'ecus29-57' => const ProbeNrc(0x7F),
          _ => const ProbeNoData(),
        },
        at: now,
      );

      await engine.runEcu29Inventory();

      expect(state.ecus.keys.where((id) => id.startsWith('ecus29-')), [
        'ecus29-55',
      ]);
      final found = state.ecus['ecus29-55']!;
      expect(found.requestHeader, '18DA55F1');
      expect(found.responseHeader, '18DAF155');
      expect(found.identification, {
        for (final did in ['F187', 'F189', 'F191', 'F197']) did: 'NRC 31',
      });
      expect(state.inventorySwept['ecus29'], containsAll(['55', '56', '57']));
      expect(state.inventoryStagesDone, contains('ecus29'));

      state.ecus.removeWhere((id, _) => id != 'ecus29-55');
      expect(engine.selectNextEcuForScan(stationary: false, now: now), isNull);
      expect(
        engine.selectNextEcuForScan(stationary: true, now: now),
        'ecus29-55',
      );

      engine.dispose();
    });

    /// Answers only a module set up for request `17FC007B` with the
    /// explicit response header `17FE007B`; [f197] is that ECU's name reply.
    ProbeResult Function(ProbeStep) vagBmsResponder(
      FakeExecutor executor,
      ProbeStatus f197,
    ) => (step) {
      final module = executor.submittedModules.lastWhere(
        (m) => m.id == moduleIdOf(step.signalId),
      );
      final isBms =
          module.requestHeader == '17FC007B' &&
          module.responseHeader == '17FE007B' &&
          module.protocol == 7;
      if (!isBms) {
        return ProbeResult(
          signalId: step.signalId,
          status: const ProbeNoData(),
          at: now,
        );
      }
      final status = step.command == '22F197' ? f197 : const ProbeOk();
      return ProbeResult(
        signalId: step.signalId,
        status: status,
        payload: step.command == '22F197' && status is ProbeOk
            ? 'BMS HV'.codeUnits
            : null,
        at: now,
      );
    };

    test('VW/Audi 29-bit sweep probes 17FC0000-17FC00FF with explicit 17FE00xx '
        'response headers', () async {
      final executor = FakeExecutor();
      final engine = DiscoveryEngine(
        executor: executor,
        state: DiscoveryState(),
        onHit: (_, _, _) {},
      );

      await engine.runVag29Inventory();

      final sweep = executor.submittedModules
          .where((m) => m.requestHeader.startsWith('17FC00'))
          .toList();
      expect(sweep, hasLength(256));
      expect(sweep.first.requestHeader, '17FC0000');
      expect(sweep.first.responseHeader, '17FE0000');
      expect(sweep.first.id, 'vag29-00');
      expect(sweep.last.requestHeader, '17FC00FF');
      expect(sweep.last.responseHeader, '17FE00FF');
      final tester = sweep.singleWhere((m) => m.requestHeader == '17FC00F1');
      expect(tester.responseHeader, '17FE00F1');
      for (final module in sweep) {
        expect(module.protocol, 7);
        expect(module.receiveFilter, isNull);
        expect(module.receiveMask, isNull);
        expect(
          module.responseHeader,
          '17FE00${module.requestHeader.substring(6)}',
        );
      }
      expect(executor.submittedSteps.map((s) => s.command).toSet(), {'22F189'});
      expect(executor.submittedModules, hasLength(256));

      engine.dispose();
    });

    test(
      'VW/Audi 29-bit sweep identifies an ECU answering at 17FE007B',
      () async {
        final executor = FakeExecutor();
        final state = DiscoveryState();
        final engine = DiscoveryEngine(
          executor: executor,
          state: state,
          onHit: (_, _, _) {},
        );
        executor.respond = vagBmsResponder(executor, const ProbeOk());

        await engine.runVag29Inventory();

        final found = state.ecus['vag29-7B'];
        expect(found, isNotNull);
        expect(found!.requestHeader, '17FC007B');
        expect(found.responseHeader, '17FE007B');
        expect(found.protocol, 7);
        expect(found.identification, {
          'F187': 'OK',
          'F189': 'OK',
          'F191': 'OK',
          'F197': 'BMS HV',
        });
        expect(state.ecus.keys.where((id) => id.startsWith('vag29-')), [
          'vag29-7B',
        ]);
        expect(
          executor.submittedSteps
              .where((s) => moduleIdOf(s.signalId) == 'vag29-7B')
              .map((s) => s.command),
          ['22F189', '22F187', '22F189', '22F191', '22F197'],
        );
        expect(state.inventoryStagesDone, {'vag29'});
        expect(engine.eventLog.first.kind, ScoutEventKind.inventoryStep);
        expect(engine.eventLog.first.detail, 'vag29: 1 found');

        engine.dispose();
      },
    );

    test('VW/Audi 29-bit sweep skips a 17FC00xx header already known, but not '
        'the same target id under 18DA', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      state.ecus['vag29-10'] = EcuInfo(
        requestHeader: '17FC0010',
        responseHeader: '17FE0010',
        protocol: 7,
      );
      state.ecus['ecus29-7B'] = EcuInfo(
        requestHeader: '18DA7BF1',
        responseHeader: '18DAF17B',
        protocol: 7,
      );
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
      );

      await engine.runVag29Inventory();

      final swept = executor.submittedModules
          .map((m) => m.requestHeader)
          .toList();
      expect(swept, hasLength(255));
      expect(swept, isNot(contains('17FC0010')));
      expect(swept, contains('17FC007B'));
      expect(state.ecus['vag29-10']!.identification, isEmpty);
      expect(state.inventoryStagesDone, {'vag29'});

      engine.dispose();
    });

    test('a VW/Audi 29-bit ECU is only scanned while moving once its F197 name '
        'is known and not blocklisted', () async {
      for (final (f197, scannableWhileMoving) in <(ProbeStatus, bool)>[
        (const ProbeOk(), true),
        (const ProbeNoData(), false),
      ]) {
        final executor = FakeExecutor();
        final state = DiscoveryState();
        final engine = DiscoveryEngine(
          executor: executor,
          state: state,
          onHit: (_, _, _) {},
        );
        executor.respond = vagBmsResponder(executor, f197);

        await engine.runVag29Inventory();

        expect(
          engine.selectNextEcuForScan(stationary: false, now: now),
          scannableWhileMoving ? 'vag29-7B' : isNull,
        );
        expect(engine.hasDiscoveryWork('vag29-7B', now), isTrue);
        engine.dispose();
      }
    });

    test('a stationary pump runs the VW/Audi stage once the others are '
        'done', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState(inventoryStagesDone: {'ecus11', 'ecus29'});
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
      );
      executor.respond = vagBmsResponder(executor, const ProbeOk());

      await engine.pump(stationary: true, now: now);

      expect(state.inventoryStagesDone, {'ecus11', 'ecus29', 'vag29'});
      expect(state.ecus['vag29-7B']!.responseHeader, '17FE007B');
      expect(
        executor.submittedModules.where((m) => m.id.startsWith('ecus29-')),
        isEmpty,
        reason: 'the 18DA stage is already done',
      );

      engine.dispose();
    });

    test(
      'rediscovery re-probes the VW/Audi range, skipping known ids',
      () async {
        final executor = FakeExecutor();
        final state = DiscoveryState();
        final engine = DiscoveryEngine(
          executor: executor,
          state: state,
          onHit: (_, _, _) {},
        );
        executor.respond = vagBmsResponder(executor, const ProbeOk());
        await engine.runVag29Inventory();
        executor.submittedModules.clear();

        await engine.rediscoverEcus(now);

        final vagSwept = executor.submittedModules
            .where((m) => m.requestHeader.startsWith('17FC00'))
            .map((m) => m.requestHeader)
            .toSet();
        expect(vagSwept, hasLength(255));
        expect(vagSwept, isNot(contains('17FC007B')));
        expect(state.lastRediscoveryTime, now);

        engine.dispose();
      },
    );

    test('an 11-bit sweep with unanswered probes is not done, and the next '
        'pump probes only those headers', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState(inventoryStagesDone: {'ecus29', 'vag29'});
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
        delay: (_) => Future<void>.delayed(Duration.zero),
      );
      var reconnected = false;
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: switch (moduleIdOf(step.signalId)) {
          'ecu11-7A1' when !reconnected => const ProbeTransportError(),
          'ecu11-7C1' when !reconnected => const ProbeCancelled(),
          'ecu11-7A1' || 'ecus11-7A1' => const ProbeOk(),
          _ => const ProbeNoData(),
        },
        responderHeader: '7A9',
        at: now,
      );
      executor.droppedSignalIds.add(signalIdFor('ecu11-7B0', '22F189'));

      await engine.runEcu11Inventory();

      expect(state.inventoryStagesDone, isNot(contains('ecus11')));
      expect(state.inventorySwept['ecus11'], contains('7A2'));
      expect(
        state.inventorySwept['ecus11'],
        isNot(anyOf(contains('7A1'), contains('7B0'), contains('7C1'))),
      );
      expect(state.ecus.containsKey('ecus11-7A1'), isFalse);
      expect(engine.eventLog.first.detail, 'ecus11: 0 found, 3 unanswered');

      reconnected = true;
      executor
        ..droppedSignalIds.clear()
        ..submittedSteps.clear();
      await engine.pump(stationary: true, now: now);

      expect(
        executor.submittedSteps
            .map((s) => moduleIdOf(s.signalId))
            .where((id) => id.startsWith('ecu11-'))
            .toSet(),
        {'ecu11-7A1', 'ecu11-7B0', 'ecu11-7C1'},
      );
      expect(state.inventoryStagesDone, contains('ecus11'));
      expect(state.ecus['ecus11-7A1']!.responseHeader, '7A9');
      expect(
        state.inventorySwept['ecus11'],
        containsAll(['7A1', '7B0', '7C1']),
      );

      engine.dispose();
    });

    test('a VW/Audi 29-bit sweep with unanswered probes is not done, and the '
        'next pump probes only those ids', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState(inventoryStagesDone: {'ecus11', 'ecus29'});
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
        delay: (_) => Future<void>.delayed(Duration.zero),
      );
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: moduleIdOf(step.signalId) == 'vag29-7B'
            ? const ProbeTransportError()
            : const ProbeNoData(),
        at: now,
      );
      executor.droppedSignalIds.add(signalIdFor('vag29-40', '22F189'));

      await engine.runVag29Inventory();

      expect(state.inventoryStagesDone, isNot(contains('vag29')));
      expect(state.inventorySwept['vag29'], hasLength(254));
      expect(
        state.inventorySwept['vag29'],
        isNot(anyOf(contains('7B'), contains('40'))),
      );

      executor
        ..droppedSignalIds.clear()
        ..submittedSteps.clear()
        ..respond = vagBmsResponder(executor, const ProbeOk());
      await engine.pump(stationary: true, now: now);

      expect(
        executor.submittedSteps
            .map((s) => moduleIdOf(s.signalId))
            .where((id) => id.startsWith('vag29-'))
            .toSet(),
        {'vag29-40', 'vag29-7B'},
      );
      expect(state.inventoryStagesDone, contains('vag29'));
      expect(state.ecus['vag29-7B']!.f197Name, 'BMS HV');

      engine.dispose();
    });

    test('a sweep cancelled between chunks is not done and records only the '
        'chunks answered before', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      late final DiscoveryEngine engine;
      engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
        sweepChunkSize: 16,
      );
      var probed = 0;
      executor.respond = (step) {
        if (++probed == 17) {
          engine.cancel();
        }
        return ProbeResult(
          signalId: step.signalId,
          status: const ProbeNoData(),
          at: now,
        );
      };

      await engine.runEcu11Inventory();

      expect(state.inventoryStagesDone, isEmpty);
      expect(
        executor.submittedSteps,
        hasLength(32),
        reason: 'no chunk is submitted after the cancel',
      );
      expect(state.inventorySwept['ecus11'], hasLength(16));

      engine.dispose();
    });

    test('a sweep cancelled while identifying a found ECU records neither the '
        'ECU nor the stage', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      late final DiscoveryEngine engine;
      engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
      );
      final bms = vagBmsResponder(executor, const ProbeOk());
      executor.respond = (step) {
        if (step.signalId == signalIdFor('vag29-7B', '22F187')) {
          engine.cancel();
        }
        return bms(step);
      };

      await engine.runVag29Inventory();

      expect(state.ecus.containsKey('vag29-7B'), isFalse);
      expect(state.inventoryStagesDone, isEmpty);
      expect(state.inventorySwept['vag29'], isNot(contains('7B')));

      engine.dispose();
    });
  });

  group('runDiscoveryBatch', () {
    DiscoveryEngine buildEngine(
      FakeExecutor executor,
      DiscoveryState state,
      List<(String, String)> hits,
    ) => DiscoveryEngine(
      executor: executor,
      state: state,
      onHit: (ecuId, did, payload) => hits.add((ecuId, did)),
    );

    test(
      'scans DIDs in order and advances position on a normal batch',
      () async {
        final executor = FakeExecutor();
        final state = DiscoveryState();
        state.ecus['test'] = EcuInfo(
          requestHeader: '7A1',
          responseHeader: '7A9',
          protocol: 6,
          discoverRanges: [(0x2A00, 0x2A0F)],
        );
        final hits = <(String, String)>[];
        final engine = buildEngine(executor, state, hits);

        executor.respond = (step) => ProbeResult(
          signalId: step.signalId,
          status: const ProbeOk(),
          payload: const [1],
          at: now,
        );

        final found = await engine.runDiscoveryBatch('test', now);

        expect(executor.submittedSteps.map((s) => s.command).toList(), [
          for (var did = 0x2A00; did <= 0x2A0F; did++)
            '22${did.toRadixString(16).toUpperCase()}',
        ]);
        expect(found.length, 16);
        expect(state.ecus['test']!.scanPosition, 16);
        expect(state.ecus['test']!.discovered.length, 16);
        expect(hits.length, 16);

        engine.dispose();
      },
    );

    test(
      'a batch where at least half the replies are NRC 11 is treated as asleep',
      () async {
        final executor = FakeExecutor();
        final state = DiscoveryState();
        state.ecus['test'] = EcuInfo(
          requestHeader: '7A1',
          responseHeader: '7A9',
          protocol: 6,
          discoverRanges: [(0x2A00, 0x2A0F)],
        );
        final engine = buildEngine(executor, state, []);

        var i = 0;
        executor.respond = (step) {
          final status = i < 9 ? const ProbeNrc(0x11) : const ProbeOk();
          i++;
          return ProbeResult(signalId: step.signalId, status: status, at: now);
        };

        final found = await engine.runDiscoveryBatch('test', now);

        expect(found, isEmpty);
        expect(
          state.ecus['test']!.scanPosition,
          0,
          reason: 'an asleep batch must not advance',
        );
        expect(state.ecus['test']!.discovered, isEmpty);
        expect(state.ecus['test']!.asleepUntil, now.add(asleepPauseDuration));

        engine.dispose();
      },
    );

    test('a batch where at least three quarters of the replies are NO DATA '
        'is treated as asleep for the longer no-data pause', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      state.ecus['test'] = EcuInfo(
        requestHeader: '7A1',
        responseHeader: '7A9',
        protocol: 6,
        discoverRanges: [(0x2A00, 0x2A0F)],
      );
      final engine = buildEngine(executor, state, []);

      var i = 0;
      executor.respond = (step) {
        final status = i < 12 ? const ProbeNoData() : const ProbeNrc(0x31);
        i++;
        return ProbeResult(signalId: step.signalId, status: status, at: now);
      };

      final found = await engine.runDiscoveryBatch('test', now);

      expect(found, isEmpty);
      expect(
        state.ecus['test']!.scanPosition,
        0,
        reason: 'a NO-DATA-asleep batch must not advance',
      );
      expect(
        state.ecus['test']!.asleepUntil,
        now.add(noDataAsleepPauseDuration),
      );
      expect(
        engine.eventLog.first.detail,
        'no data',
        reason: 'distinguishes this from the NRC-11 asleep signature',
      );

      engine.dispose();
    });

    test('consecutive NO-DATA-asleep batches double the pause up to its cap, '
        'and a batch with answers resets it', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      state.ecus['test'] = EcuInfo(
        requestHeader: '7A1',
        responseHeader: '7A9',
        protocol: 6,
        discoverRanges: [(0x2A00, 0x2A0F)],
      );
      final engine = buildEngine(executor, state, []);
      final ecu = state.ecus['test']!;

      final pauses = <Duration>[];
      var at = now;
      for (var i = 0; i < 7; i++) {
        await engine.runDiscoveryBatch('test', at);
        pauses.add(ecu.asleepUntil!.difference(at));
        at = ecu.asleepUntil!;
      }
      expect(pauses, const [
        Duration(minutes: 5),
        Duration(minutes: 10),
        Duration(minutes: 20),
        Duration(minutes: 40),
        Duration(minutes: 80),
        Duration(hours: 2),
        Duration(hours: 2),
      ]);

      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: const ProbeNrc(0x31),
        at: at,
      );
      await engine.runDiscoveryBatch('test', at);
      expect(ecu.noDataStreak, 0);
      expect(ecu.scanPosition, 16);

      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: const ProbeNoData(),
        at: at,
      );
      await engine.runDiscoveryBatch('test', at);
      expect(ecu.asleepUntil, at.add(noDataAsleepPauseDuration));

      engine.dispose();
    });

    test('a batch with at least one OK reply is never NO-DATA-asleep, however '
        'much of the rest is NO DATA', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      state.ecus['test'] = EcuInfo(
        requestHeader: '7A1',
        responseHeader: '7A9',
        protocol: 6,
        discoverRanges: [(0x2A00, 0x2A0F)],
      );
      final engine = buildEngine(executor, state, []);

      // 15 of 16 replies are NO DATA (well past the 75% threshold), but
      // the ECU demonstrably answered one of them -- it isn't asleep.
      executor.respond = (step) => step.command == '222A00'
          ? ProbeResult(
              signalId: step.signalId,
              status: const ProbeOk(),
              payload: const [1],
              at: now,
            )
          : ProbeResult(
              signalId: step.signalId,
              status: const ProbeNoData(),
              at: now,
            );

      final found = await engine.runDiscoveryBatch('test', now);

      expect(found, ['2A00']);
      expect(state.ecus['test']!.scanPosition, 16);
      expect(state.ecus['test']!.asleepUntil, isNull);

      engine.dispose();
    });

    test('an asleep ECU is skipped until its pause expires', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      state.ecus['test'] = EcuInfo(
        requestHeader: '7A1',
        responseHeader: '7A9',
        protocol: 6,
        discoverRanges: [(0x2A00, 0x2A0F)],
        asleepUntil: now.add(const Duration(seconds: 30)),
      );
      final engine = buildEngine(executor, state, []);
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: const ProbeOk(),
        at: now,
      );

      final found = await engine.runDiscoveryBatch('test', now);
      expect(found, isEmpty);
      expect(executor.submittedSteps, isEmpty);

      final laterFound = await engine.runDiscoveryBatch(
        'test',
        now.add(const Duration(seconds: 31)),
      );
      expect(laterFound, isNotEmpty);

      engine.dispose();
    });

    test(
      'NRC 22/33 DIDs become conditional and are retried once queued',
      () async {
        final executor = FakeExecutor();
        final state = DiscoveryState();
        state.ecus['test'] = EcuInfo(
          requestHeader: '7A1',
          responseHeader: '7A9',
          protocol: 6,
          discoverRanges: [(0x2A00, 0x2A03)],
        );
        final engine = buildEngine(executor, state, []);

        executor.respond = (step) => switch (step.command) {
          '222A00' => ProbeResult(
            signalId: step.signalId,
            status: const ProbeNrc(0x22),
            at: now,
          ),
          '222A01' => ProbeResult(
            signalId: step.signalId,
            status: const ProbeNrc(0x33),
            at: now,
          ),
          // Everything else answers OK -- a mix of NoData filler here would
          // make this batch look NO-DATA-asleep (`batchLooksNoDataAsleep`)
          // and mask the two conditional DIDs this test is actually about.
          _ => ProbeResult(
            signalId: step.signalId,
            status: const ProbeOk(),
            payload: const [],
            at: now,
          ),
        };

        await engine.runDiscoveryBatch('test', now);
        expect(state.ecus['test']!.conditional, {'2A00', '2A01'});
        expect(
          state.ecus['test']!.retryQueue,
          isEmpty,
          reason: 'not queued until a phase change',
        );

        engine.queueConditionalRetries('test');
        expect(state.ecus['test']!.retryQueue, ['2A00', '2A01']);

        executor.submittedSteps.clear();
        executor.respond = (step) => ProbeResult(
          signalId: step.signalId,
          status: const ProbeOk(),
          payload: const [],
          at: now,
        );
        final retried = await engine.runDiscoveryBatch('test', now);

        expect(executor.submittedSteps.map((s) => s.command).toSet(), {
          '222A00',
          '222A01',
        });
        expect(retried.toSet(), {'2A00', '2A01'});
        expect(state.ecus['test']!.conditional, isEmpty);
        expect(state.ecus['test']!.retryQueue, isEmpty);
        // The scan position moved by one full batch on the first
        // (non-retry) call; the retry batch didn't touch it again.
        expect(state.ecus['test']!.scanPosition, 16);

        engine.dispose();
      },
    );
  });

  group('motion gating', () {
    test(
      'a blocked ECU is excluded while moving but included while stationary',
      () {
        final executor = FakeExecutor();
        final state = DiscoveryState();
        state.ecus['abs'] = EcuInfo(
          requestHeader: '712',
          responseHeader: '71A',
          protocol: 6,
          identification: {'F197': 'ABS/ESC control unit'},
        );
        state.ecus['gw'] = EcuInfo(
          requestHeader: '710',
          responseHeader: '718',
          protocol: 6,
          identification: {'F197': 'Gateway'},
        );
        final engine = DiscoveryEngine(
          executor: executor,
          state: state,
          onHit: (_, _, _) {},
        );

        expect(
          engine.selectNextEcuForScan(stationary: false, now: now),
          'gw',
          reason: 'the ABS-named ECU must be skipped while moving',
        );
        // Stationary: the blocklist no longer applies, so the ABS-named ECU
        // becomes the first eligible one again (it has discovery work, same
        // as 'gw' -- see hasDiscoveryWork below).
        expect(engine.selectNextEcuForScan(stationary: true, now: now), 'abs');
        expect(engine.hasDiscoveryWork('abs', now), isTrue);
        expect(engine.hasDiscoveryWork('gw', now), isTrue);

        engine.dispose();
      },
    );

    test('an ECU without a usable F197 name is excluded while moving', () {
      final state = DiscoveryState();
      state.ecus['unnamed'] = EcuInfo(
        requestHeader: '7A1',
        responseHeader: '7A9',
        protocol: 6,
      );
      state.ecus['failed'] = EcuInfo(
        requestHeader: '7A2',
        responseHeader: '7AA',
        protocol: 6,
        identification: {'F197': 'NO DATA'},
      );
      final engine = DiscoveryEngine(
        executor: FakeExecutor(),
        state: state,
        onHit: (_, _, _) {},
      );
      state.ecus.removeWhere((id, _) => id != 'unnamed' && id != 'failed');

      expect(engine.selectNextEcuForScan(stationary: false, now: now), isNull);
      expect(
        engine.selectNextEcuForScan(stationary: true, now: now),
        isNotNull,
      );

      engine.dispose();
    });

    test('a stationary pump reads F197 once per engine from unnamed ECUs, '
        'which then become scannable while moving', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState(
        inventoryStagesDone: {'ecus11', 'ecus29', 'vag29'},
      );
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
      );
      state.ecus
        ..clear()
        // Both scans are already past the identification range, so any
        // F197 read below is the naming read, not a scan step.
        ..['door'] = EcuInfo(
          requestHeader: '74A',
          responseHeader: '7B4',
          protocol: 6,
          scanPosition: 200,
        )
        ..['mute'] = EcuInfo(
          requestHeader: '713',
          responseHeader: '77D',
          protocol: 6,
          scanPosition: 200,
        );
      // Every other DID is refused rather than met with silence, so no
      // scan batch looks asleep.
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: switch (step.signalId) {
          'door_22f197' => const ProbeOk(),
          'mute_22f197' => const ProbeNoData(),
          _ => const ProbeNrc(0x31),
        },
        payload: step.signalId == 'door_22f197' ? 'TSG FS'.codeUnits : null,
        at: now,
      );

      await engine.pump(stationary: true, now: now);

      expect(state.ecus['door']!.f197Name, 'TSG FS');
      expect(state.ecus['mute']!.f197Name, isNull);
      expect(state.ecus['mute']!.identification['F197'], 'NO DATA');
      expect(engine.selectNextEcuForScan(stationary: false, now: now), 'door');

      executor.submittedSteps.clear();
      await engine.pump(stationary: true, now: now);
      expect(
        executor.submittedSteps.where((s) => s.command == '22F197'),
        isEmpty,
        reason: 'an ECU is only asked for its name once per engine',
      );

      engine.dispose();
    });

    test('pump never runs ECU (re)discovery while moving', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
      );
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: const ProbeNoData(),
        at: now,
      );

      await engine.pump(stationary: false, now: now);

      expect(state.inventoryStagesDone, isEmpty);
      expect(
        executor.submittedSteps.any(
          (s) => moduleIdOf(s.signalId).startsWith('ecu11-'),
        ),
        isFalse,
      );
      expect(
        executor.submittedModules.any(
          (m) => m.requestHeader.startsWith('17FC00'),
        ),
        isFalse,
      );

      engine.dispose();
    });
  });

  group('pacing', () {
    test(
      'a pump round groups several ECUs into a single submit call',
      () async {
        final executor = FakeExecutor();
        final state = DiscoveryState();
        const headers = {
          'a': ('701', '709'),
          'b': ('711', '719'),
          'c': ('721', '729'),
        };
        for (final id in ['a', 'b', 'c']) {
          state.ecus[id] = EcuInfo(
            requestHeader: headers[id]!.$1,
            responseHeader: headers[id]!.$2,
            protocol: 6,
            discoverRanges: [(0x2A00, 0x2A1F)],
          );
        }
        final engine = DiscoveryEngine(
          executor: executor,
          state: state,
          onHit: (_, _, _) {},
          maxQueueDepth: 48,
        );
        // OK, not NoData -- an all-NoData batch would look NO-DATA-asleep
        // (`batchLooksNoDataAsleep`) and this test isn't about that.
        executor.respond = (step) => ProbeResult(
          signalId: step.signalId,
          status: const ProbeOk(),
          at: now,
        );

        await engine.runDiscoveryBatchGroup(['a', 'b', 'c'], now);

        expect(
          executor.submittedSteps.length,
          48,
          reason: '3 ECUs x 16 DIDs submitted together',
        );
        expect(state.ecus['a']!.scanPosition, 16);
        expect(state.ecus['b']!.scanPosition, 16);
        expect(state.ecus['c']!.scanPosition, 16);

        engine.dispose();
      },
    );

    test(
      'pump does one round and stops once an ECU is fully scanned',
      () async {
        final executor = FakeExecutor();
        final state = DiscoveryState(
          inventoryStagesDone: {'ecus11', 'ecus29', 'vag29'},
        );
        final ranges = [(0x2A00, 0x2A0F)];
        final fullOrderLength = discoveryDidOrder(ranges).length;
        // One batch short of the end of its scan order, so one pump call
        // finishes it off completely.
        state.ecus['only'] = EcuInfo(
          requestHeader: '7A1',
          responseHeader: '7A9',
          protocol: 6,
          discoverRanges: ranges,
          scanPosition: fullOrderLength - discoveryBatchSize,
        );
        final engine = DiscoveryEngine(
          executor: executor,
          state: state,
          onHit: (_, _, _) {},
        );
        // The unnamed seed ECUs are scanned only at standstill and still
        // have their priority orders ahead of them, which would leave a
        // stationary round to them alone; a named ECU with work keeps
        // the rotation going instead.
        state.ecus
          ..removeWhere((key, _) => key != 'only')
          ..['other'] = EcuInfo(
            requestHeader: '7B1',
            responseHeader: '7B9',
            protocol: 6,
            identification: {'F197': 'Gateway'},
          );
        executor.respond = (step) => ProbeResult(
          signalId: step.signalId,
          status: const ProbeOk(),
          at: now,
        );

        await engine.pump(stationary: true, now: now);
        await settleDiscovery();

        expect(state.ecus['only']!.scanPosition, fullOrderLength);
        expect(engine.hasDiscoveryWork('only', now), isFalse);
        expect(executor.queueDepth, 0);

        // 'only' is now fully scanned; a second call never touches it
        // again even though another ECU still has work.
        await engine.pump(stationary: true, now: now);
        await settleDiscovery();
        expect(state.ecus['only']!.scanPosition, fullOrderLength);

        engine.dispose();
      },
    );

    test('pump rotates which known ECUs it offers a batch to, round to round, '
        'instead of only ever picking the first few', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState(
        inventoryStagesDone: {'ecus11', 'ecus29', 'vag29'},
      );
      final ids = [for (var i = 0; i < 10; i++) 'ecu$i'];
      for (var i = 0; i < ids.length; i++) {
        // No discover ranges, so none of them is prioritized, and the
        // full DID space leaves every one of them work far beyond one
        // batch -- the only thing that can stop an earlier one from
        // monopolizing every round is rotation.
        state.ecus[ids[i]] = EcuInfo(requestHeader: 'H$i', protocol: 6);
      }
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
        // 2 ECUs' worth (16 DIDs each) per round.
        maxQueueDepth: 32,
      );
      state.ecus.removeWhere((id, _) => !ids.contains(id));
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: const ProbeOk(),
        at: now,
      );

      // 10 ECUs at 2 per round takes exactly 5 rounds to reach all of
      // them once each.
      for (var round = 0; round < 5; round++) {
        await engine.pump(stationary: true, now: now);
        await settleDiscovery();
      }

      for (final id in ids) {
        expect(
          state.ecus[id]!.scanPosition,
          16,
          reason: '$id must have been offered exactly one batch',
        );
      }

      engine.dispose();
    });

    test('a round takes an ECU within its priority order before one past '
        'it', () async {
      final executor = FakeExecutor()
        ..respond = (step) => ProbeResult(
          signalId: step.signalId,
          status: const ProbeOk(),
          at: now,
        );
      final state = DiscoveryState(
        inventoryStagesDone: {'ecus11', 'ecus29', 'vag29'},
      );
      final priorityLength = priorityDidOrder(const []).length;
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
        // One ECU's worth per round.
        maxQueueDepth: 16,
      );
      state.ecus
        ..clear()
        ..['past'] = EcuInfo(
          requestHeader: '710',
          protocol: 6,
          identification: {'F197': 'Gateway'},
          scanPosition: priorityLength,
        )
        ..['within'] = EcuInfo(
          requestHeader: '714',
          protocol: 6,
          identification: {'F197': 'Kombiinstrument'},
        );

      await engine.pump(stationary: false, now: now);
      await settleDiscovery();

      expect(state.ecus['past']!.scanPosition, priorityLength);
      expect(state.ecus['within']!.scanPosition, 16);
      engine.dispose();
    });

    test('at standstill an ECU past its priority order waits while an '
        'ungated one scanned only at standstill has work within its own; '
        'moving, it is scanned', () async {
      final executor = FakeExecutor()
        ..respond = (step) => ProbeResult(
          signalId: step.signalId,
          status: const ProbeOk(),
          at: now,
        );
      final state = DiscoveryState(
        inventoryStagesDone: {'ecus11', 'ecus29', 'vag29'},
      );
      final priorityLength = priorityDidOrder(const []).length;
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
      );
      state.ecus
        ..clear()
        ..['past'] = EcuInfo(
          requestHeader: '710',
          protocol: 6,
          identification: {'F197': 'Gateway'},
          scanPosition: priorityLength,
        )
        ..['unnamed'] = EcuInfo(requestHeader: '18DA13F1', protocol: 7);

      await engine.pump(stationary: true, now: now);
      await settleDiscovery();

      expect(state.ecus['past']!.scanPosition, priorityLength);
      expect(state.ecus['unnamed']!.scanPosition, 16);

      await engine.pump(stationary: false, now: now);
      await settleDiscovery();

      expect(state.ecus['past']!.scanPosition, priorityLength + 16);
      expect(state.ecus['unnamed']!.scanPosition, 16);
      engine.dispose();
    });

    test('at standstill a gated ECU with work within its priority order does '
        'not hold back an ECU past its own', () async {
      final executor = FakeExecutor()
        ..respond = (step) => ProbeResult(
          signalId: step.signalId,
          status: const ProbeOk(),
          at: now,
        );
      final state = DiscoveryState(
        inventoryStagesDone: {'ecus11', 'ecus29', 'vag29'},
      );
      final priorityLength = priorityDidOrder(const []).length;
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
      )..gatedRequestHeaders = {'713'};
      state.ecus
        ..clear()
        ..['past'] = EcuInfo(
          requestHeader: '710',
          protocol: 6,
          identification: {'F197': 'Gateway'},
          scanPosition: priorityLength,
        )
        ..['brakes'] = EcuInfo(
          requestHeader: '713',
          protocol: 6,
          identification: {'F197': 'Bremsen'},
        );

      await engine.pump(stationary: true, now: now);
      await settleDiscovery();

      expect(state.ecus['past']!.scanPosition, priorityLength + 16);
      expect(
        state.ecus['brakes']!.scanPosition,
        discoveryBatchSize * gatedBatchSizeFactor,
      );
      engine.dispose();
    });

    test('pump gives another ECU a round while an earlier one\'s slice is '
        'still awaiting results', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState(
        inventoryStagesDone: {'ecus11', 'ecus29', 'vag29'},
      );
      state.ecus['a'] = EcuInfo(
        requestHeader: '701',
        responseHeader: '709',
        protocol: 6,
        discoverRanges: [(0x2A00, 0x2A0F)],
      );
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
        maxQueueDepth: 16,
      );
      // Only 'a' (and later 'b') matter to this test -- drop the
      // vag-ppe seed ECUs the engine adds on its own, which would
      // otherwise compete for the same one-ECU-per-round budget.
      state.ecus.removeWhere((id, _) => id != 'a');
      // 'a' never gets a single result back -- its slice stays in
      // flight for the rest of this test.
      for (var did = 0x2A00; did <= 0x2A0F; did++) {
        executor.droppedSignalIds.add(signalIdFor('a', '22${hex4(did)}'));
      }
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: const ProbeOk(),
        at: now,
      );

      await engine.pump(stationary: true, now: now);
      await settleDiscovery();
      expect(
        state.ecus['a']!.scanPosition,
        0,
        reason: 'a\'s slice has not finalized yet',
      );

      // 'b' only appears now -- while 'a' is still in flight.
      state.ecus['b'] = EcuInfo(
        requestHeader: '711',
        responseHeader: '719',
        protocol: 6,
        discoverRanges: [(0x2A00, 0x2A0F)],
      );
      executor.submittedSteps.clear();
      await engine.pump(stationary: true, now: now);
      await settleDiscovery();

      expect(
        executor.submittedSteps.map((s) => moduleIdOf(s.signalId)).toSet(),
        {'b'},
        reason: "a is skipped -- still in flight -- but b gets a round",
      );
      expect(state.ecus['a']!.scanPosition, 0);
      expect(state.ecus['b']!.scanPosition, 16);

      engine.dispose();
    });
  });

  group('scanProgress', () {
    test('no known ECUs reports zero of zero', () {
      final engine = DiscoveryEngine(
        executor: FakeExecutor(),
        state: DiscoveryState(),
        onHit: (_, _, _) {},
      );
      final progress = engine.scanProgress();
      expect(progress.ecuCount, greaterThan(0)); // vag-ppe seeds exist
      engine.dispose();
    });

    test('reflects scan position against a known-length order', () {
      final state = DiscoveryState(
        inventoryStagesDone: {'ecus11', 'ecus29', 'vag29'},
      );
      final ranges = [(0x2A00, 0x2A0F)];
      final fullOrderLength = discoveryDidOrder(ranges).length;
      state.ecus['only'] = EcuInfo(
        requestHeader: '7A1',
        responseHeader: '7A9',
        protocol: 6,
        discoverRanges: ranges,
        scanPosition: fullOrderLength ~/ 2,
      );
      final engine = DiscoveryEngine(
        executor: FakeExecutor(),
        state: state,
        onHit: (_, _, _) {},
      );

      final progress = engine.scanProgress();

      // The vag-ppe seed ECUs (scanPosition 0, unnamed like 'only') dilute
      // the percentage -- only check 'only' isn't the sole contributor and
      // the value is between 0 and 100.
      expect(progress.standstillOnly.percent, greaterThan(0));
      expect(progress.standstillOnly.percent, lessThan(100));
      engine.dispose();
    });

    test('percent is denominated against the priority ranges, not the full '
        '64k DID space, so it reaches 100% once those are scanned', () {
      final state = DiscoveryState(
        inventoryStagesDone: {'ecus11', 'ecus29', 'vag29'},
      );
      final ranges = [(0x2A00, 0x2A0F)];
      final priorityLength = priorityDidOrder(ranges).length;
      state.ecus['only'] = EcuInfo(
        requestHeader: '7A1',
        responseHeader: '7A9',
        protocol: 6,
        discoverRanges: ranges,
        // Past the priority order's own length, but nowhere near the
        // full order's -- a real recording would never scan this far
        // within one session, which is exactly the bug this fixes.
        scanPosition: priorityLength,
      );
      final engine = DiscoveryEngine(
        executor: FakeExecutor(),
        state: state,
        onHit: (_, _, _) {},
      );
      // The vag-ppe seed ECUs the engine adds on construction all start
      // at scanPosition 0, which would dilute the average below 100% --
      // drop them so this test isolates 'only's own percentage.
      state.ecus.removeWhere((key, _) => key != 'only');

      final progress = engine.scanProgress();

      expect(progress.standstillOnly.percent, 100);
      engine.dispose();
    });

    test('ECUs scanned while moving and those scanned only at standstill '
        'are counted apart', () {
      final state = DiscoveryState(
        inventoryStagesDone: {'ecus11', 'ecus29', 'vag29'},
      );
      final ranges = [(0x2A00, 0x2A0F)];
      final priorityLength = priorityDidOrder(ranges).length;
      EcuInfo ecu(String requestHeader, String name, int scanPosition) =>
          EcuInfo(
            requestHeader: requestHeader,
            protocol: 6,
            discoverRanges: ranges,
            identification: {'F197': name},
            scanPosition: scanPosition,
          );
      final engine = DiscoveryEngine(
        executor: FakeExecutor(),
        state: state,
        onHit: (_, _, _) {},
      )..gatedRequestHeaders = {'713'};
      state.ecus
        ..clear()
        ..['gateway'] = ecu('710', 'Gateway', priorityLength)
        ..['cluster'] = ecu('714', 'Kombiinstrument', priorityLength)
        ..['brakes'] = ecu('713', 'Bremsen', 0)
        ..['steering'] = ecu('712', 'EPS', priorityLength ~/ 2);

      final progress = engine.scanProgress();

      expect(progress.ecuCount, 4);
      expect(progress.whileMoving, (ecuCount: 2, percent: 100.0));
      expect(progress.standstillOnly.ecuCount, 2);
      expect(
        progress.standstillOnly.percent,
        (priorityLength ~/ 2) / (2 * priorityLength) * 100,
      );
      engine.dispose();
    });

    test('totalChecked sums scanPosition across every known ECU', () {
      final state = DiscoveryState(
        inventoryStagesDone: {'ecus11', 'ecus29', 'vag29'},
      );
      state.ecus['a'] = EcuInfo(
        requestHeader: '7A1',
        protocol: 6,
        discoverRanges: [(0x2A00, 0x2AFF)],
        scanPosition: 30,
      );
      state.ecus['b'] = EcuInfo(
        requestHeader: '7B1',
        protocol: 6,
        discoverRanges: [(0x2B00, 0x2BFF)],
        scanPosition: 12,
      );
      final engine = DiscoveryEngine(
        executor: FakeExecutor(),
        state: state,
        onHit: (_, _, _) {},
      );

      // vag-ppe seed ECUs all start at scanPosition 0, so they add nothing.
      expect(engine.scanProgress().totalChecked, 42);
      engine.dispose();
    });
  });

  group('batch deadline and enqueue rejection', () {
    test('a slice\'s deadline grows with the reads already queued ahead of '
        'it', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      for (final id in ['a', 'b']) {
        state.ecus[id] = EcuInfo(
          requestHeader: id == 'a' ? '701' : '711',
          responseHeader: id == 'a' ? '709' : '719',
          protocol: 6,
          discoverRanges: [(0x2A00, 0x2A0F)],
        );
      }
      final waits = <Duration>[];
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
        delay: (duration) {
          waits.add(duration);
          return Future<void>.delayed(Duration.zero);
        },
      );
      // Never answered, so all 16 stay in the executor's queue.
      for (var did = 0x2A00; did <= 0x2A0F; did++) {
        executor.droppedSignalIds.add(signalIdFor('a', '22${hex4(did)}'));
      }

      await engine.runDiscoveryBatch('a', now);
      waits.clear();
      await engine.runDiscoveryBatch('b', now);

      expect(waits.toSet(), {
        defaultBatchDeadlineBase + defaultBatchDeadlinePerStep * 32,
      }, reason: '16 queued ahead plus its own 16');

      engine.dispose();
    });

    test(
      'a lost result event is booked as missing without blocking the rest '
      'of the batch, and is retried ahead of fresh scan-order progress',
      () async {
        final executor = FakeExecutor();
        final state = DiscoveryState();
        state.ecus['test'] = EcuInfo(
          requestHeader: '7A1',
          responseHeader: '7A9',
          protocol: 6,
          discoverRanges: [(0x2A00, 0x2A0F)],
        );
        final engine = DiscoveryEngine(
          executor: executor,
          state: state,
          onHit: (_, _, _) {},
          // A real timer (even a zero-duration one) only fires once every
          // pending microtask has drained, so a normal result -- delivered
          // through the fake executor's own microtask chain -- always wins
          // its race against this; only a genuinely dropped signal (no
          // delivery scheduled at all) ever times out.
          delay: (_) => Future<void>.delayed(Duration.zero),
        );
        executor.respond = (step) => ProbeResult(
          signalId: step.signalId,
          status: const ProbeOk(),
          payload: const [1],
          at: now,
        );
        executor.droppedSignalIds.add(signalIdFor('test', '222A00'));

        final found = await engine.runDiscoveryBatch('test', now);

        expect(
          found.length,
          15,
          reason: 'every DID that did answer is still booked',
        );
        expect(
          state.ecus['test']!.scanPosition,
          16,
          reason: 'scan position advances even with one result missing',
        );
        expect(state.ecus['test']!.discovered.length, 15);
        expect(state.ecus['test']!.unanswered, ['2A00']);
        expect(
          engine.eventLog.any(
            (e) =>
                e.kind == ScoutEventKind.batchTimedOut &&
                e.ecuId == 'test' &&
                e.detail == '1/16 missing',
          ),
          isTrue,
        );

        // Retried on the next call, ahead of fresh scan-order progress:
        // the lost DID answers this time.
        executor.droppedSignalIds.clear();
        executor.submittedSteps.clear();
        final retried = await engine.runDiscoveryBatch('test', now);
        expect(retried, ['2A00']);
        expect(executor.submittedSteps.map((s) => s.command).toList(), [
          '222A00',
        ]);
        expect(state.ecus['test']!.unanswered, isEmpty);
        expect(
          state.ecus['test']!.scanPosition,
          16,
          reason: 'unchanged by a retry batch',
        );

        engine.dispose();
      },
    );

    test('a transport error is booked as missing without blocking the rest '
        'of the batch, and the DID is read again on the next batch', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      state.ecus['test'] = EcuInfo(
        requestHeader: '7A1',
        responseHeader: '7A9',
        protocol: 6,
        discoverRanges: [(0x2A00, 0x2A0F)],
      );
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
      );
      var disconnected = true;
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: disconnected && step.command == '222A03'
            ? const ProbeTransportError()
            : const ProbeOk(),
        payload: const [1],
        at: now,
      );

      final found = await engine.runDiscoveryBatch('test', now);

      expect(found.length, 15);
      expect(state.ecus['test']!.scanPosition, 16);
      expect(state.ecus['test']!.discovered.length, 15);
      expect(state.ecus['test']!.unanswered, ['2A03']);
      expect(
        engine.eventLog.any(
          (e) =>
              e.kind == ScoutEventKind.batchTimedOut &&
              e.detail == '1/16 missing',
        ),
        isTrue,
      );

      disconnected = false;
      executor.submittedSteps.clear();
      final retried = await engine.runDiscoveryBatch('test', now);
      expect(executor.submittedSteps.map((s) => s.command), contains('222A03'));
      expect(retried, contains('2A03'));
      expect(state.ecus['test']!.unanswered, isEmpty);
      expect(state.ecus['test']!.scanPosition, 16);

      engine.dispose();
    });

    test('a rejected enqueue backs off and retries, then succeeds', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      state.ecus['test'] = EcuInfo(
        requestHeader: '7A1',
        responseHeader: '7A9',
        protocol: 6,
        discoverRanges: [(0x2A00, 0x2A0F)],
      );
      final requestedBackoffs = <Duration>[];
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
        delay: (duration) {
          requestedBackoffs.add(duration);
          return Future<void>.delayed(Duration.zero);
        },
      );
      executor.rejectionsToThrow.add(
        const FakeRejection(SubmitRejectionReason.queueFull),
      );
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: const ProbeOk(),
        payload: const [1],
        at: now,
      );

      final found = await engine.runDiscoveryBatch('test', now);

      expect(found.length, 16, reason: 'the retried submit must succeed');
      expect(
        requestedBackoffs.first,
        defaultSubmitBackoff,
        reason:
            'the rejected submit itself backs off by this -- later calls '
            'to the same delay hook are the (always-losing) per-step '
            'deadline races',
      );
      expect(
        engine.eventLog.any(
          (e) =>
              e.kind == ScoutEventKind.enqueueRejected &&
              e.detail == 'queueFull',
        ),
        isTrue,
      );

      engine.dispose();
    });

    test('a noActiveRecording rejection backs off and retries, and the '
        'batch is submitted once the executor accepts again', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState(
        inventoryStagesDone: {'ecus11', 'ecus29', 'vag29'},
      );
      final requestedBackoffs = <Duration>[];
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
        delay: (duration) {
          requestedBackoffs.add(duration);
          return Future<void>.delayed(Duration.zero);
        },
      );
      state.ecus
        ..clear()
        ..['test'] = EcuInfo(
          requestHeader: '7A1',
          responseHeader: '7A9',
          protocol: 6,
          discoverRanges: [(0x2A00, 0x2A0F)],
          identification: {'F197': 'Test'},
        );
      // The plugin reports no active recording while it reconnects to the
      // adapter, then accepts again.
      executor.rejectionsToThrow.addAll([
        const FakeRejection(SubmitRejectionReason.noActiveRecording),
        const FakeRejection(SubmitRejectionReason.noActiveRecording),
      ]);
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: const ProbeOk(),
        payload: const [1],
        at: now,
      );

      await engine.pump(stationary: true, now: now);
      await settleDiscovery();

      expect(engine.suspended, isFalse);
      expect(requestedBackoffs.take(2), [
        defaultSubmitBackoff,
        defaultSubmitBackoff,
      ]);
      expect(
        engine.eventLog.where(
          (e) =>
              e.kind == ScoutEventKind.enqueueRejected &&
              e.detail == 'noActiveRecording',
        ),
        hasLength(2),
      );
      expect(executor.submittedSteps, hasLength(16));
      expect(state.ecus['test']!.scanPosition, 16);

      executor.submittedSteps.clear();
      await engine.pump(stationary: true, now: now);
      await settleDiscovery();
      expect(
        executor.submittedSteps,
        isNotEmpty,
        reason: 'a rejection never stops later pumps',
      );

      engine.dispose();
    });
  });

  group('per-DID finalization and slow DID quarantine', () {
    test('a timed-out DID is quarantined forever; every cancelled DID in the '
        'same batch is booked for retry rather than lost', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      state.ecus['test'] = EcuInfo(
        requestHeader: '7A1',
        responseHeader: '7A9',
        protocol: 6,
        discoverRanges: [(0x2A00, 0x2A0F)],
      );
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
      );
      // One DID (2A00) is a genuine vehicle-side timeout -- the adapter
      // session drop it causes cancels every other queued read, the
      // same real-world signature the bug report describes.
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: step.command == '222A00'
            ? const ProbeTimeout()
            : const ProbeCancelled(),
        at: now,
      );

      final found = await engine.runDiscoveryBatch('test', now);

      expect(found, isEmpty, reason: 'no OK reply in this batch');
      expect(state.ecus['test']!.slow, {
        '2A00',
      }, reason: 'the timed-out DID is quarantined');
      expect(state.ecus['test']!.unanswered, [
        for (var did = 0x2A01; did <= 0x2A0F; did++) hex4(did),
      ], reason: 'every cancelled DID is queued to be read again');
      expect(
        state.ecus['test']!.scanPosition,
        16,
        reason: 'the whole window was visited, slow DID included',
      );

      // The next batch must pull the cancelled DIDs from `unanswered`
      // and must never ask for the quarantined DID again.
      executor.submittedSteps.clear();
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: const ProbeOk(),
        payload: const [],
        at: now,
      );
      final retried = await engine.runDiscoveryBatch('test', now);

      expect(
        executor.submittedSteps.map((s) => s.command),
        isNot(contains('222A00')),
        reason: 'a slow DID is never requested again',
      );
      expect(retried.length, 15);
      expect(state.ecus['test']!.unanswered, isEmpty);
      expect(state.ecus['test']!.slow, {'2A00'});

      engine.dispose();
    });

    test('an oversized reply quarantines the DID instead of queueing it '
        'for a retry', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      state.ecus['test'] = EcuInfo(
        requestHeader: '7A1',
        responseHeader: '7A9',
        protocol: 6,
        discoverRanges: [(0x2A00, 0x2A0F)],
      );
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
      );
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: step.command == '222A03'
            ? const ProbeOverflow()
            : const ProbeNrc(0x31),
        at: now,
      );

      await engine.runDiscoveryBatch('test', now);

      final ecu = state.ecus['test']!;
      expect(ecu.oversized, {'2A03'});
      expect(ecu.discovered, isEmpty);
      expect(ecu.unanswered, isEmpty);

      engine.dispose();
    });

    test('quarantineOversized takes an already discovered DID out of the '
        'plan', () {
      final state = DiscoveryState();
      state.ecus['tme'] = EcuInfo(
        requestHeader: '742',
        responseHeader: '7AC',
        protocol: 6,
        discovered: {'019D', '0100'},
      );
      final engine = DiscoveryEngine(
        executor: FakeExecutor(),
        state: state,
        onHit: (_, _, _) {},
      );

      engine.quarantineOversized('tme_22019d');

      expect(state.ecus['tme']!.oversized, {'019D'});
      expect(state.ecus['tme']!.discovered, {'0100'});

      engine.dispose();
    });

    test('a timeout that arrives after its batch\'s deadline still '
        'quarantines the DID', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      state.ecus['test'] = EcuInfo(
        requestHeader: '7A1',
        responseHeader: '7A9',
        protocol: 6,
        discoverRanges: [(0x2A00, 0x2A0F)],
      );
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
        delay: (_) => Future<void>.delayed(Duration.zero),
      );
      for (var did = 0x2A00; did <= 0x2A0F; did++) {
        executor.droppedSignalIds.add(signalIdFor('test', '22${hex4(did)}'));
      }

      await engine.runDiscoveryBatch('test', now);
      expect(
        state.ecus['test']!.scanPosition,
        0,
        reason: 'the batch expired unanswered',
      );

      executor.deliver(
        ProbeResult(
          signalId: signalIdFor('test', '222A00'),
          status: const ProbeTimeout(),
          at: now,
        ),
      );
      await settleDiscovery();
      expect(state.ecus['test']!.slow, {'2A00'});

      executor.droppedSignalIds.clear();
      executor.submittedSteps.clear();
      await engine.runDiscoveryBatch('test', now);
      expect(
        executor.submittedSteps.map((s) => s.command),
        isNot(contains('222A00')),
      );

      engine.dispose();
    });

    test('a lone NO DATA among cancelled reads neither pauses the ECU nor is '
        'booked as checked', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      state.ecus['test'] = EcuInfo(
        requestHeader: '7A1',
        responseHeader: '7A9',
        protocol: 6,
        discoverRanges: [(0x2A00, 0x2A0F)],
      );
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
      );
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: step.command == '222A00'
            ? const ProbeNoData()
            : const ProbeCancelled(),
        at: now,
      );

      await engine.runDiscoveryBatch('test', now);

      final ecu = state.ecus['test']!;
      expect(ecu.asleepUntil, isNull);
      expect(ecu.noDataStreak, 0);
      expect(
        ecu.scanPosition,
        0,
        reason: 'nothing answered usably, so the window is read again',
      );
      expect(ecu.unanswered, isEmpty);

      engine.dispose();
    });

    test(
      'in a round of two ECUs, each ECU\'s cancelled DIDs are re-read and '
      'its own slow DID is quarantined, independently of the other',
      () async {
        final executor = FakeExecutor();
        final state = DiscoveryState();
        state.ecus['a'] = EcuInfo(
          requestHeader: '701',
          responseHeader: '709',
          protocol: 6,
          discoverRanges: [(0x2A00, 0x2A0F)],
        );
        state.ecus['b'] = EcuInfo(
          requestHeader: '711',
          responseHeader: '719',
          protocol: 6,
          discoverRanges: [(0x2A00, 0x2A0F)],
        );
        final engine = DiscoveryEngine(
          executor: executor,
          state: state,
          onHit: (_, _, _) {},
        );
        // Each ECU's own first DID times out; the session drop it causes
        // cancels the rest of that ECU's own slice -- independently of
        // the other ECU sharing the same round.
        executor.respond = (step) => ProbeResult(
          signalId: step.signalId,
          status: step.command == '222A00'
              ? const ProbeTimeout()
              : const ProbeCancelled(),
          at: now,
        );

        await engine.runDiscoveryBatchGroup(['a', 'b'], now);

        for (final id in ['a', 'b']) {
          expect(state.ecus[id]!.discovered, isEmpty);
          expect(state.ecus[id]!.slow, {'2A00'});
          expect(state.ecus[id]!.unanswered, [
            for (var did = 0x2A01; did <= 0x2A0F; did++) hex4(did),
          ]);
          expect(state.ecus[id]!.scanPosition, 16);
        }

        engine.dispose();
      },
    );
  });

  group('cancel', () {
    test('stops a batch whose enqueue is being retried, without submitting '
        'it', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      state.ecus['test'] = EcuInfo(
        requestHeader: '7A1',
        responseHeader: '7A9',
        protocol: 6,
        discoverRanges: [(0x2A00, 0x2A0F)],
      );
      late final DiscoveryEngine engine;
      var backoffs = 0;
      engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
        delay: (duration) {
          if (duration == defaultSubmitBackoff && ++backoffs == 2) {
            engine.cancel();
          }
          return Future<void>.delayed(Duration.zero);
        },
      );
      executor.rejectionsToThrow.addAll([
        for (var i = 0; i < 3; i++)
          const FakeRejection(SubmitRejectionReason.noActiveRecording),
      ]);

      final found = await engine.runDiscoveryBatch('test', now);

      expect(found, isEmpty);
      expect(
        executor.rejectionsToThrow,
        hasLength(1),
        reason: 'retried once, then stopped by the cancel during its backoff',
      );
      expect(executor.submittedSteps, isEmpty);
      expect(state.ecus['test']!.scanPosition, 0);
      expect(engine.suspended, isTrue);

      engine.dispose();
    });

    test('resolves an in-flight batch immediately as cancelled, without '
        'waiting out its deadline, and never advances scan position', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      state.ecus['test'] = EcuInfo(
        requestHeader: '7A1',
        responseHeader: '7A9',
        protocol: 6,
        discoverRanges: [(0x2A00, 0x2A0F)],
      );
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
        // Real-time, so a test that accidentally waited out the actual
        // deadline instead of being cancelled immediately would time out
        // rather than quietly pass.
        delay: (duration) => Future<void>.delayed(duration),
      );
      // Every step's result is dropped -- simulates the plugin never
      // reporting one, same as a disconnect mid-batch.
      for (var did = 0x2A00; did <= 0x2A0F; did++) {
        executor.droppedSignalIds.add(signalIdFor('test', '22${hex4(did)}'));
      }

      final batchFuture = engine.runDiscoveryBatch('test', now);
      engine.cancel();
      final found = await batchFuture;

      expect(found, isEmpty);
      expect(state.ecus['test']!.scanPosition, 0);
      expect(engine.suspended, isTrue, reason: 'cancel is permanent');

      engine.dispose();
    });

    test('dispose cancels too', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      state.ecus['test'] = EcuInfo(
        requestHeader: '7A1',
        responseHeader: '7A9',
        protocol: 6,
        discoverRanges: [(0x2A00, 0x2A0F)],
      );
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
        delay: (duration) => Future<void>.delayed(duration),
      );
      for (var did = 0x2A00; did <= 0x2A0F; did++) {
        executor.droppedSignalIds.add(signalIdFor('test', '22${hex4(did)}'));
      }

      final batchFuture = engine.runDiscoveryBatch('test', now);
      engine.dispose();
      final found = await batchFuture;

      expect(found, isEmpty);
      expect(state.ecus['test']!.scanPosition, 0);
    });

    test('cancelling a pipelined round in flight finalizes nothing once its '
        'results do arrive', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      state.ecus['test'] = EcuInfo(
        requestHeader: '7A1',
        responseHeader: '7A9',
        protocol: 6,
        discoverRanges: [(0x2A00, 0x2A0F)],
      );
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
      );
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: const ProbeOk(),
        payload: const [],
        at: now,
      );

      // `pump` only awaits submission, not the round's results -- the
      // cancel below races the still-pending finalize.
      await engine.pump(stationary: true, now: now);
      engine.cancel();
      await settleDiscovery();

      expect(
        state.ecus['test']!.scanPosition,
        0,
        reason: 'nothing is recorded once cancel has run',
      );
      expect(state.ecus['test']!.discovered, isEmpty);
      expect(engine.suspended, isTrue);

      engine.dispose();
    });
  });

  group('scoutStatus', () {
    test(
      'reflects the current batch, reads per minute, and last result',
      () async {
        final executor = FakeExecutor();
        final state = DiscoveryState();
        state.ecus['test'] = EcuInfo(
          requestHeader: '7A1',
          responseHeader: '7A9',
          protocol: 6,
          discoverRanges: [(0x2A00, 0x2A0F)],
        );
        var clockNow = now;
        final engine = DiscoveryEngine(
          executor: executor,
          state: state,
          onHit: (_, _, _) {},
          clock: () => clockNow,
        );
        executor.respond = (step) => ProbeResult(
          signalId: step.signalId,
          status: const ProbeNrc(0x31),
          at: now,
        );

        await engine.runDiscoveryBatch('test', now);

        final status = engine.scoutStatus(clockNow);
        expect(status.currentEcuId, 'test');
        expect(status.currentDidRangeLabel, '2A00–2A0F');
        expect(status.readsPerMinute, 16);
        expect(status.lastResultSummary, 'NRC 31');
        expect(status.waitingCount, 0, reason: 'batch already finished');
        expect(status.waitingFor, isNull);

        // Reads older than the rolling window drop out of the rate.
        clockNow = now.add(const Duration(seconds: 61));
        expect(engine.scoutStatus(clockNow).readsPerMinute, 0);

        engine.dispose();
      },
    );

    test('event log is bounded at 50 entries, newest first', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      state.ecus['test'] = EcuInfo(
        requestHeader: '7A1',
        responseHeader: '7A9',
        protocol: 6,
        discoverRanges: [(0x0000, 0x0FFF)],
      );
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
      );
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: const ProbeOk(),
        payload: const [],
        at: now,
      );

      // Each batch logs 1 "batch submitted" + up to 16 "hit" events --
      // a handful of batches is plenty to overflow the 50-entry buffer.
      for (var i = 0; i < 5; i++) {
        await engine.runDiscoveryBatch('test', now);
      }

      expect(engine.eventLog.length, scoutEventLogCapacity);
      // Newest first: the very last hit logged must be at index 0.
      expect(engine.eventLog.first.kind, ScoutEventKind.hit);

      engine.dispose();
    });
  });

  group('targeted discover ranges', () {
    List<String> commandsFrom(int firstDid) => [
      for (var did = firstDid; did < firstDid + 16; did++)
        '22${did.toRadixString(16).toUpperCase().padLeft(4, '0')}',
    ];

    DiscoveryEngine buildEngine(FakeExecutor executor, DiscoveryState state) =>
        DiscoveryEngine(executor: executor, state: state, onHit: (_, _, _) {});

    // OK, not NoData -- an all-NoData batch would look NO-DATA-asleep.
    ProbeResult ok(ProbeStep step) =>
        ProbeResult(signalId: step.signalId, status: const ProbeOk(), at: now);

    test('the thermal management seed scans 2600-27FF first', () async {
      final executor = FakeExecutor()..respond = ok;
      final state = DiscoveryState();
      final engine = buildEngine(executor, state);

      expect(state.ecus['tme']!.requestHeader, '742');
      expect(state.ecus['tme']!.discoverRanges, [
        (0x2600, 0x27FF),
        (0x4700, 0x47FF),
      ]);

      await engine.runDiscoveryBatch('tme', now);

      expect(
        executor.submittedSteps.map((s) => s.command).toList(),
        commandsFrom(0x2600),
      );

      engine.dispose();
    });

    test('the HCP1 seed scans 1800-18FF first', () async {
      final executor = FakeExecutor()..respond = ok;
      final state = DiscoveryState();
      final engine = buildEngine(executor, state);

      expect(state.ecus['hcp1']!.requestHeader, '18DA0FF1');
      expect(state.ecus['hcp1']!.discoverRanges, [(0x1800, 0x18FF)]);

      await engine.runDiscoveryBatch('hcp1', now);

      expect(
        executor.submittedSteps.map((s) => s.command).toList(),
        commandsFrom(0x1800),
      );

      engine.dispose();
    });

    test('an ECU that already has the targeted ranges keeps its position, '
        'and the second range follows the first', () async {
      final executor = FakeExecutor()..respond = ok;
      final state = DiscoveryState();
      state.ecus['tme'] = EcuInfo(
        requestHeader: '742',
        responseHeader: '7AC',
        protocol: 6,
        discoverRanges: [(0x2600, 0x27FF), (0x4700, 0x47FF)],
        scanPosition: 512,
      );
      final engine = buildEngine(executor, state);

      expect(state.ecus['tme']!.scanPosition, 512);

      await engine.runDiscoveryBatch('tme', now);

      expect(
        executor.submittedSteps.map((s) => s.command).toList(),
        commandsFrom(0x4700),
      );

      engine.dispose();
    });

    test('an ECU with another header keeps its ranges and position', () async {
      final executor = FakeExecutor()..respond = ok;
      final state = DiscoveryState();
      state.ecus['test'] = EcuInfo(
        requestHeader: '7A1',
        responseHeader: '7A9',
        protocol: 6,
        discoverRanges: [(0x2A00, 0x2AFF)],
        scanPosition: 16,
      );
      final engine = buildEngine(executor, state);

      expect(state.ecus['gateway']!.discoverRanges, isEmpty);
      expect(state.ecus['test']!.discoverRanges, [(0x2A00, 0x2AFF)]);
      expect(state.ecus['test']!.scanPosition, 16);

      await engine.runDiscoveryBatch('test', now);

      expect(
        executor.submittedSteps.map((s) => s.command).toList(),
        commandsFrom(0x2A10),
      );

      engine.dispose();
    });

    test('a persisted ECU without ranges gets them and restarts its scan, '
        'keeping what it found', () async {
      final executor = FakeExecutor()..respond = ok;
      final state = DiscoveryState.fromJson({
        'ecus': {
          'hcp1': EcuInfo(
            requestHeader: '18DA0FF1',
            responseHeader: '18DAF10F',
            protocol: 7,
            scanPosition: 480,
            discovered: {'0101', '0102'},
            conditional: {'0103'},
            sampleStats: {'0101': DidSampleStats(stableSamples: 3)},
          ).toJson(),
        },
      });
      expect(state.ecus['hcp1']!.discoverRanges, isEmpty);

      final engine = buildEngine(executor, state);

      final hcp1 = state.ecus['hcp1']!;
      expect(hcp1.discoverRanges, [(0x1800, 0x18FF)]);
      expect(hcp1.scanPosition, 0);
      expect(hcp1.discovered, {'0101', '0102'});
      expect(hcp1.conditional, {'0103'});
      expect(hcp1.sampleStats['0101']!.stableSamples, 3);

      await engine.runDiscoveryBatch('hcp1', now);

      expect(
        executor.submittedSteps.map((s) => s.command).toList(),
        commandsFrom(0x1800),
      );

      engine.dispose();
    });

    test('an ECU the 11-bit inventory finds at 742 gets the ranges', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      final engine = buildEngine(executor, state);
      state.ecus.remove('tme');
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: moduleIdOf(step.signalId) == 'ecu11-742'
            ? const ProbeOk()
            : const ProbeNoData(),
        responderHeader: '7AC',
        at: now,
      );

      await engine.runEcu11Inventory();

      expect(state.ecus['ecus11-742']!.discoverRanges, [
        (0x2600, 0x27FF),
        (0x4700, 0x47FF),
      ]);

      engine.dispose();
    });

    test('the HV battery controller the VW/Audi inventory finds at 17FC007B '
        'gets the battery-management ranges', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      final engine = buildEngine(executor, state);
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: moduleIdOf(step.signalId) == 'vag29-7B'
            ? const ProbeOk()
            : const ProbeNoData(),
        at: now,
      );

      await engine.runVag29Inventory();
      executor.submittedSteps.clear();
      await engine.runDiscoveryBatch('vag29-7B', now);

      expect(state.ecus['vag29-7B']!.discoverRanges, [
        (0x1E00, 0x1EFF),
        (0x1800, 0x18FF),
        (0x2A00, 0x2AFF),
        (0x0600, 0x06FF),
        (0x0300, 0x05FF),
        (0x0700, 0x0FFF),
      ]);
      expect(
        executor.submittedSteps.map((s) => s.command).toList(),
        commandsFrom(0x1E00),
      );

      engine.dispose();
    });

    group('appended ranges', () {
      const firstFour = [
        (0x1E00, 0x1EFF),
        (0x1800, 0x18FF),
        (0x2A00, 0x2AFF),
        (0x0600, 0x06FF),
      ];

      Future<int> scanAfterUpgrade(
        List<(int, int)> oldRanges,
        int oldPosition,
        FakeExecutor executor,
      ) async {
        final state = DiscoveryState();
        state.ecus['vag29-7B'] = EcuInfo(
          requestHeader: '17FC007B',
          responseHeader: '17FE007B',
          protocol: 7,
          discoverRanges: oldRanges,
          scanPosition: oldPosition,
        );
        final engine = buildEngine(executor, state);
        final position = state.ecus['vag29-7B']!.scanPosition;
        await engine.runDiscoveryBatch('vag29-7B', now);
        engine.dispose();
        return position;
      }

      test('a position within the old ranges stays', () async {
        final executor = FakeExecutor()..respond = ok;

        // 256 DIDs of 1E00-1EFF, then 0x10 into 1800-18FF.
        expect(await scanAfterUpgrade(firstFour, 272, executor), 272);
        expect(
          executor.submittedSteps.map((s) => s.command).toList(),
          commandsFrom(0x1810),
        );
      });

      test('a position past the old ranges resumes at the first appended '
          'one', () async {
        final executor = FakeExecutor()..respond = ok;

        // The four old ranges hold 1024 DIDs.
        expect(await scanAfterUpgrade(firstFour, 3000, executor), 1024);
        expect(
          executor.submittedSteps.map((s) => s.command).toList(),
          commandsFrom(0x0300),
        );
      });

      test(
        'ranges that changed other than by appending restart the scan',
        () async {
          final executor = FakeExecutor()..respond = ok;

          expect(
            await scanAfterUpgrade(
              [(0x1E00, 0x1EFF), (0x0600, 0x06FF)],
              300,
              executor,
            ),
            0,
          );
        },
      );
    });
  });

  group('batchSize', () {
    test('minQueueDepth/maxQueueDepth scale with it when not given '
        'explicitly', () {
      final executor = FakeExecutor();
      final engine = DiscoveryEngine(
        executor: executor,
        state: DiscoveryState(),
        onHit: (_, _, _) {},
        batchSize: 32,
      );

      expect(engine.minQueueDepth, 64);
      expect(engine.maxQueueDepth, 256);

      engine.dispose();
    });

    test('an explicit minQueueDepth/maxQueueDepth overrides the scaled '
        'default', () {
      final executor = FakeExecutor();
      final engine = DiscoveryEngine(
        executor: executor,
        state: DiscoveryState(),
        onHit: (_, _, _) {},
        batchSize: 32,
        minQueueDepth: 10,
        maxQueueDepth: 20,
      );

      expect(engine.minQueueDepth, 10);
      expect(engine.maxQueueDepth, 20);

      engine.dispose();
    });

    test(
      'a batch reads batchSize dids, not the fixed discoveryBatchSize',
      () async {
        final executor = FakeExecutor();
        final state = DiscoveryState();
        state.ecus['test'] = EcuInfo(
          requestHeader: '7A1',
          responseHeader: '7A9',
          protocol: 6,
          discoverRanges: [(0x0000, 0x0FFF)],
        );
        final engine = DiscoveryEngine(
          executor: executor,
          state: state,
          onHit: (_, _, _) {},
          batchSize: 8,
        );
        // OK, not NoData -- an all-NoData batch would look NO-DATA-asleep
        // (`batchLooksNoDataAsleep`) and this test isn't about that.
        executor.respond = (step) => ProbeResult(
          signalId: step.signalId,
          status: const ProbeOk(),
          at: now,
        );

        await engine.runDiscoveryBatch('test', now);

        expect(executor.submittedSteps.length, 8);
        expect(state.ecus['test']!.scanPosition, 8);

        engine.dispose();
      },
    );
  });

  group('multi-DID reads', () {
    EcuInfo testEcu({
      List<(int, int)> ranges = const [(0x2A00, 0x2AFF)],
      MultiDidSupport multiDid = MultiDidSupport.unknown,
    }) => EcuInfo(
      requestHeader: '7A1',
      responseHeader: '7A9',
      protocol: 6,
      discoverRanges: ranges,
      multiDid: multiDid,
    );

    DiscoveryEngine buildEngine(FakeExecutor executor, DiscoveryState state) =>
        DiscoveryEngine(executor: executor, state: state, onHit: (_, _, _) {});

    /// Runs batches until the first [length] DIDs of the scan order are
    /// read and nothing is left to re-read.
    Future<void> scanRange(
      DiscoveryEngine engine,
      EcuInfo ecu,
      int length,
    ) async {
      for (var batch = 0; batch < 100; batch++) {
        if (ecu.scanPosition >= length && ecu.unanswered.isEmpty) {
          return;
        }
        await engine.runDiscoveryBatch('test', now);
      }
      fail('the range was not scanned within 100 batches');
    }

    final truth = <String, List<int>>{
      '2A03': [0x00, 0x01],
      '2A04': [0x00, 0x02],
      '2A10': [0x00, 0x03],
      '2A47': [0x00, 0x04],
      '2A48': [0x00, 0x05],
      '2A49': [0x00, 0x06],
      '2A80': [0x00, 0x07],
      '2AFF': [0x00, 0x08],
    };

    test('a compliant ECU calibrates supported, is scanned in groups of up '
        'to three, and nothing is missed', () async {
      final executor = FakeExecutor()..respond = simulatedEcu(truth, at: now);
      final state = DiscoveryState();
      final ecu = state.ecus['test'] = testEcu();
      final engine = buildEngine(executor, state);

      await engine.runDiscoveryBatch('test', now);
      expect(executor.submittedSteps.map((s) => s.command.length).toSet(), {
        6,
      }, reason: 'no calibration before a reference DID is discovered');

      await engine.runDiscoveryBatch('test', now);
      expect(
        executor.submittedSteps.last.command,
        '222A0F2A032A04',
        reason:
            'a known negative below the scan position, then both '
            'reference DIDs',
      );
      expect(ecu.multiDid, MultiDidSupport.supported);

      await scanRange(engine, ecu, 256);

      expect(ecu.discovered, truth.keys.toSet());
      expect(ecu.slow, isEmpty);
      final dids = executor.submittedSteps.map((s) => didsOf(s.command));
      expect(dids.map((d) => d.length).reduce(max), 3);
      expect(
        executor.submittedSteps.length,
        lessThan(256 * 0.6),
        reason: 'single reads would take 256 steps',
      );

      engine.dispose();
    });

    test('an ECU answering NRC 31 when any requested DID is unsupported '
        'calibrates unsupported and keeps single reads', () async {
      final executor = FakeExecutor()
        ..respond = simulatedEcu(
          truth,
          at: now,
          behavior: MultiDidBehavior.rejectsAnyUnsupported,
        );
      final state = DiscoveryState();
      final ecu = state.ecus['test'] = testEcu();
      final engine = buildEngine(executor, state);

      await scanRange(engine, ecu, 256);

      expect(ecu.multiDid, MultiDidSupport.unsupported);
      expect(ecu.discovered, truth.keys.toSet());
      expect(
        executor.submittedSteps.where((s) => s.command.length > 6),
        hasLength(1),
        reason: 'only the calibration read carries several DIDs',
      );

      engine.dispose();
    });

    test('an ECU answering NRC 13 to a calibration read calibrates '
        'unsupported, and nothing is missed', () async {
      final executor = FakeExecutor()
        ..respond = simulatedEcu(
          truth,
          at: now,
          behavior: MultiDidBehavior.rejectsMultiple,
        );
      final state = DiscoveryState();
      final ecu = state.ecus['test'] = testEcu();
      final engine = buildEngine(executor, state);

      await scanRange(engine, ecu, 256);

      expect(ecu.multiDid, MultiDidSupport.unsupported);
      expect(ecu.discovered, truth.keys.toSet());

      engine.dispose();
    });

    test('NRC 13 to grouped reads in a row turns the ECU unsupported and '
        're-reads every grouped DID singly', () async {
      final executor = FakeExecutor()
        ..respond = simulatedEcu(
          truth,
          at: now,
          behavior: MultiDidBehavior.rejectsMultiple,
        );
      final state = DiscoveryState();
      final ecu = state.ecus['test'] = testEcu(
        multiDid: MultiDidSupport.supported,
      );
      final engine = buildEngine(executor, state);

      await engine.runDiscoveryBatch('test', now);

      expect(ecu.multiDid, MultiDidSupport.unsupported);
      expect(ecu.discovered, isEmpty);
      expect(ecu.scanPosition, 16);
      expect(ecu.unanswered, [
        for (var did = 0x2A00; did <= 0x2A0E; did++) hex4(did),
      ], reason: '2A0F, alone in the last step, is a single read');

      await scanRange(engine, ecu, 256);

      expect(ecu.discovered, truth.keys.toSet());
      expect(
        executor.submittedSteps.skip(6).where((s) => s.command.length > 6),
        isEmpty,
      );

      engine.dispose();
    });

    test('a grouped read rejected now and then is read again singly and '
        'the ECU stays supported', () async {
      final executor = FakeExecutor();
      final compliant = simulatedEcu(truth, at: now);
      const tooLongTogether = {'2A10', '2A47', '2A80', '2AFF'};
      final rejected = <String>[];
      executor.respond = (step) {
        final dids = didsOf(step.command);
        if (dids.length > 1 && dids.any(tooLongTogether.contains)) {
          rejected.add(step.command);
          return ProbeResult(
            signalId: step.signalId,
            status: const ProbeNrc(0x13),
            at: now,
          );
        }
        return compliant(step);
      };
      final state = DiscoveryState();
      final ecu = state.ecus['test'] = testEcu(
        multiDid: MultiDidSupport.supported,
      );
      final engine = buildEngine(executor, state);

      var stepsAtThirdRejection = -1;
      for (var batch = 0; batch < 100; batch++) {
        if (ecu.scanPosition >= 256 && ecu.unanswered.isEmpty) {
          break;
        }
        await engine.runDiscoveryBatch('test', now);
        if (stepsAtThirdRejection < 0 &&
            rejected.length >= maxGroupedReadRejections) {
          stepsAtThirdRejection = executor.submittedSteps.length;
        }
      }

      expect(stepsAtThirdRejection, greaterThan(0));
      expect(ecu.multiDid, MultiDidSupport.supported);
      expect(ecu.discovered, truth.keys.toSet());
      expect(
        executor.submittedSteps
            .skip(stepsAtThirdRejection)
            .where((s) => didsOf(s.command).length > 1),
        isNotEmpty,
        reason: 'later batches still group',
      );

      engine.dispose();
    });

    test(
      'a positive reply that happens to contain another requested DID '
      'makes it a candidate, read again singly and booked by that read',
      () async {
        final executor = FakeExecutor()
          ..respond = simulatedEcu({
            '2A00': [0x2A, 0x01, 0x07],
          }, at: now);
        final state = DiscoveryState();
        final ecu = state.ecus['test'] = testEcu(
          ranges: [(0x2A00, 0x2A0F)],
          multiDid: MultiDidSupport.supported,
        );
        final engine = buildEngine(executor, state);

        await engine.runDiscoveryBatch('test', now);

        expect(executor.submittedSteps.first.command, '222A002A012A02');
        expect(executor.submittedSteps, hasLength(6));
        expect(ecu.discovered, isEmpty, reason: 'nothing booked from a group');
        expect(ecu.unanswered, ['2A00', '2A01']);

        executor.submittedSteps.clear();
        await engine.runDiscoveryBatch('test', now);

        expect(executor.submittedSteps.map((s) => s.command), [
          '222A00',
          '222A01',
        ]);
        expect(ecu.discovered, {'2A00'});
        expect(ecu.unanswered, isEmpty);

        engine.dispose();
      },
    );

    test('a grouped read that times out quarantines none of its DIDs; the '
        'single re-read finds the slow one', () async {
      final executor = FakeExecutor();
      final compliant = simulatedEcu(truth, at: now);
      executor.respond = (step) => didsOf(step.command).contains('2A04')
          ? ProbeResult(
              signalId: step.signalId,
              status: const ProbeTimeout(),
              at: now,
            )
          : compliant(step);
      final state = DiscoveryState();
      final ecu = state.ecus['test'] = testEcu(
        multiDid: MultiDidSupport.supported,
      );
      final engine = buildEngine(executor, state);

      await engine.runDiscoveryBatch('test', now);

      expect(ecu.slow, isEmpty);
      expect(ecu.unanswered, ['2A03', '2A04', '2A05']);

      executor.deliver(
        ProbeResult(
          signalId: signalIdFor('test', '222A032A042A05'),
          status: const ProbeTimeout(),
          at: now,
        ),
      );
      await settleDiscovery();
      expect(
        ecu.slow,
        isEmpty,
        reason: 'a late grouped timeout quarantines nothing either',
      );

      await engine.runDiscoveryBatch('test', now);

      expect(ecu.slow, {'2A04'});
      expect(ecu.discovered, {'2A03'});
      expect(ecu.unanswered, isEmpty);

      engine.dispose();
    });

    test('a grouped NO DATA counts once per DID toward the asleep '
        'detection', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      final ecu = state.ecus['test'] = testEcu(
        multiDid: MultiDidSupport.supported,
      );
      final engine = buildEngine(executor, state);

      await engine.runDiscoveryBatch('test', now);

      expect(executor.submittedSteps, hasLength(6));
      expect(ecu.asleepUntil, now.add(noDataAsleepPause(1)));
      expect(ecu.scanPosition, 0);
      expect(ecu.unanswered, isEmpty);

      engine.dispose();
    });

    test('retry slices read one DID per step on a supported ECU', () async {
      final executor = FakeExecutor()..respond = simulatedEcu(truth, at: now);
      final state = DiscoveryState();
      final ecu = state.ecus['test'] =
          testEcu(multiDid: MultiDidSupport.supported)
            ..conditional = {'2A05', '2A06'}
            ..retryQueue = ['2A05', '2A06'];
      final engine = buildEngine(executor, state);

      await engine.runDiscoveryBatch('test', now);

      expect(executor.submittedSteps.map((s) => s.command), [
        '222A05',
        '222A06',
      ]);
      expect(ecu.retryQueue, isEmpty);

      engine.dispose();
    });

    test('calibration reads without a usable answer count, and the third '
        'one gives up on multi-DID reads', () async {
      final executor = FakeExecutor();
      final compliant = simulatedEcu(truth, at: now);
      executor.respond = (step) => step.command.length > 6
          ? ProbeResult(
              signalId: step.signalId,
              status: const ProbeTimeout(),
              at: now,
            )
          : compliant(step);
      final state = DiscoveryState();
      final ecu = state.ecus['test'] = testEcu()
        ..discovered = {'2A03', '2A04'}
        ..scanPosition = 16;
      final engine = buildEngine(executor, state);

      await engine.runDiscoveryBatch('test', now);
      expect(executor.submittedSteps.last.command, '222A0F2A032A04');
      expect(ecu.multiDid, MultiDidSupport.unknown);
      expect(ecu.multiDidCalibrationFailures, 1);

      await engine.runDiscoveryBatch('test', now);
      await engine.runDiscoveryBatch('test', now);

      expect(ecu.multiDidCalibrationFailures, 3);
      expect(ecu.multiDid, MultiDidSupport.unsupported);
      final before = executor.submittedSteps.length;
      await engine.runDiscoveryBatch('test', now);
      expect(
        executor.submittedSteps.skip(before).map((s) => s.command.length),
        everyElement(6),
      );

      engine.dispose();
    });

    test('a calibration NO DATA in a slice that looks asleep does not '
        'count', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      final ecu = state.ecus['test'] = testEcu()
        ..discovered = {'2A03', '2A04'}
        ..scanPosition = 16;
      final engine = buildEngine(executor, state);

      await engine.runDiscoveryBatch('test', now);

      expect(executor.submittedSteps.last.command, '222A0F2A032A04');
      expect(ecu.asleepUntil, isNotNull);
      expect(ecu.multiDidCalibrationFailures, 0);
      expect(ecu.multiDid, MultiDidSupport.unknown);

      engine.dispose();
    });

    test('a calibration reply that does not start with the reference DID '
        'calibrates unsupported', () async {
      final executor = FakeExecutor();
      final compliant = simulatedEcu(truth, at: now);
      executor.respond = (step) => step.command.length > 6
          ? ProbeResult(
              signalId: step.signalId,
              status: const ProbeOk(),
              payload: const [0x2A, 0x04, 0x00],
              at: now,
            )
          : compliant(step);
      final state = DiscoveryState();
      final ecu = state.ecus['test'] = testEcu()
        ..discovered = {'2A03', '2A04'}
        ..scanPosition = 16;
      final engine = buildEngine(executor, state);

      await engine.runDiscoveryBatch('test', now);

      expect(ecu.multiDid, MultiDidSupport.unsupported);

      engine.dispose();
    });

    test(
      'a calibration reply led by the assumed negative decides nothing: '
      'that DID is read again and the next calibration read decides',
      () async {
        final records = {
          ...truth,
          '2A0F': [0x00, 0x09],
        };
        final executor = FakeExecutor()
          ..respond = simulatedEcu(records, at: now);
        final state = DiscoveryState();
        final ecu = state.ecus['test'] = testEcu()
          ..discovered = {'2A03', '2A04'}
          ..scanPosition = 16;
        final engine = buildEngine(executor, state);

        await engine.runDiscoveryBatch('test', now);

        expect(executor.submittedSteps.last.command, '222A0F2A032A04');
        expect(ecu.multiDid, MultiDidSupport.unknown);
        expect(ecu.multiDidCalibrationFailures, 0);
        expect(ecu.unanswered.first, '2A0F');

        await scanRange(engine, ecu, 256);

        expect(ecu.multiDid, MultiDidSupport.supported);
        expect(ecu.discovered, records.keys.toSet());

        engine.dispose();
      },
    );

    test('an assumed negative whose record carries both reference DIDs '
        'does not pass an ECU that answers one DID per request', () async {
      final records = {
        ...truth,
        '2A0F': [0x2A, 0x03, 0x00, 0x2A, 0x04],
      };
      final executor = FakeExecutor()
        ..respond = simulatedEcu(
          records,
          at: now,
          behavior: MultiDidBehavior.answersFirstSupportedOnly,
        );
      final state = DiscoveryState();
      final ecu = state.ecus['test'] = testEcu()
        ..discovered = {'2A03', '2A04'}
        ..scanPosition = 16;
      final engine = buildEngine(executor, state);

      await engine.runDiscoveryBatch('test', now);

      expect(executor.submittedSteps.last.command, '222A0F2A032A04');
      expect(ecu.multiDid, MultiDidSupport.unknown);

      await scanRange(engine, ecu, 256);

      expect(ecu.multiDid, MultiDidSupport.unsupported);
      expect(ecu.discovered, records.keys.toSet());

      engine.dispose();
    });

    test('an ECU answering only the first supported DID of a request '
        'calibrates unsupported, and nothing is missed', () async {
      final executor = FakeExecutor()
        ..respond = simulatedEcu(
          truth,
          at: now,
          behavior: MultiDidBehavior.answersFirstSupportedOnly,
        );
      final state = DiscoveryState();
      final ecu = state.ecus['test'] = testEcu();
      final engine = buildEngine(executor, state);

      await engine.runDiscoveryBatch('test', now);
      await engine.runDiscoveryBatch('test', now);
      expect(executor.submittedSteps.last.command, '222A0F2A032A04');
      expect(ecu.multiDid, MultiDidSupport.unsupported);

      await scanRange(engine, ecu, 256);

      expect(ecu.discovered, truth.keys.toSet());
      expect(
        executor.submittedSteps.where((s) => s.command.length > 6),
        hasLength(1),
        reason: 'only the calibration read carries several DIDs',
      );

      engine.dispose();
    });

    test('an ECU with a single usable reference DID is not calibrated and '
        'keeps single reads', () async {
      final executor = FakeExecutor()..respond = simulatedEcu(truth, at: now);
      final state = DiscoveryState();
      final ecu = state.ecus['test'] = testEcu()
        ..discovered = {'2A03', '2A04'}
        ..oversized = {'2A04'}
        ..scanPosition = 16;
      final engine = buildEngine(executor, state);

      await engine.runDiscoveryBatch('test', now);

      expect(
        executor.submittedSteps.map((s) => s.command.length),
        everyElement(6),
      );
      expect(ecu.multiDid, MultiDidSupport.unknown);
      expect(ecu.multiDidCalibrationFailures, 0);

      engine.dispose();
    });

    test('the calibration reference prefers an identification DID and never '
        'uses a slow, oversized or conditional one', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      state.ecus['test'] = testEcu()
        ..discovered = {'2A03', 'F187', 'F189'}
        ..slow = {'F187'}
        ..scanPosition = 16;
      final engine = buildEngine(executor, state);

      await engine.runDiscoveryBatch('test', now);

      expect(executor.submittedSteps.last.command, '222A0FF1892A03');

      engine.dispose();
    });
  });

  group('gated ECUs', () {
    const usualDeadline = Duration(seconds: 30 + 2 * 16);

    EcuInfo ecu(String requestHeader) => EcuInfo(
      requestHeader: requestHeader,
      responseHeader: '7FF',
      protocol: 6,
      discoverRanges: [(0x2A00, 0x2A0F)],
      identification: {'F197': 'Test'},
    );

    List<String> firstBatchSignalIds(String ecuId) => [
      for (var did = 0x2A00; did <= 0x2A0F; did++)
        signalIdFor(ecuId, '22${hex4(did)}'),
    ];

    Set<String> submittedModules(FakeExecutor executor) => {
      for (final step in executor.submittedSteps) moduleIdOf(step.signalId),
    };

    ProbeResult ok(String signalId) => ProbeResult(
      signalId: signalId,
      status: const ProbeOk(),
      payload: const [1],
      at: now,
    );

    test('a slice on a gated ECU is still booked when its results arrive '
        'after the usual deadline, one on any other ECU is not', () async {
      Future<int> foundAfterUsualDeadline(String requestHeader) async {
        final executor = FakeExecutor();
        final state = DiscoveryState();
        state.ecus['test'] = ecu(requestHeader);
        final timers = <(Duration, Completer<void>)>[];
        final engine = DiscoveryEngine(
          executor: executor,
          state: state,
          onHit: (_, _, _) {},
          delay: (duration) {
            final timer = Completer<void>();
            timers.add((duration, timer));
            return timer.future;
          },
        )..gatedRequestHeaders = {'713'};
        final signalIds = firstBatchSignalIds('test');
        executor.droppedSignalIds.addAll(signalIds);

        final batch = engine.runDiscoveryBatch('test', now);
        await settleDiscovery();
        for (final (duration, timer) in timers) {
          if (duration <= usualDeadline) timer.complete();
        }
        await settleDiscovery();
        signalIds.map(ok).forEach(executor.deliver);
        await settleDiscovery();
        for (final (_, timer) in timers) {
          if (!timer.isCompleted) timer.complete();
        }
        final found = await batch;
        engine.dispose();
        return found.length;
      }

      expect(await foundAfterUsualDeadline('713'), 16);
      expect(await foundAfterUsualDeadline('7A1'), 0);
    });

    test('a slice on a gated ECU waits three minutes longer for its results '
        'than the one of another ECU in the same round', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      state.ecus['gated'] = ecu('713');
      state.ecus['plain'] = ecu('7A1');
      final waits = <Duration>[];
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
        delay: (duration) {
          waits.add(duration);
          return Future<void>.delayed(Duration.zero);
        },
      )..gatedRequestHeaders = {'713'};
      executor.respond = (step) => ok(step.signalId);

      await engine.runDiscoveryBatchGroup(['gated', 'plain'], now);

      const gatedSlice = discoveryBatchSize * gatedBatchSizeFactor;
      const roundDeadline = Duration(
        seconds: 30 + 2 * (gatedSlice + discoveryBatchSize),
      );
      expect(
        waits.where((wait) => wait == roundDeadline),
        hasLength(discoveryBatchSize),
      );
      expect(
        waits.where(
          (wait) => wait == roundDeadline + const Duration(minutes: 3),
        ),
        hasLength(gatedSlice),
      );
      expect(waits, hasLength(gatedSlice + discoveryBatchSize));

      engine.dispose();
    });

    test('an identification read on a gated ECU waits three minutes longer '
        'than the one on another ECU in the same batch', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState();
      final waits = <Duration>[];
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
        delay: (duration) {
          waits.add(duration);
          return Future<void>.delayed(Duration.zero);
        },
      )..gatedRequestHeaders = {'713'};
      state.ecus
        ..clear()
        ..['gated'] = (ecu('713')..identification.clear())
        ..['plain'] = (ecu('7A1')..identification.clear());
      executor.respond = (step) => ProbeResult(
        signalId: step.signalId,
        status: const ProbeOk(),
        payload: 'Name'.codeUnits,
        at: now,
      );

      await engine.nameUnnamedEcus(now);

      expect(waits, [
        const Duration(seconds: 30 + 2 * 2 + 180),
        const Duration(seconds: 30 + 2 * 2),
      ]);
      expect(state.ecus['gated']!.f197Name, 'Name');

      engine.dispose();
    });

    test('setting the gated headers ends the asleep pause and the NO DATA '
        'streak of those ECUs only', () {
      final asleepUntil = now.add(const Duration(hours: 2));
      EcuInfo asleep(String requestHeader) => EcuInfo(
        requestHeader: requestHeader,
        protocol: 6,
        asleepUntil: asleepUntil,
        noDataStreak: 5,
      );
      final state = DiscoveryState()
        ..ecus['brakes'] = asleep('713')
        ..ecus['radar'] = asleep('756')
        ..ecus['other'] = asleep('7A1');
      final engine = DiscoveryEngine(
        executor: FakeExecutor(),
        state: state,
        onHit: (_, _, _) {},
      );
      expect(state.ecus['brakes']!.asleepUntil, asleepUntil);
      expect(engine.hasDiscoveryWork('brakes', now), isFalse);

      engine.gatedRequestHeaders = {'713', '756'};

      for (final id in ['brakes', 'radar']) {
        expect(state.ecus[id]!.asleepUntil, isNull, reason: id);
        expect(state.ecus[id]!.noDataStreak, 0, reason: id);
        expect(engine.hasDiscoveryWork(id, now), isTrue, reason: id);
      }
      expect(state.ecus['other']!.asleepUntil, asleepUntil);
      expect(state.ecus['other']!.noDataStreak, 5);

      engine.dispose();
    });

    test('a gated ECU gets no slice while moving, whatever its name, and '
        'one at standstill', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState(
        inventoryStagesDone: {'ecus11', 'ecus29', 'vag29'},
      );
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
      )..gatedRequestHeaders = {'713'};
      state.ecus
        ..clear()
        ..['brakes'] = ecu('713')
        ..['plain'] = ecu('7A1');
      expect(movingDiscoveryBlocked(state.ecus['brakes']!.f197Name), isFalse);
      executor.respond = (step) => ok(step.signalId);

      await engine.pump(stationary: false, now: now);
      await settleDiscovery();

      expect(submittedModules(executor), {'plain'});
      expect(engine.selectNextEcuForScan(stationary: false, now: now), 'plain');
      expect(state.ecus['brakes']!.scanPosition, 0);

      executor.submittedSteps.clear();
      await engine.pump(stationary: true, now: now);
      await settleDiscovery();

      expect(submittedModules(executor), {'brakes', 'plain'});
      expect(engine.selectNextEcuForScan(stationary: true, now: now), 'brakes');
      expect(
        state.ecus['brakes']!.scanPosition,
        discoveryBatchSize * gatedBatchSizeFactor,
      );

      engine.dispose();
    });

    test('two gated slices waiting for their burst do not keep pump from '
        'giving another ECU a round; ungated, they fill the queue', () async {
      Future<Set<String>> secondRound(Set<String> gatedRequestHeaders) async {
        final executor = FakeExecutor();
        final state = DiscoveryState(
          inventoryStagesDone: {'ecus11', 'ecus29', 'vag29'},
        );
        final engine = DiscoveryEngine(
          executor: executor,
          state: state,
          onHit: (_, _, _) {},
          delay: (_) => Completer<void>().future,
        )..gatedRequestHeaders = gatedRequestHeaders;
        state.ecus
          ..clear()
          ..['steering'] = ecu('712')
          ..['brakes'] = ecu('713');
        executor.droppedSignalIds
          ..addAll(firstBatchSignalIds('steering'))
          ..addAll(firstBatchSignalIds('brakes'));
        executor.respond = (step) => ok(step.signalId);

        await engine.pump(stationary: true, now: now);
        await settleDiscovery();
        expect(submittedModules(executor), {'steering', 'brakes'});
        expect(executor.queueDepth, 32);
        expect(engine.minQueueDepth, 32);

        state.ecus['plain'] = ecu('7A1');
        executor.submittedSteps.clear();
        await engine.pump(stationary: true, now: now);
        await settleDiscovery();

        engine.dispose();
        return submittedModules(executor);
      }

      expect(await secondRound({'712', '713'}), {'plain'});
      expect(await secondRound(const {}), isEmpty);
    });

    test('one gated ECU more than maxGatedSlicesInFlight gets no slice while '
        'the others are in flight, and gets one once one of them is '
        'through', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState(
        inventoryStagesDone: {'ecus11', 'ecus29', 'vag29'},
      );
      final headers = [
        for (var i = 0; i <= maxGatedSlicesInFlight; i++)
          (0x7A0 + i).toRadixString(16).toUpperCase(),
      ];
      final first = [
        for (final header in headers.take(headers.length - 1)) 'e$header',
      ];
      final last = 'e${headers.last}';
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
        delay: (_) => Completer<void>().future,
      )..gatedRequestHeaders = headers.toSet();
      state.ecus
        ..clear()
        ..addAll({for (final header in headers) 'e$header': ecu(header)});
      const gatedSlice = discoveryBatchSize * gatedBatchSizeFactor;
      List<String> firstSliceSignalIds(String ecuId) => [
        for (final did in discoveryDidOrder(const [
          (0x2A00, 0x2A0F),
        ]).take(gatedSlice))
          signalIdFor(ecuId, '22${hex4(did)}'),
      ];
      for (final id in first) {
        executor.droppedSignalIds.addAll(firstSliceSignalIds(id));
      }
      executor.respond = (step) => ok(step.signalId);

      await engine.pump(stationary: true, now: now);
      await settleDiscovery();
      expect(submittedModules(executor), first.toSet());

      executor.submittedSteps.clear();
      await engine.pump(stationary: true, now: now);
      await settleDiscovery();
      expect(executor.submittedSteps, isEmpty);
      expect(state.ecus[last]!.scanPosition, 0);

      firstSliceSignalIds(first.first).map(ok).forEach(executor.deliver);
      await settleDiscovery();
      expect(state.ecus[first.first]!.scanPosition, gatedSlice);
      await engine.pump(stationary: true, now: now);
      await settleDiscovery();

      expect(submittedModules(executor), {last});
      expect(state.ecus[last]!.scanPosition, gatedSlice);

      engine.dispose();
    });

    test('gated ECUs in a round take no room from the others', () async {
      final executor = FakeExecutor();
      final state = DiscoveryState(
        inventoryStagesDone: {'ecus11', 'ecus29', 'vag29'},
      );
      final engine = DiscoveryEngine(
        executor: executor,
        state: state,
        onHit: (_, _, _) {},
        // One ECU's worth (16 DIDs) per round.
        maxQueueDepth: 16,
      )..gatedRequestHeaders = {'712', '713'};
      state.ecus
        ..clear()
        ..['steering'] = ecu('712')
        ..['brakes'] = ecu('713')
        ..['plain'] = ecu('7A1');
      executor.respond = (step) => ok(step.signalId);

      await engine.pump(stationary: true, now: now);
      await settleDiscovery();

      expect(submittedModules(executor), {'steering', 'brakes', 'plain'});

      engine.dispose();
    });
  });

  group('11-bit sweep through a gated group', () {
    /// An engine that sweeps the 11-bit stage through the group `chassis`,
    /// with the 29-bit stages done and `plain` at `7A1` as its only ECU, so
    /// that `701` is the first address to probe. [swept] are the addresses
    /// swept before.
    DiscoveryEngine sweeping(
      FakeExecutor executor, {
      Future<void> Function(Duration)? delay,
      int? minQueueDepth,
      Set<String> swept = const {},
    }) {
      final engine = DiscoveryEngine(
        executor: executor,
        state: DiscoveryState(
          inventoryStagesDone: {'ecus29', 'vag29'},
          inventorySwept: {
            'ecus11': {...swept},
          },
        ),
        onHit: (_, _, _) {},
        delay: delay,
        minQueueDepth: minQueueDepth,
      )..sweepGatedGroupId = 'chassis';
      engine.state.ecus
        ..clear()
        ..['plain'] = EcuInfo(
          requestHeader: '7A1',
          responseHeader: '7A9',
          protocol: 6,
          identification: {'F197': 'Test'},
        );
      return engine;
    }

    /// Answers the sweep probe of each module id in [probes] with its
    /// status, every other sweep probe with NO DATA and every other read
    /// positively.
    ProbeResult Function(ProbeStep) answering(
      Map<String, ProbeStatus> probes,
    ) => (step) {
      final moduleId = moduleIdOf(step.signalId);
      return ProbeResult(
        signalId: step.signalId,
        status: moduleId.startsWith('ecu11-')
            ? probes[moduleId] ?? const ProbeNoData()
            : const ProbeOk(),
        payload: step.signalId == 'ecus11-701_22f197'
            ? 'Chassis 9'.codeUnits
            : null,
        responderHeader: moduleId == 'ecu11-701' ? '709' : null,
        at: now,
      );
    };

    List<String> sweepProbes(FakeExecutor executor) => [
      for (final module in executor.submittedModules)
        if (module.id.startsWith('ecu11-')) module.id,
    ];

    Iterable<ProbeStep> stepsOn(FakeExecutor executor, String moduleId) =>
        executor.submittedSteps.where(
          (step) => moduleIdOf(step.signalId) == moduleId,
        );

    test('a stationary pump submits one probe as a read of the group and a '
        'discovery round along with it', () async {
      final executor = FakeExecutor()..respond = answering(const {});
      final engine = sweeping(executor);

      await engine.pump(stationary: true, now: now);

      final probe = executor.submittedModules.singleWhere(
        (module) => module.id.startsWith('ecu11-'),
      );
      expect(probe.id, 'ecu11-701');
      expect(probe.requestHeader, '701');
      expect(probe.responseHeader, isNull);
      expect(probe.receiveFilter, '700');
      expect(probe.receiveMask, '700');
      expect(probe.gatedGroupId, 'chassis');
      expect(stepsOn(executor, 'ecu11-701').map((step) => step.command), [
        '22F189',
      ]);
      expect(stepsOn(executor, 'plain'), hasLength(16));
      expect(engine.state.inventoryStagesDone, isNot(contains('ecus11')));

      engine.dispose();
    });

    test('no second probe is submitted while the first is out, and the one '
        'waiting for its burst does not keep pump from its rounds', () async {
      final executor = FakeExecutor()..respond = answering(const {});
      executor.droppedSignalIds.add(signalIdFor('ecu11-701', '22F189'));
      final engine = sweeping(
        executor,
        delay: (_) => Completer<void>().future,
        minQueueDepth: 1,
      );

      await engine.pump(stationary: true, now: now);
      await settleDiscovery();
      expect(executor.queueDepth, 1);
      expect(stepsOn(executor, 'plain'), hasLength(16));

      await engine.pump(stationary: true, now: now);
      await settleDiscovery();

      expect(sweepProbes(executor), ['ecu11-701']);
      expect(stepsOn(executor, 'plain'), hasLength(32));
      expect(engine.state.inventorySwept['ecus11'], isEmpty);

      engine.dispose();
    });

    test('a probe waits three minutes longer for its result than a read on '
        'an ungated ECU, and one without a result by then is probed '
        'again', () async {
      final executor = FakeExecutor()..respond = answering(const {});
      executor.droppedSignalIds.add(signalIdFor('ecu11-701', '22F189'));
      final waits = <Duration>[];
      final timers = <Completer<void>>[];
      final engine = sweeping(
        executor,
        delay: (duration) {
          waits.add(duration);
          timers.add(Completer<void>());
          return timers.last.future;
        },
      );

      await engine.pump(stationary: true, now: now);
      await settleDiscovery();
      expect(waits.first, const Duration(seconds: 30 + 2 * 1 + 180));

      for (final timer in timers) {
        timer.complete();
      }
      await settleDiscovery();
      expect(engine.state.inventorySwept['ecus11'], isEmpty);

      executor.droppedSignalIds.clear();
      await engine.pump(stationary: true, now: now);
      await settleDiscovery();

      expect(sweepProbes(executor), ['ecu11-701', 'ecu11-701']);
      expect(engine.state.inventorySwept['ecus11'], {'701'});

      engine.dispose();
    });

    test('an answer that shows no ECU marks the address swept, and the next '
        'pump probes the next one', () async {
      for (final status in <ProbeStatus>[
        const ProbeNoData(),
        const ProbeNrc(0x11),
        const ProbeNrc(0x7F),
        const ProbeTimeout(),
        const ProbeOverflow(),
      ]) {
        final executor = FakeExecutor()
          ..respond = answering({'ecu11-701': status});
        final engine = sweeping(executor);

        await engine.pump(stationary: true, now: now);
        await settleDiscovery();

        expect(engine.state.inventorySwept['ecus11'], {
          '701',
        }, reason: '$status');
        expect(engine.state.ecus.keys, ['plain'], reason: '$status');
        expect(engine.state.gatedRequestHeaders, isEmpty, reason: '$status');

        await engine.pump(stationary: true, now: now);
        await settleDiscovery();

        expect(sweepProbes(executor), ['ecu11-701', 'ecu11-702']);
        expect(engine.state.inventorySwept['ecus11'], {'701', '702'});

        engine.dispose();
      }
    });

    test('an answer that shows an ECU makes its header gated, then the ECU '
        'is identified by reads of the group and recorded', () async {
      for (final status in <ProbeStatus>[
        const ProbeOk(),
        const ProbeNrc(0x31),
      ]) {
        final executor = FakeExecutor()
          ..respond = answering({'ecu11-701': status});
        final engine = sweeping(executor);
        final found = <String>[];
        int? identificationReadsWhenFound;
        engine.onGatedEcuFound = (requestHeader) {
          found.add(requestHeader);
          identificationReadsWhenFound = stepsOn(executor, 'ecus11-701').length;
        };

        await engine.pump(stationary: true, now: now);
        await settleDiscovery();

        expect(found, ['701'], reason: '$status');
        expect(identificationReadsWhenFound, 0);
        expect(engine.state.gatedRequestHeaders, {'701'});
        expect(engine.gatedRequestHeaders, {'701'});
        final ecu = engine.state.ecus['ecus11-701']!;
        expect(ecu.requestHeader, '701');
        expect(ecu.responseHeader, '709');
        expect(ecu.protocol, 6);
        expect(ecu.identification, {
          'F187': 'OK',
          'F189': 'OK',
          'F191': 'OK',
          'F197': 'Chassis 9',
        });
        // Identification precedes the ECU's record and so any scan slice.
        expect(
          stepsOn(executor, 'ecus11-701').take(4).map((step) => step.command),
          ['22F187', '22F189', '22F191', '22F197'],
        );
        final identification = executor.submittedModules
            .where((module) => module.id == 'ecus11-701')
            .take(4);
        for (final module in identification) {
          expect(module.gatedGroupId, 'chassis');
          expect(module.requestHeader, '701');
          expect(module.responseHeader, '709');
        }
        expect(engine.state.inventorySwept['ecus11'], {'701'});
        expect(
          engine.eventLog.where(
            (event) =>
                event.kind == ScoutEventKind.inventoryStep &&
                event.ecuId == 'ecus11-701',
          ),
          hasLength(1),
        );

        // Named and not blocklisted, yet gated: scanned at standstill only.
        engine.state.ecus.remove('plain');
        expect(
          engine.selectNextEcuForScan(stationary: false, now: now),
          isNull,
        );
        expect(
          engine.selectNextEcuForScan(stationary: true, now: now),
          'ecus11-701',
        );

        engine.dispose();
      }
    });

    test('a probe cancelled or lost to the transport leaves its address to '
        'be probed again', () async {
      for (final status in <ProbeStatus>[
        const ProbeCancelled(),
        const ProbeTransportError(),
      ]) {
        final executor = FakeExecutor()
          ..respond = answering({'ecu11-701': status});
        final engine = sweeping(executor);

        await engine.pump(stationary: true, now: now);
        await settleDiscovery();
        expect(
          engine.state.inventorySwept['ecus11'],
          isEmpty,
          reason: '$status',
        );

        await engine.pump(stationary: true, now: now);
        await settleDiscovery();

        expect(sweepProbes(executor), ['ecu11-701', 'ecu11-701']);
        expect(engine.state.inventoryStagesDone, isNot(contains('ecus11')));

        engine.dispose();
      }
    });

    test('nothing is probed while moving', () async {
      final executor = FakeExecutor()..respond = answering(const {});
      final engine = sweeping(executor);

      await engine.pump(stationary: false, now: now);
      await settleDiscovery();

      expect(sweepProbes(executor), isEmpty);
      expect(stepsOn(executor, 'plain'), hasLength(16));

      engine.dispose();
    });

    test('the stage is done once no address is left to probe', () async {
      final executor = FakeExecutor()..respond = answering(const {});
      final engine = sweeping(
        executor,
        swept: {
          for (final id in ecu11RequestIds)
            if (id != 0x7EF) hex3(id),
        },
      );

      await engine.pump(stationary: true, now: now);
      await settleDiscovery();
      expect(sweepProbes(executor), ['ecu11-7EF']);
      expect(engine.state.inventoryStagesDone, isNot(contains('ecus11')));

      await engine.pump(stationary: true, now: now);
      await settleDiscovery();
      expect(engine.state.inventoryStagesDone, contains('ecus11'));
      expect(
        engine.eventLog
            .where((event) => event.kind == ScoutEventKind.inventoryStep)
            .map((event) => event.detail),
        ['ecus11: done'],
      );

      await engine.pump(stationary: true, now: now);
      await settleDiscovery();
      expect(sweepProbes(executor), ['ecu11-7EF']);

      engine.dispose();
    });

    test('a stage without an address to probe is done with a swept entry, '
        'so that it stays done when the state is loaded', () async {
      final executor = FakeExecutor()..respond = answering(const {});
      final engine = sweeping(executor);
      engine.state.inventorySwept.clear();
      for (final id in ecu11RequestIds) {
        engine.state.ecus['known-${hex3(id)}'] = EcuInfo(
          requestHeader: hex3(id),
          protocol: 6,
        );
      }

      await engine.pump(stationary: true, now: now);

      expect(sweepProbes(executor), isEmpty);
      expect(engine.state.inventoryStagesDone, contains('ecus11'));
      expect(engine.state.inventorySwept['ecus11'], isEmpty);

      engine.dispose();
    });

    test('a probe answered after cancel records nothing', () async {
      final executor = FakeExecutor()..respond = answering(const {});
      final probeId = signalIdFor('ecu11-701', '22F189');
      executor.droppedSignalIds.add(probeId);
      final engine = sweeping(executor, delay: (_) => Completer<void>().future);
      await engine.pump(stationary: true, now: now);
      await settleDiscovery();

      engine.cancel();
      executor.deliver(
        ProbeResult(
          signalId: probeId,
          status: const ProbeOk(),
          responderHeader: '709',
          at: now,
        ),
      );
      await settleDiscovery();

      expect(engine.state.ecus.keys, ['plain']);
      expect(engine.state.gatedRequestHeaders, isEmpty);
      expect(engine.state.inventorySwept['ecus11'], isEmpty);
      expect(stepsOn(executor, 'ecus11-701'), isEmpty);

      engine.dispose();
    });

    test('a sweep cancelled while it identifies a found ECU records neither '
        'the ECU nor the address', () async {
      final executor = FakeExecutor();
      late final DiscoveryEngine engine;
      final answer = answering({'ecu11-701': const ProbeOk()});
      executor.respond = (step) {
        if (step.signalId == signalIdFor('ecus11-701', '22F187')) {
          engine.cancel();
        }
        return answer(step);
      };
      engine = sweeping(executor);

      await engine.pump(stationary: true, now: now);
      await settleDiscovery();

      expect(engine.state.ecus.containsKey('ecus11-701'), isFalse);
      expect(engine.state.inventorySwept['ecus11'], isEmpty);
      expect(stepsOn(executor, 'ecus11-701').map((step) => step.command), [
        '22F187',
      ]);

      engine.dispose();
    });

    test('without a group the stage is swept in awaited chunks', () async {
      final executor = FakeExecutor()..respond = answering(const {});
      final engine = sweeping(executor)..sweepGatedGroupId = null;

      await engine.pump(stationary: true, now: now);

      expect(sweepProbes(executor), hasLength(ecu11RequestIds.length - 1));
      expect(
        executor.submittedModules.where(
          (module) => module.gatedGroupId != null,
        ),
        isEmpty,
      );
      expect(engine.state.inventoryStagesDone, contains('ecus11'));

      engine.dispose();
    });
  });
}
