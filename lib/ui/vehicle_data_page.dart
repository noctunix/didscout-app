import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../bridge/connection_status.dart';
import '../capture/vehicle_data.dart';
import 'reading_tiles.dart';

/// How often the page rebuilds on its own so ages and the stale flag move
/// on while no new value arrives.
const Duration _refreshInterval = Duration(seconds: 10);

/// The four "At a glance" rows in display order, with the title their
/// tile shows.
const List<(VehicleDataRowId, String)> _glanceRows = [
  (VehicleDataRowId.stateOfCharge, 'State of charge'),
  (VehicleDataRowId.hvPower, 'HV power'),
  (VehicleDataRowId.batteryTemperature, 'Battery temperature'),
  (VehicleDataRowId.range, 'Range'),
];

/// Number of groups shown in the left column of the two-column layout; the
/// rest go right.
const int _leftColumnGroups = 2;

/// Every value the recording has read so far, in groups, with how old and
/// how trustworthy each one is. Rebuilds whenever [listenable] notifies and
/// every ten seconds. Most values are read only while the page is on
/// screen, which it reports through its `onVisibilityChanged` callback.
class VehicleDataPage extends StatefulWidget {
  /// Creates the page.
  ///
  /// [listenable] triggers a rebuild when the data changes. [groups]
  /// returns the groups to show, with their staleness decided against the
  /// given time. [recording] tells whether a recording is running; without
  /// one the page shows its empty state and does not call [groups].
  /// [connection] returns the recording's connection status, if known.
  /// [onRefresh] asks for a fresh read of everything, [refreshing] tells
  /// whether one is under way, and [onVisibilityChanged] hears when the
  /// page comes on screen or leaves it.
  const VehicleDataPage({
    super.key,
    required this.listenable,
    required this.groups,
    required this.recording,
    required this.connection,
    required this.onRefresh,
    required this.refreshing,
    required this.onVisibilityChanged,
  });

  final Listenable listenable;
  final List<VehicleDataGroup> Function(DateTime now) groups;
  final bool Function() recording;
  final ConnectionStatus? Function() connection;

  /// Asks for a fresh read of everything; completes when the answers are
  /// in or the owner gave up. Never throws.
  final Future<void> Function() onRefresh;

  /// Whether a read asked for through [onRefresh] is under way. Read on
  /// every build, like [recording].
  final bool Function() refreshing;

  /// Called with true when the page is on screen and the app is in the
  /// foreground, with false otherwise. Never reports the same value twice
  /// in a row.
  final void Function(bool visible) onVisibilityChanged;

  @override
  State<VehicleDataPage> createState() => _VehicleDataPageState();
}

class _VehicleDataPageState extends State<VehicleDataPage>
    with WidgetsBindingObserver {
  late final Timer _refresh;
  bool _onScreen = false;
  bool _foreground = true;
  bool _reported = false;

  @override
  void initState() {
    super.initState();
    _refresh = Timer.periodic(_refreshInterval, (_) => setState(() {}));
    final binding = WidgetsBinding.instance;
    binding.addObserver(this);
    _foreground = _isForeground(binding.lifecycleState);
    binding.addPostFrameCallback((_) {
      if (!mounted) return;
      _onScreen = true;
      _report();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _refresh.cancel();
    _onScreen = false;
    _report();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive) return;
    _foreground = _isForeground(state);
    _report();
  }

  static bool _isForeground(AppLifecycleState? state) => switch (state) {
    AppLifecycleState.hidden ||
    AppLifecycleState.paused ||
    AppLifecycleState.detached => false,
    _ => true,
  };

  void _report() {
    final visible = _onScreen && _foreground;
    if (visible == _reported) return;
    _reported = visible;
    widget.onVisibilityChanged(visible);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.listenable,
    builder: (context, _) {
      final recording = widget.recording();
      final refreshing = widget.refreshing();
      return Scaffold(
        appBar: AppBar(
          title: const Text('Vehicle data'),
          actions: [
            IconButton(
              icon: const Icon(Icons.refresh),
              tooltip: 'Refresh',
              onPressed: recording && !refreshing
                  ? () => unawaited(widget.onRefresh())
                  : null,
            ),
          ],
          bottom: refreshing
              ? PreferredSize(
                  preferredSize: const Size.fromHeight(2),
                  child: Semantics(
                    label: 'Refreshing',
                    child: const LinearProgressIndicator(minHeight: 2),
                  ),
                )
              : null,
        ),
        body: recording ? _list() : const _EmptyState(),
      );
    },
  );

  Widget _list() {
    final now = DateTime.now();
    return _VehicleDataList(
      groups: widget.groups(now),
      now: now,
      connection: widget.connection(),
      onRefresh: widget.onRefresh,
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState();

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.dashboard_outlined,
              size: 48,
              color: colors.onSurfaceVariant,
            ),
            const SizedBox(height: 16),
            Text('No live data', style: textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              "Start a recording to see the vehicle's values here.",
              style: textTheme.bodyMedium,
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }
}

class _VehicleDataList extends StatelessWidget {
  const _VehicleDataList({
    required this.groups,
    required this.now,
    required this.connection,
    required this.onRefresh,
  });

  final List<VehicleDataGroup> groups;
  final DateTime now;
  final ConnectionStatus? connection;
  final Future<void> Function() onRefresh;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final wide = MediaQuery.sizeOf(context).width >= 600;
    final largeText = MediaQuery.textScalerOf(context).scale(1) > 1.3;
    final rows = [for (final group in groups) ...group.rows];
    final glance = [
      for (final (id, title) in _glanceRows)
        if (rows.where((row) => row.id == id).firstOrNull case final row?)
          _GlanceTile(title: title, row: row, now: now),
    ];
    final glanceColumns = largeText
        ? 1
        : wide
        ? 4
        : 2;
    final banner = switch (connection?.state) {
      RecordingConnectionState.reconnecting => _StatusBanner(
        icon: Icons.link_off,
        background: colors.errorContainer,
        foreground: colors.onErrorContainer,
        text:
            'Connection lost. ${describeConnectionStatus(connection!)}. '
            'Values below are not updating.',
      ),
      _ when rows.every((row) => row.valueText == null) => _StatusBanner(
        icon: Icons.hourglass_empty,
        background: colors.surfaceContainerHighest,
        foreground: colors.onSurfaceVariant,
        text: 'Waiting for the first values from the vehicle.',
      ),
      _ => null,
    };
    final cards = [
      for (final group in groups) _GroupCard(group: group, now: now),
    ];
    return SafeArea(
      child: RefreshIndicator(
        onRefresh: onRefresh,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.all(16),
          children: [
            if (banner != null) ...[banner, const SizedBox(height: 16)],
            Text(
              'Values are read while this page is open.',
              style: textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 8),
            if (glance.isNotEmpty) ...[
              const _SectionHeader('At a glance'),
              const SizedBox(height: 8),
              ..._tileRows(glance, glanceColumns),
              const SizedBox(height: 24),
            ],
            if (wide)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: _GroupColumn(cards.take(_leftColumnGroups).toList()),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: _GroupColumn(cards.skip(_leftColumnGroups).toList()),
                  ),
                ],
              )
            else
              _GroupColumn(cards),
          ],
        ),
      ),
    );
  }
}

List<Widget> _tileRows(List<Widget> tiles, int columns) => [
  for (var i = 0; i < tiles.length; i += columns) ...[
    if (i > 0) const SizedBox(height: 12),
    IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var j = 0; j < columns; j++) ...[
            if (j > 0) const SizedBox(width: 12),
            Expanded(
              child: i + j < tiles.length ? tiles[i + j] : const SizedBox(),
            ),
          ],
        ],
      ),
    ),
  ],
];

class _GroupColumn extends StatelessWidget {
  const _GroupColumn(this.cards);

  final List<Widget> cards;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      for (var i = 0; i < cards.length; i++) ...[
        if (i > 0) const SizedBox(height: 16),
        cards[i],
      ],
    ],
  );
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader(this.title);

  final String title;

  @override
  Widget build(BuildContext context) => Semantics(
    header: true,
    child: Text(title, style: Theme.of(context).textTheme.titleMedium),
  );
}

class _StatusBanner extends StatelessWidget {
  const _StatusBanner({
    required this.icon,
    required this.background,
    required this.foreground,
    required this.text,
  });

  final IconData icon;
  final Color background;
  final Color foreground;
  final String text;

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    container: true,
    child: Material(
      color: background,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          children: [
            Icon(icon, color: foreground),
            const SizedBox(width: 12),
            Expanded(
              child: Text(text, style: TextStyle(color: foreground)),
            ),
          ],
        ),
      ),
    ),
  );
}

/// How long ago [row]'s value was received; null while it has none.
Duration? _ageOf(VehicleDataRow row, DateTime now) {
  final at = row.receivedAt;
  return at == null ? null : now.difference(at);
}

bool _showsAge(Duration age) => age >= const Duration(minutes: 1);

/// What a row or tile shows below its value: the confidence word and the
/// age, joined with a middle dot; empty when there is nothing to say.
String _supportingLine(VehicleDataRow row, DateTime now) {
  if (row.valueText == null) return 'Not read yet';
  final age = _ageOf(row, now);
  final String? ageText = switch (age) {
    null => null,
    _ when row.stale => _showsAge(age) ? 'Stale, ${describeAge(age)}' : 'Stale',
    _ => _showsAge(age) ? describeAge(age) : null,
  };
  return [
    ?switch (row.confidence) {
      VehicleDataConfidence.candidate => 'Unverified',
      VehicleDataConfidence.estimate => 'Estimate',
      VehicleDataConfidence.verified || VehicleDataConfidence.plausible => null,
    },
    ?ageText,
  ].join(' · ');
}

String _displayValue(VehicleDataRow row) => switch (row.valueText) {
  null => '—',
  final text when row.confidence == VehicleDataConfidence.estimate => '≈ $text',
  final text => text,
};

/// The units the model writes after a number, as screen readers should
/// say them.
const Map<String, String> _spokenUnits = {
  'kWh': 'kilowatt hours',
  'kW': 'kilowatts',
  'Ah': 'amp hours',
  'A': 'amps',
  'mV': 'millivolts',
  'V': 'volts',
  'km/h': 'kilometres per hour',
  'km': 'kilometres',
  '°C': 'degrees Celsius',
  '%': 'percent',
  'bar': 'bar',
  'rpm': 'revolutions per minute',
};

final RegExp _unitAfterNumber = RegExp(
  '(?<=\\d) (${_spokenUnits.keys.map(RegExp.escape).join('|')})(?![A-Za-z/])',
);

String _spokenValue(String text) {
  final signed = text.startsWith('-') ? 'minus ${text.substring(1)}' : text;
  return signed.replaceAllMapped(
    _unitAfterNumber,
    (match) => ' ${_spokenUnits[match[1]]}',
  );
}

String _spokenSentence(String title, VehicleDataRow row, DateTime now) {
  final text = row.valueText;
  if (text == null) return '$title, not read yet';
  final age = _ageOf(row, now);
  final spoken = _spokenValue(text);
  return [
    title,
    row.confidence == VehicleDataConfidence.estimate
        ? 'approximately $spoken'
        : spoken,
    if (row.confidence == VehicleDataConfidence.candidate) 'unverified',
    if (row.stale) 'stale',
    if (age != null && _showsAge(age)) describeAge(age),
  ].join(', ');
}

/// [base] in the colour of [row]'s value: muted while it is stale or not
/// read yet, with figures of equal width.
TextStyle? _valueStyle(
  TextStyle? base,
  VehicleDataRow row,
  ColorScheme colors,
) => base?.copyWith(
  color: row.stale || row.valueText == null
      ? colors.onSurfaceVariant
      : colors.onSurface,
  fontFeatures: const [FontFeature.tabularFigures()],
);

class _GlanceTile extends StatelessWidget {
  const _GlanceTile({
    required this.title,
    required this.row,
    required this.now,
  });

  final String title;
  final VehicleDataRow row;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final supporting = _supportingLine(row, now);
    return Semantics(
      container: true,
      excludeSemantics: true,
      label: _spokenSentence(title, row, now),
      child: Card.filled(
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: textTheme.labelLarge?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                _displayValue(row),
                style: _valueStyle(textTheme.headlineSmall, row, colors),
              ),
              if (supporting.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  supporting,
                  style: textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _GroupCard extends StatelessWidget {
  const _GroupCard({required this.group, required this.now});

  final VehicleDataGroup group;
  final DateTime now;

  @override
  Widget build(BuildContext context) => Card.outlined(
    margin: EdgeInsets.zero,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _SectionHeader(group.title),
          const SizedBox(height: 4),
          for (final row in group.rows) ...[
            _ValueRow(row: row, now: now),
            if (row.id == VehicleDataRowId.moduleVoltages)
              if (row.series case final series? when series.length == 12)
                _ModuleStrip(series: series, stale: row.stale),
          ],
        ],
      ),
    ),
  );
}

class _ValueRow extends StatelessWidget {
  const _ValueRow({required this.row, required this.now});

  final VehicleDataRow row;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final stacked =
        MediaQuery.textScalerOf(context).scale(1) > 1.5 ||
        row.id == VehicleDataRowId.moduleVoltages;
    final supporting = _supportingLine(row, now);
    final label = Text(
      row.label,
      style: textTheme.bodyLarge?.copyWith(color: colors.onSurface),
    );
    final supportingLine = supporting.isEmpty
        ? null
        : Row(
            children: [
              if (row.stale) ...[
                Icon(Icons.schedule, size: 16, color: colors.onSurfaceVariant),
                const SizedBox(width: 4),
              ],
              Flexible(
                child: Text(
                  supporting,
                  style: textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          );
    final value = _displayValue(row);
    final valueStyle = _valueStyle(textTheme.titleMedium, row, colors);
    void open() => _showDetails(context, row);
    return Semantics(
      container: true,
      button: true,
      excludeSemantics: true,
      label: _spokenSentence(row.label, row, now),
      // excludeSemantics also drops the InkWell's own tap action.
      onTap: open,
      onTapHint: 'show details',
      child: InkWell(
        onTap: open,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: stacked
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      label,
                      Text(value, style: valueStyle),
                      ?supportingLine,
                    ],
                  )
                : Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [label, ?supportingLine],
                        ),
                      ),
                      const SizedBox(width: 16),
                      Text(
                        value,
                        style: valueStyle,
                        textAlign: TextAlign.end,
                        softWrap: false,
                      ),
                    ],
                  ),
          ),
        ),
      ),
    );
  }
}

/// How a row's [VehicleDataConfidence] reads in its detail sheet.
(String, String) _confidenceDescription(VehicleDataConfidence confidence) =>
    switch (confidence) {
      VehicleDataConfidence.verified => (
        'Verified',
        "Matches the vehicle's own display.",
      ),
      VehicleDataConfidence.plausible => (
        'Plausible',
        "Behaves as expected, not yet compared with the vehicle's display.",
      ),
      VehicleDataConfidence.candidate => (
        'Candidate',
        'Candidate decoding, may be wrong.',
      ),
      VehicleDataConfidence.estimate => (
        'Estimate',
        'Calculated, not read directly.',
      ),
    };

String _clock(DateTime time) {
  String two(int value) => value.toString().padLeft(2, '0');
  final local = time.toLocal();
  return '${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
}

Future<void> _showDetails(BuildContext context, VehicleDataRow row) =>
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      useSafeArea: true,
      isScrollControlled: true,
      builder: (context) => _DetailSheet(row: row, now: DateTime.now()),
    );

class _DetailSheet extends StatelessWidget {
  const _DetailSheet({required this.row, required this.now});

  final VehicleDataRow row;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final at = row.receivedAt;
    final (word, sentence) = _confidenceDescription(row.confidence);
    Widget line(String name, String text) => Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: '$name: ',
            style: const TextStyle(fontWeight: FontWeight.bold),
          ),
          TextSpan(text: text),
        ],
      ),
      style: textTheme.bodyMedium,
    );
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
      child: SizedBox(
        width: double.infinity,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(row.label, style: textTheme.titleLarge),
            const SizedBox(height: 8),
            Text(_displayValue(row), style: textTheme.headlineSmall),
            const SizedBox(height: 16),
            line(
              'Received',
              at == null
                  ? 'not yet'
                  : '${_clock(at)} (${describeAge(now.difference(at))})',
            ),
            line('Confidence', '$word - $sentence'),
            line('Source', row.source),
            if (row.series case final series?) ...[
              const SizedBox(height: 16),
              for (var i = 0; i < series.length; i++)
                Text(
                  'Module ${i + 1}: ${series[i].toStringAsFixed(3)} V',
                  style: textTheme.bodyMedium,
                ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Where the lowest and highest of [series] are, as indices.
({int lowest, int highest}) _extremes(List<double> series) {
  var lowest = 0;
  var highest = 0;
  for (var i = 1; i < series.length; i++) {
    if (series[i] < series[lowest]) lowest = i;
    if (series[i] > series[highest]) highest = i;
  }
  return (lowest: lowest, highest: highest);
}

/// The 12 module voltages as bars around their mean, the lowest one in the
/// error colour and named in text as well.
class _ModuleStrip extends StatelessWidget {
  const _ModuleStrip({required this.series, required this.stale});

  final List<double> series;
  final bool stale;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final (:lowest, :highest) = _extremes(series);
    final spreadMv = ((series[highest] - series[lowest]) * 1000).round();
    final semantics =
        'Module voltages, lowest module ${lowest + 1} at '
        '${series[lowest].toStringAsFixed(3)} volts, highest module '
        '${highest + 1} at ${series[highest].toStringAsFixed(3)} volts, '
        'spread $spreadMv millivolts';
    return Semantics(
      container: true,
      excludeSemantics: true,
      label: semantics,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              height: 64,
              child: CustomPaint(
                painter: _ModuleStripPainter(
                  series: series,
                  lowest: lowest,
                  barColor: stale ? colors.onSurfaceVariant : colors.primary,
                  lowestColor: stale ? colors.onSurfaceVariant : colors.error,
                  baselineColor: colors.outlineVariant,
                ),
              ),
            ),
            Row(
              children: [
                for (var i = 1; i <= series.length; i++)
                  Expanded(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        '$i',
                        style: textTheme.labelSmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              'Lowest: module ${lowest + 1} · Highest: module ${highest + 1}',
              style: textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }
}

class _ModuleStripPainter extends CustomPainter {
  const _ModuleStripPainter({
    required this.series,
    required this.lowest,
    required this.barColor,
    required this.lowestColor,
    required this.baselineColor,
  });

  final List<double> series;
  final int lowest;
  final Color barColor;
  final Color lowestColor;
  final Color baselineColor;

  /// Deviations below this many volts are drawn to this scale, so noise on
  /// an otherwise even pack does not look dramatic.
  static const double _minScaleV = 0.005;

  @override
  void paint(Canvas canvas, Size size) {
    final mean = series.reduce((a, b) => a + b) / series.length;
    final maxDeviation = series
        .map((v) => (v - mean).abs())
        .reduce(math.max)
        .clamp(_minScaleV, double.infinity);
    final baseline = size.height / 2;
    final reach = baseline - 2;
    final slot = size.width / series.length;
    canvas.drawLine(
      Offset(0, baseline),
      Offset(size.width, baseline),
      Paint()
        ..color = baselineColor
        ..strokeWidth = 1,
    );
    for (var i = 0; i < series.length; i++) {
      final height = (series[i] - mean) / maxDeviation * reach;
      canvas.drawRect(
        Rect.fromLTRB(
          i * slot + 2,
          math.min(baseline, baseline - height),
          (i + 1) * slot - 2,
          math.max(baseline, baseline - height),
        ),
        Paint()..color = i == lowest ? lowestColor : barColor,
      );
    }
  }

  @override
  bool shouldRepaint(_ModuleStripPainter old) =>
      old.series != series ||
      old.lowest != lowest ||
      old.barColor != barColor ||
      old.lowestColor != lowestColor ||
      old.baselineColor != baselineColor;
}
