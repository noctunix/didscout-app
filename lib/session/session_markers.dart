import 'package:flutter/foundation.dart';

import '../capture/readings.dart';

/// The driving/charging phase a [PhaseMarker] records.
enum MarkerPhase { drive, charge, stand, park }

/// The step of a guided experiment an [ExperimentMarker] records: the
/// "before" reads start, the owner is shown the action, the owner tapped
/// "Done" and the "after" reads start, the owner is shown how to undo the
/// action, the owner tapped "Done" and the "undone" reads start, or the
/// run failed before its result.
///
/// A toggle series run ([Experiment.isSeries]) records [before] when its
/// dense reads start, one [toggle] each time the owner switches the thing
/// under test, and [finish] when the owner ends it.
enum ExperimentStep {
  before,
  action,
  after,
  undo,
  undone,
  cancelled,
  toggle,
  finish,
}

/// Why an experiment run ended without a result; the name is what an
/// [ExperimentMarker] records as its `reason`.
enum ExperimentFailure {
  /// The owner cancelled it.
  cancelled,

  /// The vehicle started moving, or its speed became unknown or stale.
  moving,

  /// The recording ended.
  recordingStopped,

  /// The adapter did not accept the reads.
  rejected,

  /// No target ECU returned a value.
  noAnswer,
}

/// A single, immutable entry in a session's marker log, and the exact JSON
/// shape ([toJson]) the marker sidecar file (`<buffer>.markers.jsonl`)
/// records it as — one object per line, parsed by another component, so
/// keys and spellings here are fixed, not just documentation.
@immutable
sealed class SessionMarker {
  const SessionMarker();

  /// The time this marker sorts and displays by: the phase/note/event
  /// timestamp, or a reading's [ReadingMarker.readAt] — the moment the tile
  /// was tapped, not when it was saved.
  DateTime get timestamp;

  Map<String, dynamic> toJson();
}

class PhaseMarker extends SessionMarker {
  const PhaseMarker({required this.at, required this.phase});

  final DateTime at;
  final MarkerPhase phase;

  @override
  DateTime get timestamp => at;

  @override
  Map<String, dynamic> toJson() => {
    'type': 'phase',
    'phase': phase.name,
    'at': at.toIso8601String(),
  };
}

class NoteMarker extends SessionMarker {
  const NoteMarker({required this.at, required this.text});

  final DateTime at;
  final String text;

  @override
  DateTime get timestamp => at;

  @override
  Map<String, dynamic> toJson() => {
    'type': 'note',
    'text': text,
    'at': at.toIso8601String(),
  };
}

class EventMarker extends SessionMarker {
  const EventMarker({required this.at, required this.label});

  final DateTime at;
  final String label;

  @override
  DateTime get timestamp => at;

  @override
  Map<String, dynamic> toJson() => {
    'type': 'event',
    'label': label,
    'at': at.toIso8601String(),
  };
}

class ExperimentMarker extends SessionMarker {
  const ExperimentMarker({
    required this.at,
    required this.id,
    required this.step,
    this.reason,
  }) : assert((step == ExperimentStep.cancelled) == (reason != null));

  final DateTime at;

  /// The experiment's stable catalog id.
  final String id;

  final ExperimentStep step;

  /// Why the run failed; set exactly on an [ExperimentStep.cancelled]
  /// step, and written only then.
  final ExperimentFailure? reason;

  @override
  DateTime get timestamp => at;

  @override
  Map<String, dynamic> toJson() => {
    'type': 'experiment',
    'id': id,
    'step': step.name,
    'reason': ?reason?.name,
    'at': at.toIso8601String(),
  };
}

class ReadingMarker extends SessionMarker {
  const ReadingMarker({
    required this.quantity,
    required this.value,
    required this.unit,
    required this.readAt,
    required this.savedAt,
    required this.source,
    this.prefill,
    this.prefillOrigin,
    this.liveValue,
    this.liveReadAt,
    this.liveSource,
    this.speedKmh,
  });

  final ReadingQuantity quantity;
  final num value;
  final String unit;

  /// The moment the tile was tapped — this marker's [timestamp].
  final DateTime readAt;

  /// The moment Save was tapped.
  final DateTime savedAt;

  final ReadingSource source;

  /// The value the entry sheet was prefilled with, or null if it opened
  /// empty.
  final num? prefill;

  /// Where [prefill] came from; null exactly when [prefill] is.
  final PrefillOrigin? prefillOrigin;

  /// The vehicle's own live value for this quantity at read time, if any.
  final num? liveValue;

  /// When the vehicle sent [liveValue], recorded only for values held long
  /// after they were read (the tyres); null otherwise.
  final DateTime? liveReadAt;

  /// The wire name of the source that produced [liveValue]
  /// ([SocSource.wireName] or [chargePowerMaxLiveSource]), recorded for the
  /// state of charge and the predicted maximum charging power only.
  final String? liveSource;

  /// The vehicle's live speed at read time, if any.
  final num? speedKmh;

  @override
  DateTime get timestamp => readAt;

  @override
  Map<String, dynamic> toJson() => {
    'type': 'reading',
    'quantity': quantity.wireName,
    'value': value,
    'unit': unit,
    'read_at': readAt.toIso8601String(),
    'saved_at': savedAt.toIso8601String(),
    'source': source.name,
    'prefill': prefill,
    'prefill_origin': prefillOrigin?.name,
    'live_value': liveValue,
    'live_read_at': liveReadAt?.toIso8601String(),
    'live_source': liveSource,
    'speed_kmh': speedKmh,
  };
}

/// An in-memory, append-only, time-ordered log of markers for the current
/// recording session. Notifies listeners whenever a marker is added.
class SessionMarkerLog extends ChangeNotifier {
  SessionMarkerLog({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;
  final List<SessionMarker> _markers = [];

  /// Markers in the order they were added (oldest first).
  List<SessionMarker> get markers => List.unmodifiable(_markers);

  /// The most recently added phase marker's phase, or null if none yet.
  MarkerPhase? get currentPhase {
    for (final marker in _markers.reversed) {
      if (marker is PhaseMarker) {
        return marker.phase;
      }
    }
    return null;
  }

  /// The most recently added reading for [quantity], or null if none yet.
  /// With [maxAge], also null when that reading was taken more than
  /// [maxAge] ago.
  num? lastValueFor(ReadingQuantity quantity, {Duration? maxAge}) {
    for (final marker in _markers.reversed) {
      if (marker is ReadingMarker && marker.quantity == quantity) {
        if (maxAge != null && _clock().difference(marker.readAt) > maxAge) {
          return null;
        }
        return marker.value;
      }
    }
    return null;
  }

  void addPhase(MarkerPhase phase) {
    _markers.add(PhaseMarker(at: _clock().toUtc(), phase: phase));
    notifyListeners();
  }

  /// Re-adds a phase already recorded at [at] in an earlier sidecar, so
  /// [currentPhase] survives this log being recreated mid-recording.
  void restorePhase(MarkerPhase phase, DateTime at) {
    _markers.add(PhaseMarker(at: at.toUtc(), phase: phase));
    notifyListeners();
  }

  void addNote(String text) {
    _markers.add(NoteMarker(at: _clock().toUtc(), text: text));
    notifyListeners();
  }

  void addEvent(String label) {
    _markers.add(EventMarker(at: _clock().toUtc(), label: label));
    notifyListeners();
  }

  /// Records [step] of the experiment [id]; [reason] is required on, and
  /// only allowed on, an [ExperimentStep.cancelled] step.
  void addExperimentStep(
    String id,
    ExperimentStep step, {
    ExperimentFailure? reason,
  }) {
    _markers.add(
      ExperimentMarker(
        at: _clock().toUtc(),
        id: id,
        step: step,
        reason: reason,
      ),
    );
    notifyListeners();
  }

  void addReading({
    required ReadingQuantity quantity,
    required num value,
    required String unit,
    required DateTime readAt,
    required ReadingSource source,
    num? prefill,
    PrefillOrigin? prefillOrigin,
    num? liveValue,
    DateTime? liveReadAt,
    String? liveSource,
    num? speedKmh,
  }) {
    _markers.add(
      ReadingMarker(
        quantity: quantity,
        value: value,
        unit: unit,
        readAt: readAt.toUtc(),
        savedAt: _clock().toUtc(),
        source: source,
        prefill: prefill,
        prefillOrigin: prefillOrigin,
        liveValue: liveValue,
        liveReadAt: liveReadAt?.toUtc(),
        liveSource: liveSource,
        speedKmh: speedKmh,
      ),
    );
    notifyListeners();
  }
}
