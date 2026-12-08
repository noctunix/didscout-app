import 'package:didscout_app/capture/fault_memory.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('decodeFaultMemory', () {
    test('reads the availability mask and one record per four bytes', () {
      final report = decodeFaultMemory([
        0xFF,
        0x0A,
        0x1B,
        0x62,
        0x09,
        0xC1,
        0x23,
        0x00,
        0x50,
      ])!;

      expect(report.availabilityMask, 0xFF);
      expect(
        [for (final dtc in report.dtcs) dtc.code],
        ['P0A1B-62', 'U0123-00'],
      );
      expect([for (final dtc in report.dtcs) dtc.status], [0x09, 0x50]);
    });

    test('names the code letter from the top two bits', () {
      String code(int high) =>
          decodeFaultMemory([0xFF, high, 0x00, 0x00, 0x00])!.dtcs.single.code;
      expect(code(0x12), 'P1200-00');
      expect(code(0x52), 'C1200-00');
      expect(code(0x92), 'B1200-00');
      expect(code(0xD2), 'U1200-00');
    });

    test('an empty memory has no codes', () {
      expect(decodeFaultMemory([0x7F])!.dtcs, isEmpty);
    });

    test('rejects an empty or cut-off reply', () {
      expect(decodeFaultMemory([]), isNull);
      expect(decodeFaultMemory([0xFF, 0x0A, 0x1B, 0x62]), isNull);
    });
  });

  group('StoredDtc', () {
    StoredDtc withStatus(int status) => StoredDtc(dtc: 0, status: status);

    test('lists the set status bits by name, most significant first', () {
      expect(withStatus(0x2D).flags, [
        'failedSinceClear',
        'confirmed',
        'pending',
        'testFailed',
      ]);
    });

    test('is active while its test fails, whatever else is set', () {
      expect(withStatus(0x01).state, DtcState.active);
      expect(withStatus(0x2F).state, DtcState.active);
    });

    test('is stored when confirmed, pending or lighting the warning lamp', () {
      expect(withStatus(0x08).state, DtcState.stored);
      expect(withStatus(0x04).state, DtcState.stored);
      expect(withStatus(0x80).state, DtcState.stored);
      expect(withStatus(0x28).state, DtcState.stored);
    });

    test('is history only with nothing but test bookkeeping', () {
      expect(withStatus(0x00).state, DtcState.historyOnly);
      expect(withStatus(0x50).state, DtcState.historyOnly);
      expect(withStatus(0x20).state, DtcState.historyOnly);
    });
  });
}
