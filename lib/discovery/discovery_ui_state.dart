/// Derives what the recording page's "Scouting" card shows from a
/// [DiscoveryEngine]'s current state -- kept separate from the engine
/// itself so it can be recomputed on every tick without touching anything
/// that persists.
library;

import 'discovery_engine.dart';
import 'inventory.dart';

/// What the discovery engine is currently doing, for display.
enum DiscoveryActivity {
  /// Running (or about to run) one-shot ECU inventory.
  inventory,

  /// Reading a DID batch from a known ECU.
  scanning,

  /// Nothing eligible to scan right now because the vehicle is moving and
  /// "scout while driving" is off, or every remaining ECU is
  /// safety-blocklisted while moving.
  waitingMoving,

  /// Every ECU with pending work is currently paused asleep.
  waitingAsleep,

  /// Nothing left to do: every known ECU is fully scanned and not asleep.
  idle,
}

/// Snapshot of discovery progress/activity for the recording page's
/// "Scouting" card.
class DiscoveryUiState {
  const DiscoveryUiState({
    required this.ecuCount,
    required this.whileMoving,
    required this.standstillOnly,
    required this.totalChecked,
    required this.totalHits,
    required this.sessionHits,
    required this.readsPerMinute,
    required this.activity,
    this.scanningEcuName,
  });

  /// Number of ECUs known so far (seeded plus discovered).
  final int ecuCount;

  /// Scan progress of the ECUs scanned while moving, against their
  /// priority DID ranges (see `DiscoveryEngine.scanProgress`).
  final GroupScanProgress whileMoving;

  /// Scan progress of the ECUs scanned only at standstill, against their
  /// priority DID ranges (see `DiscoveryEngine.scanProgress`).
  final GroupScanProgress standstillOnly;

  /// Total DIDs checked (any outcome) across every known ECU, regardless
  /// of range -- shown alongside [whileMoving] and [standstillOnly] since
  /// their percentages, denominated against priority ranges only, cap at
  /// 100% long before scanning is actually exhausted.
  final int totalChecked;

  /// Total DIDs discovered across every known ECU, ever (persisted).
  final int totalHits;

  /// DIDs discovered during the recording currently in progress.
  final int sessionHits;

  /// [ScoutStatus.readsPerMinute] at the moment this snapshot was built --
  /// the Scouting card's own prominent reads/min KPI.
  final int readsPerMinute;

  final DiscoveryActivity activity;

  /// The ECU currently being scanned's display name, set only when
  /// [activity] is [DiscoveryActivity.scanning].
  final String? scanningEcuName;
}

/// Builds a [DiscoveryUiState] from [engine]'s current state, [stationary]
/// (the same flag passed to [DiscoveryEngine.pump]), and [sessionHits]
/// (tracked by the caller, since the engine itself has no notion of "this
/// recording" vs. "ever"). [allowedToRun] is the caller's own, higher-level
/// gate on top of [stationary] -- e.g. [AppSettings.scoutWhileDriving]
/// being off while moving -- false short-circuits straight to
/// [DiscoveryActivity.waitingMoving] without even asking [engine] whether
/// it has scannable work, since the caller isn't calling
/// [DiscoveryEngine.pump] this tick either way.
DiscoveryUiState buildDiscoveryUiState({
  required DiscoveryEngine engine,
  required bool stationary,
  required DateTime now,
  required int sessionHits,
  bool allowedToRun = true,
}) {
  final progress = engine.scanProgress();
  final totalHits = engine.state.ecus.values.fold<int>(
    0,
    (sum, ecu) => sum + ecu.discovered.length,
  );
  final readsPerMinute = engine.scoutStatus(now).readsPerMinute;

  if (!allowedToRun) {
    return DiscoveryUiState(
      ecuCount: progress.ecuCount,
      whileMoving: progress.whileMoving,
      standstillOnly: progress.standstillOnly,
      totalChecked: progress.totalChecked,
      totalHits: totalHits,
      sessionHits: sessionHits,
      readsPerMinute: readsPerMinute,
      activity: DiscoveryActivity.waitingMoving,
    );
  }

  // Mirrors `DiscoveryEngine.pump`'s own order: inventory runs before any
  // ECU scan batch while stationary, so it takes display priority too. An
  // 11-bit sweep through a gated group runs alongside the scan instead,
  // one address per burst, and does not hold it up.
  final incompleteInventory = !engine.state.inventoryStagesDone.containsAll([
    if (engine.sweepGatedGroupId == null) 'ecus11',
    ecu29Scheme.stage,
    vag29Scheme.stage,
  ]);
  if (stationary && incompleteInventory) {
    return DiscoveryUiState(
      ecuCount: progress.ecuCount,
      whileMoving: progress.whileMoving,
      standstillOnly: progress.standstillOnly,
      totalChecked: progress.totalChecked,
      totalHits: totalHits,
      sessionHits: sessionHits,
      readsPerMinute: readsPerMinute,
      activity: DiscoveryActivity.inventory,
    );
  }

  // An ECU with a slice already in flight still has pending work by
  // `hasDiscoveryWork`'s own accounting (nothing advances until that
  // slice is finalized), so it is still reported as `scanning` here, not
  // `idle`/`waiting*` -- it genuinely is being scanned, just not given a
  // second slice on top of the one it already has out.
  final nextEcuId = engine.selectNextEcuForScan(
    stationary: stationary,
    now: now,
  );
  if (nextEcuId != null) {
    final ecu = engine.state.ecus[nextEcuId]!;
    return DiscoveryUiState(
      ecuCount: progress.ecuCount,
      whileMoving: progress.whileMoving,
      standstillOnly: progress.standstillOnly,
      totalChecked: progress.totalChecked,
      totalHits: totalHits,
      sessionHits: sessionHits,
      readsPerMinute: readsPerMinute,
      activity: DiscoveryActivity.scanning,
      scanningEcuName: ecu.f197Name ?? nextEcuId,
    );
  }

  DiscoveryActivity activity;
  if (!stationary &&
      engine.state.ecus.keys.any((id) => engine.hasDiscoveryWork(id, now))) {
    // Work exists but every eligible ECU is either blocked by the moving
    // restriction or itself safety-blocklisted (see
    // `movingDiscoveryBlocked`) -- either way, it's waiting on the vehicle
    // to stop, not asleep.
    activity = DiscoveryActivity.waitingMoving;
  } else if (engine.state.ecus.values.any(
    (ecu) => ecu.asleepUntil != null && now.isBefore(ecu.asleepUntil!),
  )) {
    activity = DiscoveryActivity.waitingAsleep;
  } else {
    activity = DiscoveryActivity.idle;
  }

  return DiscoveryUiState(
    ecuCount: progress.ecuCount,
    whileMoving: progress.whileMoving,
    standstillOnly: progress.standstillOnly,
    totalChecked: progress.totalChecked,
    totalHits: totalHits,
    sessionHits: sessionHits,
    readsPerMinute: readsPerMinute,
    activity: activity,
  );
}
