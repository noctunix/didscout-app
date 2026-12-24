import 'dart:convert';
import 'dart:io';

import 'package:didscout_app/discovery/discovery_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('DiscoveryState persistence', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('discovery_state_test');
    });

    tearDown(() {
      tempDir.deleteSync(recursive: true);
    });

    test('loading a missing file yields a fresh empty state', () async {
      final state = await DiscoveryState.loadFromFile(
        File('${tempDir.path}/no-such-file.json'),
      );
      expect(state.ecus, isEmpty);
      expect(state.inventoryStagesDone, isEmpty);
      expect(state.lastRediscoveryTime, isNull);
    });

    test(
      'loading a corrupt file yields a fresh empty state rather than throwing',
      () async {
        final file = File('${tempDir.path}/corrupt.json')
          ..writeAsStringSync('not json');
        final state = await DiscoveryState.loadFromFile(file);
        expect(state.ecus, isEmpty);
      },
    );

    test('a full round trip preserves every field', () async {
      final original = DiscoveryState(
        inventoryStagesDone: {'ecus11', 'ecus29'},
        inventorySwept: {
          'ecus11': {'7A2', '7A3'},
          'ecus29': {},
          'vag29': {'00'},
        },
        gatedRequestHeaders: {'7A1', '7B2'},
        lastRediscoveryTime: DateTime.utc(2026, 10, 28, 9, 30),
        learnedRecordings: {'session-a'},
        experimentCompletions: {'door-driver': 2, 'lights': 1},
      );
      original.ecus['ecus11-7A1'] = EcuInfo(
        requestHeader: '7A1',
        responseHeader: '7A9',
        protocol: 6,
        discoverRanges: [(0x2A00, 0x2AFF)],
        identification: {'F187': 'OK', 'F197': 'Gateway'},
        scanPosition: 48,
        discovered: {'2A04', '2A15'},
        conditional: {'2A26'},
        retryQueue: ['2A26'],
        asleepUntil: DateTime.utc(2026, 10, 28, 9, 31),
        noDataStreak: 3,
        unanswered: ['2A05'],
        slow: {'2A06'},
        oversized: {'2A07'},
        multiDid: MultiDidSupport.supported,
        multiDidCalibrationFailures: 2,
        sampleStats: {
          '2A04': DidSampleStats(
            lastPayloadHash: 0xDEADBEEF,
            stableSamples: 12,
            stableRecordings: 3,
            everChanged: true,
          ),
        },
      );
      original.ecus['ecus29-04'] = EcuInfo(
        requestHeader: '18DA04F1',
        responseHeader: '18DAF104',
        protocol: 7,
      );

      final file = File('${tempDir.path}/vehicle-a6.json');
      await original.saveToFile(file);
      final loaded = await DiscoveryState.loadFromFile(file);

      expect(loaded.inventoryStagesDone, original.inventoryStagesDone);
      expect(loaded.inventorySwept, {
        'ecus11': {'7A2', '7A3'},
        'ecus29': <String>{},
        'vag29': {'00'},
      });
      expect(loaded.gatedRequestHeaders, {'7A1', '7B2'});
      expect(loaded.lastRediscoveryTime, original.lastRediscoveryTime);
      expect(loaded.ecus.keys.toSet(), original.ecus.keys.toSet());

      final gateway = loaded.ecus['ecus11-7A1']!;
      expect(gateway.requestHeader, '7A1');
      expect(gateway.responseHeader, '7A9');
      expect(gateway.protocol, 6);
      expect(gateway.discoverRanges, [(0x2A00, 0x2AFF)]);
      expect(gateway.identification, {'F187': 'OK', 'F197': 'Gateway'});
      expect(gateway.scanPosition, 48);
      expect(gateway.discovered, {'2A04', '2A15'});
      expect(gateway.conditional, {'2A26'});
      expect(gateway.retryQueue, ['2A26']);
      expect(gateway.asleepUntil, DateTime.utc(2026, 10, 28, 9, 31));
      expect(gateway.noDataStreak, 3);
      expect(gateway.unanswered, ['2A05']);
      expect(gateway.slow, {'2A06'});
      expect(gateway.oversized, {'2A07'});
      expect(gateway.multiDid, MultiDidSupport.supported);
      expect(gateway.multiDidCalibrationFailures, 2);
      final stats = gateway.sampleStats['2A04']!;
      expect(stats.lastPayloadHash, 0xDEADBEEF);
      expect(stats.stableSamples, 12);
      expect(stats.stableRecordings, 3);
      expect(stats.everChanged, isTrue);
      expect(loaded.learnedRecordings, {'session-a'});
      expect(loaded.experimentCompletions, {'door-driver': 2, 'lights': 1});
      expect(gateway.f197Name, 'Gateway');

      final other = loaded.ecus['ecus29-04']!;
      expect(other.responseHeader, '18DAF104');
      expect(other.asleepUntil, isNull);
      expect(other.multiDid, MultiDidSupport.unknown);
      expect(other.multiDidCalibrationFailures, 0);
    });

    test('a state saved without experiment completions loads with none', () {
      final loaded = DiscoveryState.fromJson({'ecus': <String, dynamic>{}});

      expect(loaded.experimentCompletions, isEmpty);
    });

    test(
      'an ECU saved before unanswered/slow existed loads with both empty',
      () {
        final loaded = DiscoveryState.fromJson({
          'ecus': {
            'gateway': {
              'requestHeader': '710',
              'responseHeader': '77A',
              'protocol': 6,
              'scanPosition': 48,
            },
          },
        });

        final gateway = loaded.ecus['gateway']!;
        expect(gateway.unanswered, isEmpty);
        expect(gateway.slow, isEmpty);
      },
    );

    test('unsupported saved under older multi-DID rules loads as unknown '
        'to be calibrated again, supported is kept', () {
      Map<String, dynamic> saved(String support) => {
        'requestHeader': '7A1',
        'protocol': 6,
        'multiDid': support,
        'multiDidCalibrationFailures': 3,
      };
      final ecus = {
        'given-up': saved('unsupported'),
        'grouped': saved('supported')..['requestHeader'] = '7A2',
      };

      final older = DiscoveryState.fromJson({'ecus': ecus});
      final current = DiscoveryState.fromJson(
        jsonDecode(jsonEncode({...DiscoveryState().toJson(), 'ecus': ecus}))
            as Map<String, dynamic>,
      );

      expect(older.ecus['given-up']!.multiDid, MultiDidSupport.unknown);
      expect(older.ecus['given-up']!.multiDidCalibrationFailures, 0);
      expect(older.ecus['grouped']!.multiDid, MultiDidSupport.supported);
      expect(current.ecus['given-up']!.multiDid, MultiDidSupport.unsupported);
      expect(current.ecus['given-up']!.multiDidCalibrationFailures, 3);
    });

    test('an ECU saved before multi-DID calibration existed loads as '
        'unknown, and so does an unrecognised value', () {
      final loaded = DiscoveryState.fromJson({
        'ecus': {
          'gateway': {
            'requestHeader': '710',
            'responseHeader': '77A',
            'protocol': 6,
          },
          'other': {
            'requestHeader': '7A1',
            'protocol': 6,
            'multiDid': 'sometimes',
          },
        },
      });

      for (final ecu in loaded.ecus.values) {
        expect(ecu.multiDid, MultiDidSupport.unknown);
        expect(ecu.multiDidCalibrationFailures, 0);
      }
    });

    test('a persisted phantom 0x700 ECU is dropped on load', () async {
      final original = DiscoveryState(
        inventoryStagesDone: {'ecus11'},
        inventorySwept: {'ecus11': {}},
      );
      original.ecus['ecus11-700'] = EcuInfo(
        requestHeader: '700',
        responseHeader: '77A',
        protocol: 6,
        scanPosition: 645,
        discovered: {'2A04'},
      );
      original.ecus['gateway'] = EcuInfo(
        requestHeader: '710',
        responseHeader: '77A',
        protocol: 6,
      );

      final file = File('${tempDir.path}/vehicle-a6.json');
      await original.saveToFile(file);
      final loaded = await DiscoveryState.loadFromFile(file);

      expect(loaded.ecus.keys, ['gateway']);
      expect(loaded.inventoryStagesDone, {'ecus11'});
    });

    test('a persisted tyre ECU is kept on load, one stored by a sweep under '
        'the seed id', () {
      Map<String, dynamic> tyreEcu() => {
        'requestHeader': '70B',
        'responseHeader': '775',
        'protocol': 6,
        'scanPosition': 32,
        'discovered': ['F187'],
      };
      const gateway = {
        'requestHeader': '710',
        'responseHeader': '77A',
        'protocol': 6,
      };

      final seeded = DiscoveryState.fromJson({
        'ecus': {'tyres': tyreEcu(), 'gateway': gateway},
      });
      final swept = DiscoveryState.fromJson({
        'ecus': {'ecus11-70B': tyreEcu(), 'gateway': gateway},
      });

      for (final state in [seeded, swept]) {
        expect(state.ecus.keys, ['tyres', 'gateway']);
        expect(state.ecus['tyres']!.scanPosition, 32);
        expect(state.ecus['tyres']!.discovered, {'F187'});
      }
    });

    test('a stage marked done without a swept entry is un-marked on load, '
        'one with an entry stays done', () {
      final state = DiscoveryState.fromJson({
        'inventoryRulesVersion': inventoryRulesVersion,
        'inventoryStagesDone': ['ecus11', 'ecus29', 'vag29'],
        'inventorySwept': {
          'ecus29': ['04', '05'],
        },
      });

      expect(state.inventoryStagesDone, {'ecus29'});
      expect(state.inventorySwept, {
        'ecus29': {'04', '05'},
      });
    });

    test('a state saved under older inventory rules loads with no stage done '
        'and nothing swept but its ECUs intact, a current one keeps all '
        'three', () {
      final saved = {
        'ecus': {
          'ecus11-7A1': {
            'requestHeader': '7A1',
            'responseHeader': '7A9',
            'protocol': 6,
            'scanPosition': 48,
            'discovered': ['2A04'],
          },
        },
        'inventoryStagesDone': ['ecus11', 'ecus29', 'vag29'],
        'inventorySwept': {
          'ecus11': ['7A2', '7A3'],
          'ecus29': ['04'],
          'vag29': <String>[],
        },
      };

      final older = DiscoveryState.fromJson(saved);
      final outdated = DiscoveryState.fromJson({
        ...saved,
        'inventoryRulesVersion': inventoryRulesVersion - 1,
      });
      final current = DiscoveryState.fromJson({
        ...saved,
        'inventoryRulesVersion': inventoryRulesVersion,
      });

      for (final state in [older, outdated]) {
        expect(state.inventoryStagesDone, isEmpty);
        expect(state.inventorySwept, isEmpty);
        expect(state.ecus.keys, ['ecus11-7A1']);
        expect(state.ecus['ecus11-7A1']!.scanPosition, 48);
        expect(state.ecus['ecus11-7A1']!.discovered, {'2A04'});
      }
      expect(current.inventoryStagesDone, {'ecus11', 'ecus29', 'vag29'});
      expect(current.inventorySwept, {
        'ecus11': {'7A2', '7A3'},
        'ecus29': {'04'},
        'vag29': <String>{},
      });
      expect(current.ecus.keys, ['ecus11-7A1']);
    });

    test('the ECUs found to be gated survive older inventory rules, and a '
        'state saved before they were kept loads with none', () {
      final older = DiscoveryState.fromJson({
        'gatedRequestHeaders': ['7A1'],
        'inventoryStagesDone': ['ecus11'],
        'inventorySwept': {
          'ecus11': ['7A2'],
        },
      });

      expect(older.gatedRequestHeaders, {'7A1'});
      expect(older.inventoryStagesDone, isEmpty);
      expect(
        DiscoveryState.fromJson({
          'ecus': <String, dynamic>{},
        }).gatedRequestHeaders,
        isEmpty,
      );
    });

    test('a saved state names the inventory rules it was swept by', () {
      expect(
        DiscoveryState().toJson()['inventoryRulesVersion'],
        inventoryRulesVersion,
      );
    });
  });

  group('merging ECUs that share a request header', () {
    Map<String, dynamic> ecuJson({
      required String request,
      String? response,
      int protocol = 6,
      int scanPosition = 0,
      List<String> discovered = const [],
      List<String> conditional = const [],
      Map<String, String> identification = const {},
    }) => EcuInfo(
      requestHeader: request,
      responseHeader: response,
      protocol: protocol,
      scanPosition: scanPosition,
      discovered: discovered.toSet(),
      conditional: conditional.toSet(),
      identification: Map.of(identification),
    ).toJson();

    test('an inventory duplicate of a vag-ppe seed is folded into the seed '
        'id', () {
      final state = DiscoveryState.fromJson({
        'ecus': {
          'bcm1': ecuJson(
            request: '70E',
            response: '778',
            scanPosition: 160,
            discovered: ['F187', 'F189'],
            conditional: ['0100'],
          ),
          'ecus11-70E': ecuJson(
            request: '70E',
            response: '778',
            scanPosition: 320,
            discovered: ['F189', '0100', '0200'],
            conditional: ['0300'],
            identification: {'F187': 'OK', 'F197': 'BCM1 E3 1.2'},
          ),
          'gateway': ecuJson(request: '710', response: '77A'),
        },
      });

      expect(state.ecus.keys, ['bcm1', 'gateway']);
      final bcm = state.ecus['bcm1']!;
      expect(bcm.discovered, {'F187', 'F189', '0100', '0200'});
      expect(bcm.conditional, {'0300'});
      expect(bcm.scanPosition, 320);
      expect(bcm.f197Name, 'BCM1 E3 1.2');
    });

    test('an inventory entry alone is renamed to the seed id for its '
        'header', () {
      final state = DiscoveryState.fromJson({
        'ecus': {
          'ecus29-06': ecuJson(
            request: '18DA06F1',
            response: '18DAF106',
            protocol: 7,
            discovered: ['0100'],
          ),
        },
      });

      expect(state.ecus.keys, ['motor-rear']);
      expect(state.ecus['motor-rear']!.discovered, {'0100'});
    });

    test('an oversized identification reply is no name', () {
      final state = DiscoveryState.fromJson({
        'ecus': {
          'ecus11-7B0': ecuJson(
            request: '7B0',
            protocol: 6,
            identification: {'F197': 'OVERFLOW'},
          ),
        },
      });

      expect(state.ecus['ecus11-7B0']!.f197Name, isNull);
    });

    test('a name replaces a failed identification status', () {
      final state = DiscoveryState.fromJson({
        'ecus': {
          'parking-lock': ecuJson(
            request: '18DA28F1',
            protocol: 7,
            identification: {'F197': 'CANCELLED'},
          ),
          'ecus29-28': ecuJson(
            request: '18DA28F1',
            protocol: 7,
            identification: {'F197': 'PARKSP. HIGH'},
          ),
        },
      });

      expect(state.ecus['parking-lock']!.f197Name, 'PARKSP. HIGH');
    });

    test('merging keeps unsupported over supported over unknown, and the '
        'higher calibration failure count', () {
      Map<String, dynamic> withMultiDid(
        String request,
        MultiDidSupport support,
        int failures,
      ) => (ecuJson(request: request)
        ..['multiDid'] = support.name
        ..['multiDidCalibrationFailures'] = failures);

      final state = DiscoveryState.fromJson({
        'multiDidRulesVersion': multiDidRulesVersion,
        'ecus': {
          'a': withMultiDid('7A1', MultiDidSupport.unknown, 2),
          'a2': withMultiDid('7A1', MultiDidSupport.supported, 0),
          'b': withMultiDid('7A2', MultiDidSupport.unsupported, 0),
          'b2': withMultiDid('7A2', MultiDidSupport.supported, 1),
          'c': withMultiDid('7A3', MultiDidSupport.supported, 0),
          'c2': withMultiDid('7A3', MultiDidSupport.unknown, 0),
        },
      });

      expect(state.ecus['a']!.multiDid, MultiDidSupport.supported);
      expect(state.ecus['a']!.multiDidCalibrationFailures, 2);
      expect(state.ecus['b']!.multiDid, MultiDidSupport.unsupported);
      expect(state.ecus['b']!.multiDidCalibrationFailures, 1);
      expect(state.ecus['c']!.multiDid, MultiDidSupport.supported);
    });

    test('the same header on another protocol stays a separate ECU', () {
      final state = DiscoveryState.fromJson({
        'ecus': {
          'a': ecuJson(request: '7A1', protocol: 6),
          'b': ecuJson(request: '7A1', protocol: 7),
        },
      });

      expect(state.ecus.keys, ['a', 'b']);
    });
  });
}
