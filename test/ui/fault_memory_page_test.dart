import 'package:didscout_app/capture/fault_memory.dart';
import 'package:didscout_app/ui/fault_memory_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

EcuFaultMemory _memory(String ecu, List<(int, int)> codes) => EcuFaultMemory(
  ecu: ecu,
  requestHeader: '710',
  status: 'OK',
  report: FaultMemoryReport(
    availabilityMask: 0xFF,
    dtcs: [
      for (final (dtc, status) in codes) StoredDtc(dtc: dtc, status: status),
    ],
  ),
);

final _memories = [
  _memory('gateway', [(0x0A1B62, 0x08), (0x010000, 0x50)]),
  _memory('bms', [(0x0B0001, 0x09), (0x0B0002, 0x08)]),
  _memory('hud', [(0x010001, 0x50)]),
  const EcuFaultMemory(ecu: 'abs', requestHeader: '713', status: 'NO DATA'),
];

void main() {
  test('the summary counts active and stored codes and the ECUs holding '
      'them', () {
    expect(
      describeFaultMemories(_memories),
      '1 active · 2 stored in 2 of 3 ECUs',
    );
    expect(
      describeFaultMemories([
        _memory('hud', [(0x010001, 0x50)]),
      ]),
      'No faults stored in 1 ECU',
    );
    expect(describeFaultMemories(const []), 'No ECU answered yet');
  });

  testWidgets('the page lists ECUs with faults first, most faults first, '
      'then those without, then those that did not answer', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: FaultMemoryPage(
          listenable: ValueNotifier(0),
          memories: () => _memories,
        ),
      ),
    );

    double top(String text) => tester.getTopLeft(find.text(text).first).dy;
    expect(top('bms'), lessThan(top('gateway')));
    expect(top('gateway'), lessThan(top('No stored faults')));
    expect(top('No stored faults'), lessThan(top('hud')));
    await tester.scrollUntilVisible(find.text('abs'), 100);
    expect(top('No fault memory read'), lessThan(top('abs')));
    expect(find.text('713 · NO DATA'), findsOneWidget);

    expect(find.text('P0A1B-62'), findsOneWidget);
    expect(find.text('P0B00-01'), findsOneWidget);
    expect(find.text('active'), findsOneWidget);
    expect(find.text('1 more with test history only'), findsOneWidget);
    expect(find.text('710 · 1 with test history only'), findsOneWidget);
  });
}
