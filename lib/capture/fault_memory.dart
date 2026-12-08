/// Decoding of the stored fault codes a `1902FF` (ReadDTCInformation,
/// reportDTCByStatusMask) read returns, per ISO 14229-1 annex D.
library;

/// What a stored fault code's status byte says about it now.
enum DtcState {
  /// The last test failed: the fault is present right now.
  active,

  /// Confirmed, pending or lighting a warning lamp, but not failing at the
  /// moment.
  stored,

  /// Only test bookkeeping (not completed, failed at some point since the
  /// last clear): nothing a workshop would list as a fault.
  historyOnly,
}

/// One fault code with its status byte.
class StoredDtc {
  const StoredDtc({required this.dtc, required this.status});

  /// The three DTC bytes as one big-endian number: two bytes of SAE J2012
  /// code, then the failure type byte.
  final int dtc;

  /// The ISO 14229-1 status byte.
  final int status;

  static const _letters = 'PCBU';

  /// The status bits by name, least significant first.
  static const _flagNames = [
    'testFailed',
    'failedThisCycle',
    'pending',
    'confirmed',
    'notCompletedSinceClear',
    'failedSinceClear',
    'notCompletedThisCycle',
    'warningLight',
  ];

  /// The SAE-style code and the failure type, e.g. `P0A1B-62`.
  String get code {
    final high = dtc >> 16;
    final low = (dtc >> 8) & 0xFF;
    final failureType = dtc & 0xFF;
    String hex(int value, int width) =>
        value.toRadixString(16).toUpperCase().padLeft(width, '0');
    return '${_letters[high >> 6]}${hex((high >> 4) & 0x3, 1)}'
        '${hex(high & 0xF, 1)}${hex(low, 2)}-${hex(failureType, 2)}';
  }

  /// The names of the status bits set, most significant first.
  List<String> get flags => [
    for (var bit = 7; bit >= 0; bit--)
      if (status & (1 << bit) != 0) _flagNames[bit],
  ];

  /// Which [DtcState] [status] puts this code in.
  DtcState get state {
    if (status & 0x01 != 0) return DtcState.active;
    if (status & (0x04 | 0x08 | 0x80) != 0) return DtcState.stored;
    return DtcState.historyOnly;
  }
}

/// One ECU's decoded answer to a fault memory read.
class FaultMemoryReport {
  const FaultMemoryReport({required this.availabilityMask, required this.dtcs});

  /// The status bits the ECU supports.
  final int availabilityMask;

  /// Every code the ECU reported, in reply order.
  final List<StoredDtc> dtcs;

  /// [dtcs] in [state].
  List<StoredDtc> inState(DtcState state) => [
    for (final dtc in dtcs)
      if (dtc.state == state) dtc,
  ];
}

/// Decodes a reportDTCByStatusMask positive [payload]: the bytes after the
/// response's sub-function, i.e. the availability mask followed by one
/// four-byte record (three DTC bytes, one status byte) per code.
///
/// Returns null when [payload] is empty or its records are cut off.
FaultMemoryReport? decodeFaultMemory(List<int> payload) {
  if (payload.isEmpty || (payload.length - 1) % 4 != 0) return null;
  return FaultMemoryReport(
    availabilityMask: payload[0],
    dtcs: [
      for (var i = 1; i < payload.length; i += 4)
        StoredDtc(
          dtc: (payload[i] << 16) | (payload[i + 1] << 8) | payload[i + 2],
          status: payload[i + 3],
        ),
    ],
  );
}

/// The result of reading one ECU's fault memory during a recording.
class EcuFaultMemory {
  const EcuFaultMemory({
    required this.ecu,
    required this.requestHeader,
    required this.status,
    this.report,
  });

  /// The ECU's module id, e.g. `gateway`.
  final String ecu;

  final String requestHeader;

  /// Short outcome text, e.g. `OK (+1401B)`, `NO DATA` or `NRC 12`.
  final String status;

  /// The decoded codes; null when the ECU gave no positive answer or the
  /// answer was cut off.
  final FaultMemoryReport? report;
}
