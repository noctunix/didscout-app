import 'package:didscout_app/bridge/connection_status.dart';
import 'package:didscout_app/capture/vehicle_data.dart';
import 'package:didscout_app/ui/vehicle_data_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

VehicleDataRow _row(
  String label,
  DateTime now, {
  String? value,
  VehicleDataConfidence confidence = VehicleDataConfidence.verified,
  Duration age = Duration.zero,
  bool stale = false,
  VehicleDataRowId? id,
  List<double>? series,
  String source = 'Test source',
}) => VehicleDataRow(
  id: id,
  label: label,
  confidence: confidence,
  source: source,
  valueText: value,
  receivedAt: value == null ? null : now.subtract(age),
  stale: stale,
  series: series,
);

const _voltages = [
  3.721,
  3.731,
  3.725,
  3.722,
  3.724,
  3.726,
  3.712,
  3.727,
  3.723,
  3.725,
  3.724,
  3.726,
];

List<VehicleDataGroup> _fullData(DateTime now) => [
  VehicleDataGroup('Drive', [
    _row('Speed', now, value: '42 km/h'),
    _row('HV power', now, value: '-12.3 kW', id: VehicleDataRowId.hvPower),
    _row('Outside temp.', now, value: '-3 °C', age: const Duration(minutes: 2)),
  ]),
  VehicleDataGroup('HV battery', [
    _row(
      'State of charge',
      now,
      value: '57 %',
      id: VehicleDataRowId.stateOfCharge,
    ),
    _row(
      'Battery temp.',
      now,
      value: '23.5 °C',
      id: VehicleDataRowId.batteryTemperature,
    ),
    _row('Range', now, value: '212 km', id: VehicleDataRowId.range),
    _row(
      'Temp. pair A',
      now,
      value: '21 / 18 °C',
      confidence: VehicleDataConfidence.candidate,
      stale: true,
      age: const Duration(minutes: 4),
    ),
    _row(
      'Module voltages',
      now,
      value: 'min 3.712 V, max 3.731 V, spread 19 mV',
      confidence: VehicleDataConfidence.plausible,
      id: VehicleDataRowId.moduleVoltages,
      series: _voltages,
      source: 'Test module source',
    ),
  ]),
  VehicleDataGroup('Charging', [
    _row(
      'Max. charging power (predicted)',
      now,
      value: '120 kW',
      confidence: VehicleDataConfidence.estimate,
    ),
    _row('Net charge (cycle)', now, value: '+12.5 Ah'),
  ]),
  VehicleDataGroup('12 V battery', [
    _row('Voltage', now, value: '13.82 V'),
    _row('Current', now),
  ]),
  VehicleDataGroup('Tyres', [
    _row('Front left pressure', now, value: '2.5 bar'),
    _row('Rear right temperature', now, value: '14 °C'),
  ]),
];

void main() {
  Future<void> pumpPage(
    WidgetTester tester,
    List<VehicleDataGroup> Function(DateTime now) groups, {
    bool recording = true,
    ConnectionStatus? connection,
    Listenable? listenable,
    Future<void> Function()? onRefresh,
    bool Function()? refreshing,
    void Function(bool visible)? onVisibilityChanged,
  }) => tester.pumpWidget(
    MaterialApp(
      home: VehicleDataPage(
        listenable: listenable ?? ValueNotifier(0),
        groups: groups,
        recording: () => recording,
        connection: () => connection,
        onRefresh: onRefresh ?? () async {},
        refreshing: refreshing ?? () => false,
        onVisibilityChanged: onVisibilityChanged ?? (_) {},
      ),
    ),
  );

  IconButton refreshButton(WidgetTester tester) =>
      tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.refresh));

  void setSize(WidgetTester tester, Size size) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  testWidgets('without a recording the page shows its empty state and does '
      'not ask for data', (tester) async {
    await pumpPage(
      tester,
      (now) => throw StateError('no data is read without a recording'),
      recording: false,
    );

    expect(find.text('No live data'), findsOneWidget);
    expect(
      find.text("Start a recording to see the vehicle's values here."),
      findsOneWidget,
    );
    expect(find.byIcon(Icons.dashboard_outlined), findsOneWidget);
  });

  testWidgets('a row not read yet shows a dash and "Not read yet", and while '
      'nothing has been read a banner says so', (tester) async {
    await pumpPage(
      tester,
      (now) => [
        VehicleDataGroup('Drive', [_row('Speed', now)]),
      ],
    );

    expect(find.text('—'), findsOneWidget);
    expect(find.text('Not read yet'), findsOneWidget);
    expect(
      find.text('Waiting for the first values from the vehicle.'),
      findsOneWidget,
    );
  });

  testWidgets('no waiting banner once any row has a value', (tester) async {
    await pumpPage(
      tester,
      (now) => [
        VehicleDataGroup('Drive', [
          _row('Speed', now, value: '42 km/h'),
          _row('Odometer', now),
        ]),
      ],
    );

    expect(find.textContaining('Waiting for the first'), findsNothing);
    expect(find.text('Not read yet'), findsOneWidget);
  });

  testWidgets(
    'a stale row says so, with the age and a clock icon',
    (tester) async {
      await pumpPage(
        tester,
        (now) => [
          VehicleDataGroup('Drive', [
            _row(
              'Speed',
              now,
              value: '42 km/h',
              stale: true,
              age: const Duration(minutes: 4),
            ),
          ]),
        ],
      );

      expect(find.text('Stale, 4 min ago'), findsOneWidget);
      expect(find.byIcon(Icons.schedule), findsOneWidget);
    },
  );

  testWidgets('a stale row less than a minute old says only "Stale"', (
    tester,
  ) async {
    await pumpPage(
      tester,
      (now) => [
        VehicleDataGroup('Drive', [
          _row(
            'Speed',
            now,
            value: '42 km/h',
            stale: true,
            age: const Duration(seconds: 20),
          ),
        ]),
      ],
    );

    expect(find.text('Stale'), findsOneWidget);
  });

  testWidgets('a fresh row shows no age, an older one shows it', (
    tester,
  ) async {
    await pumpPage(
      tester,
      (now) => [
        VehicleDataGroup('Drive', [
          _row('Speed', now, value: '42 km/h'),
          _row(
            'Odometer',
            now,
            value: '1234.5 km',
            age: const Duration(minutes: 12),
          ),
        ]),
      ],
    );

    expect(find.text('12 min ago'), findsOneWidget);
    expect(find.text('just now'), findsNothing);
    expect(find.byIcon(Icons.schedule), findsNothing);
  });

  testWidgets('an estimate is shown with ≈ and the word "Estimate"', (
    tester,
  ) async {
    await pumpPage(
      tester,
      (now) => [
        VehicleDataGroup('Charging', [
          _row(
            'Max. charging power',
            now,
            value: '120 kW',
            confidence: VehicleDataConfidence.estimate,
          ),
        ]),
      ],
    );

    expect(find.text('≈ 120 kW'), findsOneWidget);
    expect(find.text('Estimate'), findsOneWidget);
  });

  testWidgets('a candidate says "Unverified", a verified row no confidence '
      'word', (tester) async {
    await pumpPage(
      tester,
      (now) => [
        VehicleDataGroup('HV battery', [
          _row(
            'Internal state of charge',
            now,
            value: '61.0 %',
            confidence: VehicleDataConfidence.candidate,
          ),
          _row('Range', now, value: '212 km'),
          _row(
            'Pack voltage',
            now,
            value: '392.2 V',
            confidence: VehicleDataConfidence.plausible,
          ),
        ]),
      ],
    );

    expect(find.text('Unverified'), findsOneWidget);
    expect(find.textContaining('Verified'), findsNothing);
    expect(find.textContaining('Plausible'), findsNothing);
  });

  testWidgets('a stale candidate row is spoken as one sentence', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    await pumpPage(
      tester,
      (now) => [
        VehicleDataGroup('HV battery', [
          _row(
            'Coolant temp.',
            now,
            value: '23.5 °C',
            confidence: VehicleDataConfidence.candidate,
            stale: true,
            age: const Duration(minutes: 4),
          ),
          _row('Heater power', now, value: '-1.5 kW'),
          _row(
            'Max. charging power',
            now,
            value: '120 kW',
            confidence: VehicleDataConfidence.estimate,
          ),
          _row('Range', now),
        ]),
      ],
    );

    expect(
      find.bySemanticsLabel(
        'Coolant temp., 23.5 degrees Celsius, unverified, stale, 4 min ago',
      ),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel('Heater power, minus 1.5 kilowatts'),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel('Max. charging power, approximately 120 kilowatts'),
      findsOneWidget,
    );
    expect(find.bySemanticsLabel('Range, not read yet'), findsOneWidget);
    handle.dispose();
  });

  testWidgets('a lost connection puts a banner above the still shown '
      'values', (tester) async {
    final status = ConnectionStatus.reconnecting(
      since: DateTime(2026, 1, 1, 9, 5),
      attempt: 2,
    );
    await pumpPage(
      tester,
      (now) => [
        VehicleDataGroup('Drive', [_row('Speed', now, value: '42 km/h')]),
      ],
      connection: status,
    );

    expect(
      find.text(
        'Connection lost. ${describeConnectionStatus(status)}. '
        'Values below are not updating.',
      ),
      findsOneWidget,
    );
    expect(find.text('Reconnecting since 09:05 (attempt 2)'), findsNothing);
    expect(find.text('42 km/h'), findsOneWidget);
    expect(find.textContaining('Waiting for the first'), findsNothing);
  });

  testWidgets('a connected status adds no banner', (tester) async {
    await pumpPage(
      tester,
      (now) => [
        VehicleDataGroup('Drive', [_row('Speed', now, value: '42 km/h')]),
      ],
      connection: const ConnectionStatus.connected(),
    );

    expect(find.textContaining('Connection lost'), findsNothing);
  });

  testWidgets('tapping a row opens a sheet with its source, confidence and '
      'reception time', (tester) async {
    await pumpPage(
      tester,
      (now) => [
        VehicleDataGroup('HV battery', [
          _row(
            'Usable capacity',
            now,
            value: '38.0 kWh',
            confidence: VehicleDataConfidence.candidate,
            age: const Duration(minutes: 3),
            source: 'BMS 271B',
          ),
          _row('Range', now),
        ]),
      ],
    );

    await tester.tap(find.text('Usable capacity'));
    await tester.pumpAndSettle();

    expect(find.text('Source: BMS 271B'), findsOneWidget);
    expect(
      find.text('Confidence: Candidate - Candidate decoding, may be wrong.'),
      findsOneWidget,
    );
    expect(find.textContaining('Received: '), findsOneWidget);
    expect(find.textContaining('(3 min ago)'), findsOneWidget);
    expect(find.text('38.0 kWh'), findsNWidgets(2));
  });

  testWidgets('the sheet of a row not read yet says so', (tester) async {
    await pumpPage(
      tester,
      (now) => [
        VehicleDataGroup('HV battery', [_row('Range', now)]),
      ],
    );

    await tester.tap(find.text('Range'));
    await tester.pumpAndSettle();

    expect(find.text('Received: not yet'), findsOneWidget);
  });

  testWidgets('the module voltages row draws a strip that names the lowest '
      'and highest module, and its sheet lists all twelve', (tester) async {
    final handle = tester.ensureSemantics();
    await pumpPage(tester, _fullData);

    expect(
      find.bySemanticsLabel(
        'Module voltages, lowest module 7 at 3.712 volts, highest module 2 '
        'at 3.731 volts, spread 19 millivolts',
      ),
      findsOneWidget,
    );
    expect(find.text('Lowest: module 7 · Highest: module 2'), findsOneWidget);

    await tester.ensureVisible(find.text('Module voltages'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Module voltages'));
    await tester.pumpAndSettle();

    for (var i = 0; i < _voltages.length; i++) {
      expect(
        find.text('Module ${i + 1}: ${_voltages[i].toStringAsFixed(3)} V'),
        findsOneWidget,
      );
    }
    handle.dispose();
  });

  testWidgets('a module voltages row without twelve values has no strip', (
    tester,
  ) async {
    await pumpPage(
      tester,
      (now) => [
        VehicleDataGroup('HV battery', [
          _row(
            'Module voltages',
            now,
            value: 'min 3.712 V, max 3.731 V, spread 19 mV',
            id: VehicleDataRowId.moduleVoltages,
            series: const [3.7, 3.7],
          ),
        ]),
      ],
    );

    expect(find.textContaining('Lowest: module'), findsNothing);
  });

  testWidgets('the glance tiles come first, in a fixed order, and their rows '
      'stay in their groups', (tester) async {
    setSize(tester, const Size(360, 640));
    await pumpPage(tester, _fullData);

    Offset at(String text) => tester.getTopLeft(find.text(text).first);
    bool before(Offset a, Offset b) =>
        a.dy < b.dy || (a.dy == b.dy && a.dx < b.dx);
    final tiles = [
      for (final title in [
        'State of charge',
        'HV power',
        'Battery temperature',
        'Range',
      ])
        at(title),
    ];
    expect(find.text('At a glance'), findsOneWidget);
    for (var i = 1; i < tiles.length; i++) {
      expect(before(tiles[i - 1], tiles[i]), isTrue, reason: '$i');
    }
    expect(before(tiles.last, at('Drive')), isTrue);
    expect(find.text('57 %'), findsNWidgets(2));
    expect(find.text('-12.3 kW'), findsNWidgets(2));
    expect(find.text('23.5 °C'), findsNWidgets(2));
    expect(find.text('212 km'), findsNWidgets(2));
  });

  testWidgets('the groups follow in the model order', (tester) async {
    setSize(tester, const Size(360, 640));
    await pumpPage(tester, _fullData);

    double top(String text) => tester.getTopLeft(find.text(text)).dy;
    final titles = ['Drive', 'HV battery', 'Charging', '12 V battery', 'Tyres'];
    for (var i = 1; i < titles.length; i++) {
      expect(top(titles[i - 1]), lessThan(top(titles[i])), reason: titles[i]);
    }
  });

  testWidgets('new data from the listenable and the ten second refresh '
      'both rebuild the page', (tester) async {
    final notifier = ValueNotifier(0);
    var reads = 0;
    await pumpPage(tester, (now) {
      reads++;
      return _fullData(now);
    }, listenable: notifier);
    final initial = reads;

    notifier.value++;
    await tester.pump();
    expect(reads, greaterThan(initial));

    final afterNotify = reads;
    await tester.pump(const Duration(seconds: 10));
    expect(reads, greaterThan(afterNotify));
  });

  testWidgets('nothing overflows at 360 dp and double text size', (
    tester,
  ) async {
    setSize(tester, const Size(360, 640));
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearAllTestValues);

    await pumpPage(tester, _fullData);

    expect(tester.takeException(), isNull);
    await tester.drag(find.byType(ListView), const Offset(0, -3000));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('Tyres'), findsOneWidget);
  });

  testWidgets('nothing overflows at 360 dp and the normal text size', (
    tester,
  ) async {
    setSize(tester, const Size(360, 640));

    await pumpPage(tester, _fullData);

    expect(tester.takeException(), isNull);
  });

  testWidgets('nothing overflows at 780 x 360 dp, where the groups sit in '
      'two columns', (tester) async {
    setSize(tester, const Size(780, 360));

    await pumpPage(tester, _fullData);

    expect(tester.takeException(), isNull);
    expect(
      tester.getTopLeft(find.text('Charging')).dx,
      greaterThan(tester.getTopLeft(find.text('Drive')).dx),
    );
    expect(
      tester.getTopLeft(find.text('HV battery')).dx,
      tester.getTopLeft(find.text('Drive')).dx,
    );
    expect(
      tester.getTopLeft(find.text('Tyres')).dx,
      tester.getTopLeft(find.text('Charging')).dx,
    );
  });

  testWidgets('the page reports itself visible once after the first frame '
      'and hidden when it is popped', (tester) async {
    final reports = <bool>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => VehicleDataPage(
                  listenable: ValueNotifier(0),
                  groups: _fullData,
                  recording: () => true,
                  connection: () => null,
                  onRefresh: () async {},
                  refreshing: () => false,
                  onVisibilityChanged: reports.add,
                ),
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    expect(reports, isEmpty);

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(reports, [true]);

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(reports, [true, false]);
  });

  testWidgets('the app leaving and returning to the foreground is reported '
      'once each, and inactive is ignored', (tester) async {
    final reports = <bool>[];
    await pumpPage(tester, _fullData, onVisibilityChanged: reports.add);
    expect(reports, [true]);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(reports, [true]);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    expect(reports, [true, false]);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
    expect(reports, [true, false]);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(reports, [true, false, true]);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(reports, [true, false, true]);
  });

  testWidgets('the Refresh action asks for a fresh read', (tester) async {
    var refreshes = 0;
    await pumpPage(tester, _fullData, onRefresh: () async => refreshes++);

    await tester.tap(find.byTooltip('Refresh'));
    await tester.pump();

    expect(refreshes, 1);
  });

  testWidgets('the Refresh action is disabled while a read is under way', (
    tester,
  ) async {
    await pumpPage(tester, _fullData, refreshing: () => true);

    expect(refreshButton(tester).onPressed, isNull);
  });

  testWidgets('the Refresh action is disabled without a recording', (
    tester,
  ) async {
    await pumpPage(tester, _fullData, recording: false);

    expect(refreshButton(tester).onPressed, isNull);
  });

  testWidgets('the Refresh action is enabled while recording and idle', (
    tester,
  ) async {
    await pumpPage(tester, _fullData);

    expect(refreshButton(tester).onPressed, isNotNull);
  });

  testWidgets('pulling the list down asks for a fresh read', (tester) async {
    var refreshes = 0;
    await pumpPage(
      tester,
      (now) => [
        VehicleDataGroup('Drive', [_row('Speed', now, value: '42 km/h')]),
      ],
      onRefresh: () async => refreshes++,
    );

    await tester.fling(find.byType(ListView), const Offset(0, 300), 1000);
    await tester.pumpAndSettle();

    expect(refreshes, 1);
  });

  testWidgets('the progress indicator shows only while refreshing, and '
      'follows the listenable', (tester) async {
    final handle = tester.ensureSemantics();
    final notifier = ValueNotifier(0);
    var refreshing = false;
    await pumpPage(
      tester,
      _fullData,
      listenable: notifier,
      refreshing: () => refreshing,
    );
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.bySemanticsLabel('Refreshing'), findsNothing);

    refreshing = true;
    notifier.value++;
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.bySemanticsLabel('Refreshing'), findsOneWidget);
    expect(tester.getSize(find.byType(LinearProgressIndicator)).height, 2);
    expect(
      tester.getTopLeft(find.byType(LinearProgressIndicator)).dy,
      tester.getBottomLeft(find.byType(AppBar)).dy - 2,
    );

    refreshing = false;
    notifier.value++;
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsNothing);
    handle.dispose();
  });

  testWidgets('the hint line is shown while recording and absent in the '
      'empty state', (tester) async {
    await pumpPage(tester, _fullData);
    expect(
      find.text('Values are read while this page is open.'),
      findsOneWidget,
    );
    expect(
      tester
          .getTopLeft(find.text('Values are read while this page is open.'))
          .dy,
      lessThan(tester.getTopLeft(find.text('At a glance')).dy),
    );

    await pumpPage(tester, _fullData, recording: false);
    expect(find.text('Values are read while this page is open.'), findsNothing);
  });

  testWidgets('a value in rpm is spoken in full and a unit-less negative '
      'integer with "minus"', (tester) async {
    final handle = tester.ensureSemantics();
    await pumpPage(
      tester,
      (now) => [
        VehicleDataGroup('Drive', [
          _row('Motor speed', now, value: '8395 rpm'),
          _row('Cycle balance', now, value: '-315'),
          _row('Counter', now, value: '1740'),
        ]),
      ],
    );

    expect(
      find.bySemanticsLabel('Motor speed, 8395 revolutions per minute'),
      findsOneWidget,
    );
    expect(find.bySemanticsLabel('Cycle balance, minus 315'), findsOneWidget);
    expect(find.bySemanticsLabel('Counter, 1740'), findsOneWidget);
    handle.dispose();
  });

  testWidgets('every row keeps a touch target of at least 48 dp', (
    tester,
  ) async {
    await pumpPage(tester, _fullData);

    for (final label in ['Speed', 'Voltage', 'Net charge (cycle)']) {
      final inkWell = find.ancestor(
        of: find.text(label),
        matching: find.byType(InkWell),
      );
      expect(tester.getSize(inkWell.first).height, greaterThanOrEqualTo(48));
    }
  });
}
