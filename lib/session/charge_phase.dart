import 'session_markers.dart';

/// Derives the charge phase from the charging power the vehicle reports,
/// one reading at a time.
class ChargePhaseDetector {
  /// The power a reading must exceed to count as charging, in kW.
  static const double chargingAboveKw = 1;

  /// How many readings in a row must agree before the phase changes.
  static const int confirmingReadings = 2;

  DateTime? _lastReadAt;
  int _chargingRun = 0;
  int _idleRun = 0;
  bool _powerSeenInPhase = false;

  /// Takes in the charging power [powerKw] received at [readAt] and returns
  /// the phase to record, or null to keep [current].
  ///
  /// [MarkerPhase.charge] starts after [confirmingReadings] readings in a
  /// row above [chargingAboveKw], unless [speedKmh] is above zero; an
  /// unknown speed does not hold it back. A charge phase in which power was
  /// seen ends in [MarkerPhase.stand] after as many readings in a row at or
  /// below [chargingAboveKw]. One in which none was seen, such as a phase
  /// entered by hand before plugging in, is left alone. A reading taken in
  /// before is ignored, and a null [powerKw] or [readAt] (no fresh reading)
  /// restarts both counts.
  MarkerPhase? update({
    required double? powerKw,
    required DateTime? readAt,
    required int? speedKmh,
    required MarkerPhase? current,
  }) {
    final charging = current == MarkerPhase.charge;
    if (!charging) _powerSeenInPhase = false;
    if (powerKw == null || readAt == null) {
      _chargingRun = 0;
      _idleRun = 0;
      return null;
    }
    if (readAt == _lastReadAt) return null;
    _lastReadAt = readAt;

    if (powerKw > chargingAboveKw) {
      _idleRun = 0;
      _chargingRun++;
      if (charging) {
        _powerSeenInPhase = true;
        return null;
      }
      if (_chargingRun < confirmingReadings || (speedKmh ?? 0) > 0) {
        return null;
      }
      _powerSeenInPhase = true;
      return MarkerPhase.charge;
    }

    _chargingRun = 0;
    if (!_powerSeenInPhase) return null;
    _idleRun++;
    if (_idleRun < confirmingReadings) return null;
    _idleRun = 0;
    return MarkerPhase.stand;
  }
}
