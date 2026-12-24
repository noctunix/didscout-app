import 'package:didscout_app/bridge/src/gated_groups.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:obdbridge/obdbridge.dart';

ObdModuleMessage _module(
  ObdProtocol protocol,
  String requestHeader,
  String responseHeader,
) => ObdModuleMessage(
  moduleId: 'ecu1',
  protocol: protocol.wireValue,
  setup: buildModuleSetupCommands(
    protocol: protocol,
    requestHeader: requestHeader,
    responseHeader: responseHeader,
  ),
);

void main() {
  setUp(learnedChassisRequestHeaders.clear);
  tearDown(learnedChassisRequestHeaders.clear);

  group('withGatedGroups', () {
    test('a module addressing a chassis ECU belongs to the group', () {
      for (final header in ['70B', '712', '713', '715', '70C', '753', '756']) {
        final module = withGatedGroups(
          _module(ObdProtocol.elevenBitCan, header, '7FF'),
        );

        expect(module.gatedGroupId, 'chassis', reason: header);
        expect(module.shutsGatedGroupIds, isNull, reason: header);
      }
    });

    test('a module addressing an OBD ECU shuts the group', () {
      for (final header in ['18DA04F1', '18DA06F1', '18DA07F1']) {
        final module = withGatedGroups(
          _module(ObdProtocol.twentyNineBitCan, header, '18DAF1FF'),
        );

        expect(module.gatedGroupId, isNull, reason: header);
        expect(module.shutsGatedGroupIds, ['chassis'], reason: header);
      }
    });

    test('a module addressing any other ECU is returned as it is', () {
      for (final module in [
        _module(ObdProtocol.elevenBitCan, '710', '77A'),
        _module(ObdProtocol.elevenBitCan, '714', '77E'),
        _module(ObdProtocol.twentyNineBitCan, '18DA0FF1', '18DAF10F'),
        _module(ObdProtocol.twentyNineBitCan, '17FC007B', '17FE007B'),
      ]) {
        expect(withGatedGroups(module), same(module));
      }
    });

    test('a module addressing an ECU learned to be a chassis ECU belongs to '
        'the group, and no longer once that is forgotten', () {
      final module = _module(ObdProtocol.elevenBitCan, '7A1', '7A9');
      expect(withGatedGroups(module), same(module));

      learnedChassisRequestHeaders.add('7A1');
      final learned = withGatedGroups(module);

      expect(learned.gatedGroupId, 'chassis');
      expect(learned.shutsGatedGroupIds, isNull);
      expect(learned.setup, module.setup);

      learnedChassisRequestHeaders.clear();
      expect(withGatedGroups(module), same(module));
    });

    test('the flow control header alone gives a module no role', () {
      final module = ObdModuleMessage(
        moduleId: 'ecu1',
        protocol: 6,
        setup: ['ATSP6', 'ATCRA775', 'ATFCSH70B'],
      );

      expect(withGatedGroups(module), same(module));
    });

    test('a sweep module without a response header gets its role', () {
      final module = withGatedGroups(
        ObdModuleMessage(
          moduleId: 'ecu11-712',
          protocol: 6,
          setup: ['ATSP6', 'ATSH712', 'ATCF700', 'ATCM700'],
        ),
      );

      expect(module.gatedGroupId, 'chassis');
    });

    test('every other field is kept', () {
      final setup = [
        ...buildModuleSetupCommands(
          protocol: ObdProtocol.elevenBitCan,
          requestHeader: '713',
          responseHeader: '77D',
        ),
        'ATST32',
      ];
      final module = withGatedGroups(
        ObdModuleMessage(
          moduleId: 'brakes',
          protocol: 6,
          setup: setup,
          readDeadlineMs: 12000,
          exemptFromQuietBackoff: true,
        ),
      );

      expect(module.gatedGroupId, 'chassis');
      expect(module.moduleId, 'brakes');
      expect(module.protocol, 6);
      expect(module.setup, setup);
      expect(module.readDeadlineMs, 12000);
      expect(module.exemptFromQuietBackoff, isTrue);
    });

    test('applying it twice changes nothing more', () {
      final once = withGatedGroups(
        _module(ObdProtocol.twentyNineBitCan, '18DA04F1', '18DAF104'),
      );
      final twice = withGatedGroups(once);

      expect(twice.gatedGroupId, isNull);
      expect(twice.shutsGatedGroupIds, ['chassis']);
    });
  });

  test('the chassis group settles for 6 s, recovers for 47 s, stays open '
      'for 8 s and gives every first read 500 ms', () {
    final group = chassisGatedGroup();

    expect(group.groupId, 'chassis');
    expect(group.settleMs, 6000);
    expect(group.recoverMs, 47000);
    expect(group.maxOpenMs, 8000);
    expect(group.firstReadSetup, ['ATAT0', 'ATST7D']);
  });

  test('a chassis request header is recognised in either letter case', () {
    expect(isChassisGatedRequestHeader('70B'), isTrue);
    expect(isChassisGatedRequestHeader('70b'), isTrue);
    expect(isChassisGatedRequestHeader('710'), isFalse);
    expect(isChassisGatedRequestHeader('18DA06F1'), isFalse);
  });

  test('a learned chassis request header is recognised in either letter '
      'case', () {
    expect(isChassisGatedRequestHeader('7A1'), isFalse);

    learnedChassisRequestHeaders.add('7A1');

    expect(isChassisGatedRequestHeader('7A1'), isTrue);
    expect(isChassisGatedRequestHeader('7a1'), isTrue);
    expect(isChassisGatedRequestHeader('7A2'), isFalse);
  });
}
