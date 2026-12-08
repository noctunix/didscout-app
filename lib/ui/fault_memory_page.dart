import 'package:material_ui/material_ui.dart';

import '../capture/fault_memory.dart';

/// One line summing up [memories], e.g. `2 active · 14 stored in 6 of 24
/// ECUs`, or that nothing was read yet.
String describeFaultMemories(List<EcuFaultMemory> memories) {
  final reports = [for (final memory in memories) ?memory.report];
  if (reports.isEmpty) return 'No ECU answered yet';
  final active = reports.fold(
    0,
    (sum, report) => sum + report.inState(DtcState.active).length,
  );
  final stored = reports.fold(
    0,
    (sum, report) => sum + report.inState(DtcState.stored).length,
  );
  final withFaults = reports.where(_hasFaults).length;
  final ecus = reports.length == 1 ? '1 ECU' : '${reports.length} ECUs';
  if (active == 0 && stored == 0) return 'No faults stored in $ecus';
  return '$active active · $stored stored in $withFaults of $ecus';
}

bool _hasFaults(FaultMemoryReport report) =>
    report.dtcs.any((dtc) => dtc.state != DtcState.historyOnly);

/// The recording page's "Fault memory" card: a one-line summary that opens
/// [FaultMemoryPage].
class FaultMemoryCard extends StatelessWidget {
  const FaultMemoryCard({
    super.key,
    required this.memories,
    required this.onTap,
  });

  final List<EcuFaultMemory> memories;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final summary = describeFaultMemories(memories);
    return Card.outlined(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Semantics(
        button: true,
        excludeSemantics: true,
        label: 'Fault memory, $summary',
        onTap: onTap,
        onTapHint: 'show the fault codes',
        child: InkWell(
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                children: [
                  const Icon(Icons.car_repair_outlined),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Fault memory', style: textTheme.titleMedium),
                        Text(summary, style: textTheme.bodySmall),
                      ],
                    ),
                  ),
                  const Icon(Icons.chevron_right),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Every ECU's stored fault codes: ECUs with active or stored faults
/// first, then those without, then those that gave no answer. Rebuilds
/// whenever [listenable] notifies, reading the current list from
/// [memories].
class FaultMemoryPage extends StatelessWidget {
  const FaultMemoryPage({
    super.key,
    required this.listenable,
    required this.memories,
  });

  final Listenable listenable;
  final List<EcuFaultMemory> Function() memories;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Fault memory')),
    body: ListenableBuilder(
      listenable: listenable,
      builder: (context, _) => _FaultMemoryList(memories: memories()),
    ),
  );
}

class _FaultMemoryList extends StatelessWidget {
  const _FaultMemoryList({required this.memories});

  final List<EcuFaultMemory> memories;

  static int _faultCount(EcuFaultMemory memory) => memory.report!.dtcs
      .where((dtc) => dtc.state != DtcState.historyOnly)
      .length;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final withFaults = [
      for (final memory in memories)
        if (memory.report case final report? when _hasFaults(report)) memory,
    ]..sort((a, b) => _faultCount(b).compareTo(_faultCount(a)));
    final clean = [
      for (final memory in memories)
        if (memory.report case final report? when !_hasFaults(report)) memory,
    ];
    final unanswered = [
      for (final memory in memories)
        if (memory.report == null) memory,
    ];
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text(describeFaultMemories(memories), style: textTheme.titleSmall),
        const SizedBox(height: 4),
        Text(
          'Read once per recording. Codes only: the vehicle does not send '
          'descriptions.',
          style: textTheme.bodySmall,
        ),
        for (final memory in withFaults) ...[
          const SizedBox(height: 12),
          _EcuCard(memory: memory),
        ],
        if (clean.isNotEmpty) ...[
          const SizedBox(height: 24),
          Semantics(
            header: true,
            child: Text('No stored faults', style: textTheme.titleSmall),
          ),
          for (final memory in clean) _HistoryOnlyTile(memory: memory),
        ],
        if (unanswered.isNotEmpty) ...[
          const SizedBox(height: 24),
          Semantics(
            header: true,
            child: Text('No fault memory read', style: textTheme.titleSmall),
          ),
          for (final memory in unanswered)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(memory.ecu),
              subtitle: Text('${memory.requestHeader} · ${memory.status}'),
            ),
        ],
      ],
    );
  }
}

class _EcuCard extends StatelessWidget {
  const _EcuCard({required this.memory});

  final EcuFaultMemory memory;

  @override
  Widget build(BuildContext context) {
    final report = memory.report!;
    final active = report.inState(DtcState.active);
    final stored = report.inState(DtcState.stored);
    final history = report.inState(DtcState.historyOnly);
    final textTheme = Theme.of(context).textTheme;
    return Card.outlined(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Semantics(
              header: true,
              child: Text(memory.ecu, style: textTheme.titleMedium),
            ),
            Text(
              '${memory.requestHeader} · ${active.length} active, '
              '${stored.length} stored',
              style: textTheme.bodySmall,
            ),
            const SizedBox(height: 4),
            for (final dtc in [...active, ...stored]) _DtcRow(dtc: dtc),
            if (history.isNotEmpty) _HistoryExpansion(codes: history),
          ],
        ),
      ),
    );
  }
}

class _HistoryOnlyTile extends StatelessWidget {
  const _HistoryOnlyTile({required this.memory});

  final EcuFaultMemory memory;

  @override
  Widget build(BuildContext context) {
    final history = memory.report!.dtcs;
    final subtitle = history.isEmpty
        ? '${memory.requestHeader} · empty'
        : '${memory.requestHeader} · ${history.length} with test history '
              'only';
    if (history.isEmpty) {
      return ListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(memory.ecu),
        subtitle: Text(subtitle),
      );
    }
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      title: Text(memory.ecu),
      subtitle: Text(subtitle),
      children: [for (final dtc in history) _DtcRow(dtc: dtc)],
    );
  }
}

class _HistoryExpansion extends StatelessWidget {
  const _HistoryExpansion({required this.codes});

  final List<StoredDtc> codes;

  @override
  Widget build(BuildContext context) => ExpansionTile(
    tilePadding: EdgeInsets.zero,
    title: Text(
      '${codes.length} more with test history only',
      style: Theme.of(context).textTheme.bodyMedium,
    ),
    children: [for (final dtc in codes) _DtcRow(dtc: dtc)],
  );
}

class _DtcRow extends StatelessWidget {
  const _DtcRow({required this.dtc});

  final StoredDtc dtc;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final (label, color) = switch (dtc.state) {
      DtcState.active => ('active', colors.error),
      DtcState.stored => ('stored', colors.onSurface),
      DtcState.historyOnly => ('history', colors.onSurfaceVariant),
    };
    final flags = dtc.flags.join(', ');
    return Semantics(
      container: true,
      label: '${dtc.code}, $label, $flags',
      excludeSemantics: true,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 96,
                child: Text(
                  dtc.code,
                  style: textTheme.bodyMedium?.copyWith(
                    fontFamily: 'monospace',
                    color: color,
                  ),
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      style: textTheme.labelMedium?.copyWith(color: color),
                    ),
                    Text(
                      flags,
                      style: textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
