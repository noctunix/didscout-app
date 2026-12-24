import 'package:didscout_app/bridge/didscout_policy.dart';
import 'package:didscout_app/bridge/recording_controller.dart';
import 'package:didscout_app/bridge/src/recording_signals.dart'
    show tyresCommands, tyresModuleId, tyresRequestHeader, tyresResponseHeader;
import 'package:didscout_app/bridge/vag_ppe_plan_data.dart';
import 'package:didscout_app/capture/vehicle_data.dart';
import 'package:didscout_app/discovery/did_order.dart';
import 'package:didscout_app/discovery/did_stability.dart';
import 'package:didscout_app/discovery/discovery_plan.dart';
import 'package:didscout_app/discovery/discovery_state.dart';
import 'package:didscout_app/discovery/inventory.dart';
import 'package:didscout_app/settings/app_settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:obdbridge/obdbridge.dart';

void main() {
  final plan = RecordingController.buildPlanForTesting(
    settings: const AppSettings.defaultValues().copyWith(
      recordingMode: RecordingMode.scoutAndRecordKnown,
    ),
  );
  final filter = GuardedCommandFilter(DidscoutPolicy());

  test('every known profile DID is read, plus the base signals', () {
    final known = _readableProfileDids();
    // Speed, energy, range, odometer, outside temp., charging power,
    // battery temp., the BMS's 06C7/06C8/0319/0340/0588/271D, plus
    // 22F449/22F442; none of them is also a profile DID.
    expect(plan.steps.length, known + 15);
  });

  test('no module is exempt from the quiet-module backoff', () {
    expect(plan.modules.where((m) => m.exemptFromQuietBackoff), isEmpty);
  });

  test('only the fixed core steps are priority steps', () {
    final prioritised = {
      for (final s in plan.steps)
        if (s.priority) s.signalId,
    };
    expect(prioritised, {
      'module7_22f40d',
      'module6_222ab8',
      'module6_222ab6',
      'module8_22f4a6',
      'module7_22f446',
      'module6_220311',
      'vag29-7B_221e10',
      'vag29-7B_220319',
      'vag29-7B_220340',
      'vag29-7B_2206c7',
      'module6_222af7',
      'vag29-7B_220588',
      'vag29-7B_22271d',
      'vag29-7B_2206c8',
      'module7_22f449',
      'module7_22f442',
    });
    expect(plan.steps.where((s) => !s.priority), isNotEmpty);
  });

  test('the plan carries the tyre module in the chassis group and no step '
      'on it', () {
    for (final planned in [plan, RecordingController.buildPlanForTesting()]) {
      final tyres = planned.modules.singleWhere((m) => m.moduleId == 'tyres');
      expect(tyres.gatedGroupId, 'chassis');
      expect(planned.steps.where((s) => s.moduleId == 'tyres'), isEmpty);
      expect(
        planned.steps.where((s) => s.command.startsWith('2218A')),
        isEmpty,
      );
      expect(planned.steps.where((s) => s.followUpOf != null), isEmpty);
    }
  });

  test('the tyre module sets no adapter timing of its own', () {
    final tyres = plan.modules.singleWhere((m) => m.moduleId == 'tyres');
    expect(tyres.setup, [
      'ATSP6',
      'ATSH70B',
      'ATCRA775',
      'ATFCSH70B',
      'ATFCSD300000',
      'ATFCSM1',
    ]);
  });

  test('the tyre ECU as discovery seeds it adds no second tyre module, and '
      'its sensor slots never become recurring steps', () {
    final seed = vagPpeSeedEcus().singleWhere(
      (ecu) => ecu.request == tyresRequestHeader,
    );
    expect(seed.id, tyresModuleId);
    expect(seed.response, tyresResponseHeader);
    final state = DiscoveryState();
    state.ecus[seed.id] = EcuInfo(
      requestHeader: seed.request,
      responseHeader: seed.response,
      protocol: seed.protocol,
    )..discovered.addAll({'18A0', '18A1', '18A2', '18A3', '2A00'});

    for (final mode in RecordingMode.values) {
      final planned = RecordingController.buildPlanForTesting(
        settings: const AppSettings.defaultValues().copyWith(
          recordingMode: mode,
        ),
        discoveryState: state,
      );

      final tyreModules = planned.modules.where(
        (m) => m.setup.contains('ATSH$tyresRequestHeader'),
      );
      expect(tyreModules.map((m) => m.moduleId), [tyresModuleId]);
      expect(tyreModules.single.gatedGroupId, 'chassis');
      expect(
        planned.steps
            .where((s) => s.moduleId == tyresModuleId)
            .map((s) => s.signalId),
        ['tyres_222a00'],
        reason: mode.name,
      );
      expect(
        planned.steps.map((s) => s.signalId).toSet().intersection({
          ...tyresCommands.keys,
        }),
        isEmpty,
        reason: mode.name,
      );
    }
  });

  test('every tyre sensor slot is a settled DID of the tyre ECU', () {
    expect(settledDids[tyresRequestHeader], {
      for (final command in tyresCommands.values) command.substring(2),
    });
  });

  test('signal ids are unique and name a planned module', () {
    final ids = plan.steps.map((s) => s.signalId).toList();
    expect(ids.toSet().length, ids.length);
    final modules = plan.modules.map((m) => m.moduleId).toSet();
    expect(modules.length, plan.modules.length);
    for (final step in plan.steps) {
      expect(modules, contains(step.moduleId));
      expect(step.moduleId.contains('_'), isFalse);
      expect(step.signalId, startsWith('${step.moduleId}_'));
    }
  });

  test(
    'the response cap fits a full 4095-byte ISO-TP reply as adapter text',
    () {
      // First frame (6 data bytes) plus 585 consecutive frames, 25 characters
      // per printed line at most.
      expect(plan.limits.maxResponseBytes, greaterThanOrEqualTo(586 * 25));
    },
  );

  test('the outside temp. is planned once, every 60 s', () {
    final steps = plan.steps.where((s) => s.signalId == 'module7_22f446');
    expect(steps, hasLength(1));
    expect(steps.single.intervalMs, 60000);
  });

  test('a discovered hcp1 DID adds neither a second hcp1 module nor a '
      'second step for a planned DID', () {
    final state = DiscoveryState();
    state.ecus['hcp1'] = EcuInfo(
      requestHeader: '18DA0FF1',
      responseHeader: '18DAF10F',
      protocol: 7,
    )..discovered.addAll({'1801', '2A2D', '2A00'});

    final withDiscovery = RecordingController.buildPlanForTesting(
      settings: const AppSettings.defaultValues().copyWith(
        recordingMode: RecordingMode.scoutAndRecordKnown,
      ),
      discoveryState: state,
    );

    final ids = withDiscovery.steps.map((s) => s.signalId).toList();
    expect(ids.where((id) => id == 'hcp1_221801'), hasLength(1));
    expect(ids.where((id) => id == 'hcp1_222a2d'), hasLength(1));
    expect(ids, contains('hcp1_222a00'));
    expect(ids.toSet().length, ids.length);
    final moduleIds = withDiscovery.modules.map((m) => m.moduleId).toList();
    expect(moduleIds.toSet().length, moduleIds.length);
  });

  group('chassis gated group', () {
    Map<String, ObdModuleMessage> modulesOf(ObdPlanMessage plan) => {
      for (final m in plan.modules) m.moduleId: m,
    };

    test('the plan carries the group with its times and the timing of a '
        'first read', () {
      final group = plan.gatedGroups!.single;

      expect(group.groupId, 'chassis');
      expect(group.settleMs, 6000);
      expect(group.recoverMs, 47000);
      expect(group.maxOpenMs, 8000);
      expect(group.firstReadSetup, ['ATAT0', 'ATST7D']);
    });

    test('the fixed modules on the OBD ECUs shut the group, the tyre module '
        'belongs to it, the gateway and the battery management do '
        'neither', () {
      final modules = modulesOf(RecordingController.buildPlanForTesting());

      for (final id in ['module7', 'module8']) {
        expect(modules[id]!.shutsGatedGroupIds, ['chassis'], reason: id);
        expect(modules[id]!.gatedGroupId, isNull, reason: id);
      }
      expect(modules['tyres']!.gatedGroupId, 'chassis');
      expect(modules['tyres']!.shutsGatedGroupIds, isNull);
      for (final id in ['module6', 'vag29-7B']) {
        expect(modules[id]!.gatedGroupId, isNull, reason: id);
        expect(modules[id]!.shutsGatedGroupIds, isNull, reason: id);
      }
    });

    test('the profile modules get their roles by request header', () {
      final modules = modulesOf(plan);

      for (final id in ['motor-rear', 'motor-front']) {
        expect(modules[id]!.shutsGatedGroupIds, ['chassis'], reason: id);
      }
      for (final id in ['steering-column', 'airbag']) {
        expect(modules[id]!.gatedGroupId, 'chassis', reason: id);
      }
      for (final id in ['hcp1', 'cluster', 'tme']) {
        expect(modules[id]!.gatedGroupId, isNull, reason: id);
        expect(modules[id]!.shutsGatedGroupIds, isNull, reason: id);
      }
    });

    test('discovered modules get their roles by request header', () {
      EcuInfo ecu(String request, String response, int protocol) => EcuInfo(
        requestHeader: request,
        responseHeader: response,
        protocol: protocol,
      )..discovered.add('2A00');
      final state = DiscoveryState()
        ..ecus['ecus11-713'] = ecu('713', '77D', 6)
        ..ecus['ecus29-07'] = ecu('18DA07F1', '18DAF107', 7)
        ..ecus['motor-rear'] = ecu('18DA06F1', '18DAF106', 7)
        ..ecus['ecus11-7B0'] = ecu('7B0', '7B8', 6);

      final modules = modulesOf(
        RecordingController.buildPlanForTesting(discoveryState: state),
      );

      expect(modules['ecus11-713']!.gatedGroupId, 'chassis');
      expect(modules['ecus11-713']!.shutsGatedGroupIds, isNull);
      for (final id in ['ecus29-07', 'motor-rear']) {
        expect(modules[id]!.shutsGatedGroupIds, ['chassis'], reason: id);
        expect(modules[id]!.gatedGroupId, isNull, reason: id);
      }
      expect(modules['ecus11-7B0']!.gatedGroupId, isNull);
      expect(modules['ecus11-7B0']!.shutsGatedGroupIds, isNull);
    });

    test('every module names only the group the plan carries', () {
      final groupIds = {for (final g in plan.gatedGroups!) g.groupId};
      for (final module in plan.modules) {
        expect(
          groupIds,
          containsAll([?module.gatedGroupId, ...?module.shutsGatedGroupIds]),
          reason: module.moduleId,
        );
      }
    });
  });

  test('a module that keeps answering NO DATA is held back', () {
    expect(plan.limits.quietModuleBackoffMs, quietModuleBackoffMs);
    expect(
      quietModuleBackoffMs,
      lessThan(const AppSettings.defaultValues().surveyIntervalMs),
    );
  });

  test('a failure burst resyncs and keeps recording', () {
    expect(
      plan.limits.onConsecutiveFailures,
      ObdConsecutiveFailuresPolicyMessage.resyncAndContinue,
    );
  });

  test('every command passes the hard guard and the app policy', () {
    final commands = [
      ...plan.init,
      ...plan.resync,
      for (final m in plan.modules) ...m.setup,
      for (final s in plan.steps) s.command,
      for (final g in plan.gatedGroups!) ...?g.firstReadSetup,
    ];
    for (final command in commands) {
      expect(filter.check(command), isA<GuardAllowed>(), reason: command);
    }
  });

  test('the planned read rate stays well below the adapter limit', () {
    final readsPerSecond = plan.steps.fold<double>(
      0,
      (sum, s) => sum + 1000 / s.intervalMs,
    );
    expect(readsPerSecond, lessThan(plan.limits.maxReadsPerSecond * 0.7));
  });

  group('RecordingMode.scoutOnly (the default)', () {
    final scoutOnlyPlan = RecordingController.buildPlanForTesting();

    const baseSignalIds = [
      'module7_22f40d',
      'module6_222ab8',
      'module6_222ab6',
      'module8_22f4a6',
      'module7_22f446',
      'module6_220311',
      'vag29-7B_221e10',
      'vag29-7B_220319',
      'vag29-7B_220340',
      'vag29-7B_2206c7',
      'module6_222af7',
      'vag29-7B_220588',
      'vag29-7B_22271d',
      'vag29-7B_2206c8',
    ];

    test('reads only speed, energy, range, odometer, outside temp., '
        'charging power, battery temp., the 12 V battery and the BMS '
        'DIDs', () {
      expect(scoutOnlyPlan.steps.map((s) => s.signalId), baseSignalIds);
      final intervals = {
        for (final s in scoutOnlyPlan.steps) s.signalId: s.intervalMs,
      };
      expect(intervals['module6_222ab8'], 15000);
      expect(intervals['module6_222ab6'], 60000);
      expect(intervals['module8_22f4a6'], 60000);
      expect(intervals['module7_22f446'], 60000);
      expect(intervals['module6_220311'], 10000);
      expect(intervals['vag29-7B_221e10'], 30000);
      expect(intervals['vag29-7B_2206c7'], 30000);
      expect(intervals['vag29-7B_2206c8'], 30000);
      expect(intervals['vag29-7B_220319'], 30000);
      expect(intervals['vag29-7B_220340'], 30000);
      expect(intervals['module6_222af7'], 60000);
    });

    test('reads the net charge counter every 30 s, the internal state of '
        'charge every 60 s and no other vehicle data DID of the battery '
        'management as a step', () {
      final steps = {for (final s in scoutOnlyPlan.steps) s.signalId: s};
      final netCharge = steps['vag29-7B_220588']!;
      expect(netCharge.intervalMs, 30000);
      expect(netCharge.priority, isTrue);
      expect(netCharge.responseHeader, '17FE007B');
      final internalSoc = steps['vag29-7B_22271d']!;
      expect(internalSoc.command, '22271D');
      expect(internalSoc.intervalMs, 60000);
      expect(internalSoc.priority, isTrue);
      expect(internalSoc.responseHeader, '17FE007B');
      for (final did in [
        '0586',
        '0587',
        '271A',
        '2710',
        '271B',
        '2711',
        '2705',
        '2713',
        '1E0E',
        '1E0F',
        '1E33',
        '1E34',
        '1E2C',
        '1E2D',
      ]) {
        expect(steps, isNot(contains('vag29-7B_22${did.toLowerCase()}')));
      }
    });

    test(
      'every live signal the fixed plan carries for the vehicle data page is planned',
      () {
        final planned = {for (final s in scoutOnlyPlan.steps) s.signalId};
        for (final id in [
          VehicleSignalIds.speed,
          VehicleSignalIds.outsideTemp,
          VehicleSignalIds.odometer,
          VehicleSignalIds.gatewayEnergy,
          VehicleSignalIds.range,
          VehicleSignalIds.chargePower,
          VehicleSignalIds.battery12v,
          VehicleSignalIds.batteryTemp,
          VehicleSignalIds.soc0319,
          VehicleSignalIds.soc0340,
          VehicleSignalIds.chargePowerMaxRaw,
          VehicleSignalIds.netCharge,
        ]) {
          expect(planned, contains(id));
        }
      },
    );

    test('every command passes the hard guard and the app policy', () {
      final commands = [
        for (final m in scoutOnlyPlan.modules) ...m.setup,
        for (final s in scoutOnlyPlan.steps) s.command,
      ];
      expect(commands, contains('22F446'));
      for (final command in commands) {
        expect(filter.check(command), isA<GuardAllowed>(), reason: command);
      }
    });

    test('discovered hcp1 and tme DIDs are planned once, on one module '
        'each', () {
      final state = DiscoveryState();
      state.ecus['hcp1'] = EcuInfo(
        requestHeader: '18DA0FF1',
        responseHeader: '18DAF10F',
        protocol: 7,
      )..discovered.addAll({'1801', '2A00'});
      state.ecus['tme'] = EcuInfo(
        requestHeader: '742',
        responseHeader: '7AC',
        protocol: 6,
      )..discovered.addAll({'2609', '2A00'});

      final withDiscovery = RecordingController.buildPlanForTesting(
        discoveryState: state,
      );

      final ids = withDiscovery.steps.map((s) => s.signalId).toList();
      expect(ids.where((id) => id == 'hcp1_221801'), hasLength(1));
      expect(ids.where((id) => id == 'tme_222609'), hasLength(1));
      expect(ids, containsAll(['hcp1_222a00', 'tme_222a00']));
      expect(ids.toSet().length, ids.length);
      final moduleIds = withDiscovery.modules.map((m) => m.moduleId).toList();
      expect(moduleIds.where((id) => id == 'hcp1'), hasLength(1));
      expect(moduleIds.where((id) => id == 'tme'), hasLength(1));
      expect(moduleIds.toSet().length, moduleIds.length);
    });

    test('a discovered gateway DID matching a base signal is planned once', () {
      final state = DiscoveryState();
      state.ecus['gateway'] = EcuInfo(
        requestHeader: '710',
        responseHeader: '77A',
        protocol: 6,
      )..discovered.addAll({'2AB8', '2A00'});

      final withDiscovery = RecordingController.buildPlanForTesting(
        discoveryState: state,
      );

      final ids = withDiscovery.steps.map((s) => s.signalId).toList();
      expect(ids.where((id) => id == 'module6_222ab8'), hasLength(1));
      expect(ids, contains('module6_222a00'));
      expect(ids.toSet().length, ids.length);
    });

    test('a discovered battery management DID matching the battery temp. '
        'is planned once, on the fixed module', () {
      final state = DiscoveryState();
      state.ecus['vag29-7B'] = EcuInfo(
        requestHeader: '17FC007B',
        responseHeader: '17FE007B',
        protocol: 7,
      )..discovered.addAll({'1E10', '1E17'});

      final withDiscovery = RecordingController.buildPlanForTesting(
        discoveryState: state,
      );

      final ids = withDiscovery.steps.map((s) => s.signalId).toList();
      expect(ids.where((id) => id == 'vag29-7B_221e10'), hasLength(1));
      expect(ids, contains('vag29-7B_221e17'));
      final moduleIds = withDiscovery.modules.map((m) => m.moduleId).toList();
      expect(moduleIds.where((id) => id == 'vag29-7B'), hasLength(1));
    });

    test('a discovered battery management DID that is a fixed step keeps its '
        'own interval and is planned once, the others join the survey', () {
      final state = DiscoveryState();
      state.ecus['vag29-7B'] = EcuInfo(
        requestHeader: '17FC007B',
        responseHeader: '17FE007B',
        protocol: 7,
      )..discovered.addAll({'0588', '271A', '2710', '1E0E', '1E2D'});

      final withDiscovery = RecordingController.buildPlanForTesting(
        discoveryState: state,
      );

      expect(withDiscovery.steps.map((s) => s.signalId), [
        ...baseSignalIds,
        'vag29-7B_222710',
        'vag29-7B_22271a',
      ]);
      final intervals = {
        for (final s in withDiscovery.steps) s.signalId: s.intervalMs,
      };
      expect(intervals['vag29-7B_220588'], 30000);
      expect(intervals['vag29-7B_222710'], isNot(30000));
    });

    test("a fixed step's DID found under another ECU id is not read twice", () {
      EcuInfo ecu(
        String request,
        String response,
        int protocol,
        Set<String> dids,
      ) => EcuInfo(
        requestHeader: request,
        responseHeader: response,
        protocol: protocol,
      )..discovered.addAll(dids);
      final state = DiscoveryState()
        ..ecus['ecus29-04'] = ecu('18DA04F1', '18DAF104', 7, {'F40D', 'F446'})
        ..ecus['motor-rear'] = ecu('18DA06F1', '18DAF106', 7, {'F4A6'})
        ..ecus['ecus11-710'] = ecu('710', '77A', 6, {'2AB6', '2AB8', '0311'})
        ..ecus['ecus29-7B'] = ecu('17FC007B', '17FE007B', 7, {
          '1E10',
          '1E0E',
          '1E2D',
          '1E33',
          '0588',
        });

      final withDiscovery = RecordingController.buildPlanForTesting(
        discoveryState: state,
      );

      expect(withDiscovery.steps.map((s) => s.signalId), baseSignalIds);
    });

    test('plans only the fixed modules', () {
      final moduleIds = scoutOnlyPlan.modules.map((m) => m.moduleId).toSet();
      expect(moduleIds, {'module7', 'module8', 'module6', 'vag29-7B', 'tyres'});
    });

    test('adds discovered DIDs when keepSamplingFoundDids is on', () {
      final state = DiscoveryState();
      state.ecus['ecus11-7B0'] = EcuInfo(
        requestHeader: '7B0',
        responseHeader: '7B8',
        protocol: 6,
      )..discovered.add('2A00');

      final withDiscovery = RecordingController.buildPlanForTesting(
        discoveryState: state,
      );

      expect(
        withDiscovery.steps.map((s) => s.signalId),
        containsAll(['module7_22f40d', 'ecus11-7B0_222a00']),
      );
    });

    test('a discovered DID that kept one value is sampled at the stable '
        'interval', () {
      final state = DiscoveryState();
      state.ecus['ecus11-7B0'] =
          EcuInfo(requestHeader: '7B0', responseHeader: '7B8', protocol: 6)
            ..discovered.addAll(['2A00', '2A01', 'F187'])
            ..sampleStats['2A00'] = DidSampleStats(
              lastPayloadHash: 1,
              stableSamples: stableSampleCount,
              stableRecordings: stableRecordingCount,
            );

      final withDiscovery = RecordingController.buildPlanForTesting(
        discoveryState: state,
      );

      final intervals = {
        for (final s in withDiscovery.steps) s.signalId: s.intervalMs,
      };
      expect(intervals['ecus11-7B0_222a00'], stableDidIntervalMs);
      expect(intervals['ecus11-7B0_22f187'], stableDidIntervalMs);
      expect(
        intervals['ecus11-7B0_222a01'],
        const AppSettings.defaultValues().surveyIntervalMs,
      );
    });

    test('omits discovered DIDs when keepSamplingFoundDids is off', () {
      final state = DiscoveryState();
      state.ecus['ecus11-7B0'] = EcuInfo(
        requestHeader: '7B0',
        responseHeader: '7B8',
        protocol: 6,
      )..discovered.add('2A00');

      final withoutDiscovery = RecordingController.buildPlanForTesting(
        settings: const AppSettings.defaultValues().copyWith(
          keepSamplingFoundDids: false,
        ),
        discoveryState: state,
      );

      expect(withoutDiscovery.steps.map((s) => s.signalId), baseSignalIds);
    });
  });

  group('scout speed settings', () {
    test('the speed step interval follows speedPollIntervalS', () {
      final customPlan = RecordingController.buildPlanForTesting(
        settings: const AppSettings.defaultValues().copyWith(
          speedPollIntervalS: 25,
        ),
      );

      final speedStep = customPlan.steps.firstWhere(
        (s) => s.signalId == 'module7_22f40d',
      );
      expect(speedStep.intervalMs, 25000);
    });

    test('init and resync end in a 100 ms ATST by default', () {
      final defaultPlan = RecordingController.buildPlanForTesting();

      expect(defaultPlan.init.last, 'ATST19');
      expect(defaultPlan.resync.last, 'ATST19');
      expect(defaultPlan.init.where((c) => c.startsWith('ATST')), hasLength(1));
    });

    test('an ATST command is appended to init and resync after the existing '
        'formatting commands when set', () {
      final customPlan = RecordingController.buildPlanForTesting(
        settings: const AppSettings.defaultValues().copyWith(
          adapterResponseTimeoutMs: 200,
        ),
      );

      expect(customPlan.init.last, 'ATST32');
      expect(customPlan.resync.last, 'ATST32');
      expect(customPlan.init.length, greaterThan(1));
    });
  });

  group('survey load budget', () {
    List<String> didsFrom(int first, int count) => [
      for (var did = first; did < first + count; did++)
        did.toRadixString(16).toUpperCase().padLeft(4, '0'),
    ];

    Map<String, int> intervalsOf(ObdPlanMessage plan) => {
      for (final s in plan.steps) s.signalId: s.intervalMs,
    };

    DiscoveryState stateWith(List<String> dids) => DiscoveryState()
      ..ecus['ecus11-7B0'] = (EcuInfo(
        requestHeader: '7B0',
        responseHeader: '7B8',
        protocol: 6,
      )..discovered.addAll(dids));

    test('a plan with many survey reads stretches the survey interval, '
        'leaving fixed and stable reads alone', () {
      // F187 is an identification DID and so stable.
      final state = stateWith([...didsFrom(0x2000, 1000), 'F187']);

      final stretched = intervalsOf(
        RecordingController.buildPlanForTesting(discoveryState: state),
      );

      // 1000 reads x 150 ms (one BLE read; 8 reads/s would allow 125 ms)
      // may take what the stable read's 150 ms per 30 min leaves of 15 % of
      // the read time: 150000 ms / (0.15 - 150 / 1800000), rounded up.
      const expectedSurveyMs = 1000556;
      expect(stretched['ecus11-7B0_222000'], expectedSurveyMs);
      expect(stretched['ecus11-7B0_2223e7'], expectedSurveyMs);
      expect(stretched['ecus11-7B0_22f187'], stableDidIntervalMs);
      final fixed = intervalsOf(RecordingController.buildPlanForTesting());
      for (final MapEntry(key: signalId, value: intervalMs) in fixed.entries) {
        expect(stretched[signalId], intervalMs, reason: signalId);
      }
    });

    test('a slower read cap stretches by its own read spacing', () {
      final plan = RecordingController.buildPlanForTesting(
        settings: const AppSettings.defaultValues().copyWith(
          maxReadsPerSecond: 2,
        ),
        discoveryState: stateWith(didsFrom(0x2000, 1000)),
      );

      // 1000 reads x 500 ms / 0.15, rounded up.
      expect(intervalsOf(plan)['ecus11-7B0_222000'], 3333334);
    });

    test(
      'a discovered DID that carries the vehicle number is never planned',
      () {
        final plan = RecordingController.buildPlanForTesting(
          discoveryState: stateWith(['2C55', '2C56', '0232', 'F190']),
        );

        expect(
          {
            for (final step in plan.steps)
              if (step.moduleId == 'ecus11-7B0') step.signalId,
          },
          {'ecus11-7B0_222c56'},
        );
      },
    );

    test('a stable DID never drops below the stable interval, and follows '
        'a survey interval stretched beyond it', () {
      final plan = RecordingController.buildPlanForTesting(
        discoveryState: stateWith([...didsFrom(0x4000, 5000), 'F187']),
      );

      // 5001 reads x 150 ms / 0.15, past the stable interval's 30 min.
      expect(intervalsOf(plan)['ecus11-7B0_224000'], 5001000);
      expect(intervalsOf(plan)['ecus11-7B0_22f187'], 5001000);
    });

    test('stable reads sharing a stretched survey interval count towards '
        'the budget like any other read', () {
      final stable = didsFrom(0x3000, 1500);
      final state = stateWith([...didsFrom(0x2000, 1500), ...stable]);
      for (final did in stable) {
        state.ecus['ecus11-7B0']!.sampleStats[did] = DidSampleStats(
          lastPayloadHash: 1,
          stableSamples: stableSampleCount,
          stableRecordings: stableRecordingCount,
        );
      }

      final intervals = intervalsOf(
        RecordingController.buildPlanForTesting(discoveryState: state),
      );

      // 3000 reads x 150 ms / 0.15.
      expect(intervals['ecus11-7B0_222000'], 3000000);
      expect(intervals['ecus11-7B0_223000'], 3000000);
    });

    test('a plan with few survey reads keeps the configured interval', () {
      final settings = const AppSettings.defaultValues().copyWith(
        surveyIntervalMinutes: 7,
        recordingMode: RecordingMode.scoutAndRecordKnown,
      );
      final intervals = intervalsOf(
        RecordingController.buildPlanForTesting(
          settings: settings,
          discoveryState: stateWith(didsFrom(0x2000, 10)),
        ),
      );

      expect(intervals['module6_222a04'], settings.surveyIntervalMs);
      expect(intervals['ecus11-7B0_222000'], settings.surveyIntervalMs);
    });
  });

  group('survey round start', () {
    List<String> surveyOrder(int earlierRecordings) {
      final state = DiscoveryState(
        learnedRecordings: {
          for (var i = 0; i < earlierRecordings; i++) 'recording-$i',
        },
      );
      state.ecus['ecus11-7B0'] =
          EcuInfo(requestHeader: '7B0', responseHeader: '7B8', protocol: 6)
            ..discovered.addAll([
              for (var did = 0x2000; did < 0x2000 + 1000; did++)
                did.toRadixString(16).toUpperCase(),
            ]);
      return [
        for (final step in RecordingController.buildPlanForTesting(
          discoveryState: state,
        ).steps)
          if (step.signalId.startsWith('ecus11-7B0_')) step.signalId,
      ];
    }

    test('the first recording reads the survey in plan order', () {
      final order = surveyOrder(0);

      expect(order, hasLength(1000));
      expect(order.first, 'ecus11-7B0_222000');
      expect(order.last, 'ecus11-7B0_2223e7');
    });

    test('each further recording starts 0.618 of the round further on and '
        'wraps around', () {
      final second = surveyOrder(1);
      final third = surveyOrder(2);

      // 0x2000 + 618 and, for 2 x 0.618 = 1.236, 0x2000 + 236.
      expect(second.first, 'ecus11-7B0_22226a');
      expect(second.last, 'ecus11-7B0_222269');
      expect(third.first, 'ecus11-7B0_2220ec');
      expect(second[1000 - 618], 'ecus11-7B0_222000');
      expect(second.toSet(), surveyOrder(0).toSet());
    });
  });

  group('RecordingMode.scoutAndRecordKnown', () {
    test('omits discovered DIDs when keepSamplingFoundDids is off', () {
      final state = DiscoveryState();
      state.ecus['ecus11-7B0'] = EcuInfo(
        requestHeader: '7B0',
        responseHeader: '7B8',
        protocol: 6,
      )..discovered.add('2A00');

      final withoutDiscovery = RecordingController.buildPlanForTesting(
        settings: const AppSettings.defaultValues().copyWith(
          recordingMode: RecordingMode.scoutAndRecordKnown,
          keepSamplingFoundDids: false,
        ),
        discoveryState: state,
      );

      final known = _readableProfileDids();
      expect(withoutDiscovery.steps, hasLength(known + 15));
      expect(
        withoutDiscovery.steps.map((s) => s.signalId),
        isNot(contains('ecus11-7B0_222a00')),
      );
    });
  });

  group('grouped battery management reads', () {
    final groupedOn = const AppSettings.defaultValues().copyWith(
      groupBmsReads: true,
    );
    const bmsSingleIds = [
      'vag29-7B_221e10',
      'vag29-7B_220319',
      'vag29-7B_220340',
      'vag29-7B_2206c7',
      'vag29-7B_220588',
      'vag29-7B_2206c8',
    ];

    DiscoveryState bmsState(MultiDidSupport support, {String id = 'vag29-7B'}) {
      final state = DiscoveryState();
      state.ecus[id] = EcuInfo(
        requestHeader: '17FC007B',
        responseHeader: '17FE007B',
        protocol: 7,
        multiDid: support,
      );
      return state;
    }

    List<(String, String, int, bool, String?)> shapeOf(ObdPlanMessage plan) => [
      for (final s in plan.steps)
        (s.signalId, s.command, s.intervalMs, s.priority, s.responseHeader),
    ];

    final today = shapeOf(RecordingController.buildPlanForTesting());

    test('stay single reads while the setting is off', () {
      final plan = RecordingController.buildPlanForTesting(
        discoveryState: bmsState(MultiDidSupport.supported),
      );

      expect(shapeOf(plan), today);
    });

    test('stay single reads while discovery has not calibrated the ECU', () {
      for (final state in [
        DiscoveryState(),
        bmsState(MultiDidSupport.unknown),
        bmsState(MultiDidSupport.unsupported),
      ]) {
        final plan = RecordingController.buildPlanForTesting(
          settings: groupedOn,
          discoveryState: state,
        );

        expect(shapeOf(plan), today);
      }
    });

    test('become two priority requests of three DIDs once supported', () {
      final plan = RecordingController.buildPlanForTesting(
        settings: groupedOn,
        discoveryState: bmsState(MultiDidSupport.supported),
      );

      final bms = [
        for (final s in plan.steps)
          if (s.moduleId == 'vag29-7B') s,
      ];
      expect(
        [for (final s in bms) s.signalId],
        [
          'vag29-7B_22271d',
          'vag29-7B_221e1003190340',
          'vag29-7B_2206c7058806c8',
        ],
        reason:
            'the internal state of charge has no step to share a '
            'request with at its interval',
      );
      expect(
        [for (final s in bms) s.command],
        ['22271D', '221E1003190340', '2206C7058806C8'],
      );
      for (final step in bms) {
        expect(step.intervalMs, step.command == '22271D' ? 60000 : 30000);
        expect(step.priority, isTrue);
        expect(step.responseHeader, '17FE007B');
      }
      final ids = plan.steps.map((s) => s.signalId).toList();
      expect(ids.toSet().intersection(bmsSingleIds.toSet()), isEmpty);
      expect(ids.toSet(), hasLength(ids.length));
      expect(plan.steps, hasLength(today.length - 4));
    });

    test('leave every other step as it is', () {
      final plan = RecordingController.buildPlanForTesting(
        settings: groupedOn,
        discoveryState: bmsState(MultiDidSupport.supported),
      );

      expect(
        shapeOf(plan).where((s) => !s.$1.startsWith('vag29-7B_')).toList(),
        today.where((s) => !s.$1.startsWith('vag29-7B_')).toList(),
      );
    });

    test('find the ECU by its request header under another id', () {
      final plan = RecordingController.buildPlanForTesting(
        settings: groupedOn,
        discoveryState: bmsState(MultiDidSupport.supported, id: 'ecus29-7B'),
      );

      expect(
        plan.steps.map((s) => s.command),
        containsAll(['221E1003190340', '2206C7058806C8']),
      );
    });

    test('are not planned again as single reads of known or discovered '
        'DIDs', () {
      final state = bmsState(MultiDidSupport.supported)
        ..ecus['vag29-7B']!.discovered.addAll({'0319', '06C8', '1E10', '2222'});
      final plan = RecordingController.buildPlanForTesting(
        settings: groupedOn.copyWith(
          recordingMode: RecordingMode.scoutAndRecordKnown,
        ),
        discoveryState: state,
      );

      final ids = plan.steps.map((s) => s.signalId).toList();
      expect(ids.toSet().intersection(bmsSingleIds.toSet()), isEmpty);
      expect(ids, contains('vag29-7B_222222'));
      expect(ids.toSet(), hasLength(ids.length));
    });

    test('pass the hard guard and the app policy', () {
      final plan = RecordingController.buildPlanForTesting(
        settings: groupedOn,
        discoveryState: bmsState(MultiDidSupport.supported),
      );

      final commands = [
        ...plan.init,
        for (final m in plan.modules) ...m.setup,
        for (final s in plan.steps) s.command,
      ];
      for (final command in commands) {
        expect(filter.check(command), isA<GuardAllowed>(), reason: command);
      }
    });
  });
}

/// The profile DIDs a plan reads: all but those no generic read may request.
int _readableProfileDids() => vagPpeModules.fold<int>(
  0,
  (n, m) =>
      n + m.dids.where((d) => !isUnreadableDid(d.did.toUpperCase())).length,
);
