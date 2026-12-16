import 'package:didscout_app/capture/grouped_reads.dart';
import 'package:flutter_test/flutter_test.dart';

const _responder = '17FE007B';

String _hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join().toUpperCase();

/// The adapter text for [data] sent as one ISO-TP message from [header]:
/// one frame line per CAN frame, padded to eight bytes.
String _isotpText(String header, List<int> data) {
  List<int> pad(List<int> frame) => [
    ...frame,
    ...List.filled(8 - frame.length, 0),
  ];
  if (data.length <= 7) {
    return '$header${_hex(pad([data.length, ...data]))}';
  }
  final lines = [
    '$header${_hex([0x10 | (data.length >> 8), data.length & 0xFF, ...data.sublist(0, 6)])}',
  ];
  var sequence = 1;
  for (var i = 6; i < data.length; i += 7) {
    final chunk = data.sublist(i, i + 7 > data.length ? data.length : i + 7);
    lines.add('$header${_hex(pad([0x20 | (sequence & 0xF), ...chunk]))}');
    sequence++;
  }
  return lines.join('\n');
}

List<int> _didBytes(String did) => [
  int.parse(did.substring(0, 2), radix: 16),
  int.parse(did.substring(2), radix: 16),
];

/// A positive reply body: `62` and then each DID's echo and payload.
List<int> _records(Map<String, List<int>> payloads) => [
  0x62,
  for (final MapEntry(:key, :value) in payloads.entries) ...[
    ..._didBytes(key),
    ...value,
  ],
];

List<int> _filled(int length, int seed) =>
    List.generate(length, (i) => seed + i);

const _threeDids = '221E1003190340';
const _lengths = bmsReplyLengths;

Map<String, List<int>> _threeRecords() => {
  '1E10': [0x11, 0x12],
  '0319': [0x21, 0x22],
  '0340': _filled(25, 0x30),
};

void main() {
  test('the BMS length table covers the six planned DIDs', () {
    expect(bmsReplyLengths.keys.toSet(), {
      '1E10',
      '0319',
      '0340',
      '06C7',
      '06C8',
      '0588',
    });
  });

  group('splitGroupedReadReply', () {
    test('splits a single-frame reply of one DID', () {
      final text = _isotpText(
        _responder,
        _records({
          '1E10': [0x11, 0x12],
        }),
      );

      final result = splitGroupedReadReply(
        command: '221E10',
        response: text,
        responseHeader: _responder,
        lengths: _lengths,
      );

      expect(result, {
        '1E10': [0x11, 0x12],
      });
    });

    test('splits a multi-frame reply of three DIDs, keeping request order', () {
      final records = _threeRecords();
      final text = _isotpText(_responder, _records(records));

      final result = splitGroupedReadReply(
        command: _threeDids,
        response: text,
        responseHeader: _responder,
        lengths: _lengths,
      );

      expect(result, records);
      expect(result!.keys, ['1E10', '0319', '0340']);
    });

    test('accepts the echoed request line and lower-case text', () {
      final text = _isotpText(_responder, _records(_threeRecords()));

      final result = splitGroupedReadReply(
        command: _threeDids.toLowerCase(),
        response: '$_threeDids\n${text.toLowerCase()}',
        responseHeader: _responder,
        lengths: _lengths,
      );

      expect(result, _threeRecords());
    });

    test('returns null when a requested DID is missing from the reply', () {
      final records = _threeRecords()..remove('0319');
      final text = _isotpText(_responder, _records(records));

      expect(
        splitGroupedReadReply(
          command: _threeDids,
          response: text,
          responseHeader: _responder,
          lengths: _lengths,
        ),
        isNull,
      );
    });

    test('returns null when the DIDs come back in another order', () {
      final records = _threeRecords();
      final reordered = {
        '0319': records['0319']!,
        '1E10': records['1E10']!,
        '0340': records['0340']!,
      };
      final text = _isotpText(_responder, _records(reordered));

      expect(
        splitGroupedReadReply(
          command: _threeDids,
          response: text,
          responseHeader: _responder,
          lengths: _lengths,
        ),
        isNull,
      );
    });

    test('returns null when a record has another length than the table', () {
      final records = _threeRecords();
      records['1E10'] = [0x11, 0x12, 0x13];
      final text = _isotpText(_responder, _records(records));

      expect(
        splitGroupedReadReply(
          command: _threeDids,
          response: text,
          responseHeader: _responder,
          lengths: _lengths,
        ),
        isNull,
      );
    });

    test('returns null when the last record is cut short', () {
      final records = _threeRecords();
      records['0340'] = _filled(24, 0x30);
      final text = _isotpText(_responder, _records(records));

      expect(
        splitGroupedReadReply(
          command: _threeDids,
          response: text,
          responseHeader: _responder,
          lengths: _lengths,
        ),
        isNull,
      );
    });

    test('returns null when bytes follow the last record', () {
      final text = _isotpText(_responder, [..._records(_threeRecords()), 0x55]);

      expect(
        splitGroupedReadReply(
          command: _threeDids,
          response: text,
          responseHeader: _responder,
          lengths: _lengths,
        ),
        isNull,
      );
    });

    test('returns null for a negative response', () {
      final text = _isotpText(_responder, [0x7F, 0x22, 0x31]);

      expect(
        splitGroupedReadReply(
          command: _threeDids,
          response: text,
          responseHeader: _responder,
          lengths: _lengths,
        ),
        isNull,
      );
    });

    test('returns null when another responder answered', () {
      final text = _isotpText('17FE0082', _records(_threeRecords()));

      expect(
        splitGroupedReadReply(
          command: _threeDids,
          response: text,
          responseHeader: _responder,
          lengths: _lengths,
        ),
        isNull,
      );
    });

    test('returns null for a request it cannot split by the table', () {
      final text = _isotpText(
        _responder,
        _records({
          '1E10': [0x11, 0x12],
        }),
      );
      for (final bad in ['22', '221E1', '221E10221E10', '22F190', '19021E10']) {
        expect(
          splitGroupedReadReply(
            command: bad,
            response: text,
            responseHeader: _responder,
            lengths: _lengths,
          ),
          isNull,
          reason: bad,
        );
      }
    });
  });
}
