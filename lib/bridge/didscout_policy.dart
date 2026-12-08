import 'package:obdbridge/obdbridge.dart';

import '../discovery/did_order.dart';

/// didscout's own [CommandPolicy], layered under [HardGuard] (which still
/// rejects VIN/serial reads and any non-read service regardless of this
/// policy). Deliberately narrower than [HardGuard]'s own allow-list:
///
/// - adapter setup/identification commands only, plus `ATST` + two hex
///   digits (adapter response timeout, in 4 ms units) and adaptive timing
///   off/on (`ATAT0`/`ATAT1`),
/// - protocol selection restricted to 6 (11-bit CAN) and 7 (29-bit CAN),
/// - headers restricted to the 11-bit physical range `0x700`-`0x7EF`, the
///   29-bit physical pattern `18DAxxF1`/`18DAF1xx`, the 29-bit VW/Audi
///   physical pattern `17FC00xx`/`17FE00xx`, and the functional broadcast
///   headers `7DF`/`18DB33F1`,
/// - mode 01 reads and UDS ReadDataByIdentifier (`22`) reads of one to
///   [HardGuard.maxDidsPerRead] distinct DIDs, none of them a VIN DID or
///   the ECU serial number DID,
/// - the one ReadDTCInformation request `1902FF` (every stored fault code
///   with its status byte).
class DidscoutPolicy implements CommandPolicy {
  /// UDS ReadDTCInformation, reportDTCByStatusMask with every status bit.
  static const String readDtcByStatusMaskCommand = '1902FF';

  static final RegExp _hex = RegExp(r'^[0-9A-F]+$');
  static final RegExp _headerCommand = RegExp(
    r'^(ATSH|ATCRA|ATFCSH)([0-9A-F]+)$',
  );
  static final RegExp _responseTimeoutCommand = RegExp(r'^ATST[0-9A-F]{2}$');
  static final RegExp _elevenBitPhysical = RegExp(r'^7[0-9A-F]{2}$');
  static final RegExp _twentyNineBitPhysicalRequest = RegExp(
    r'^18DA[0-9A-F]{2}F1$',
  );
  static final RegExp _twentyNineBitPhysicalResponse = RegExp(
    r'^18DAF1[0-9A-F]{2}$',
  );
  static final RegExp _vagPhysicalRequest = RegExp(r'^17FC00[0-9A-F]{2}$');
  static final RegExp _vagPhysicalResponse = RegExp(r'^17FE00[0-9A-F]{2}$');

  static const Set<String> _allowedAdapterCommands = {
    // Setup.
    'ATZ', 'ATE0', 'ATE1', 'ATL0', 'ATL1', 'ATS0', 'ATS1', 'ATH0', 'ATH1',
    // Reply timing: adaptive timing off for one slow module, back on after.
    'ATAT0', 'ATAT1',
    // Identification.
    'ATI', 'ATRV', 'ATDP', 'ATDPN', 'STI', 'STDI',
    // Flow control, fixed to the exact shape buildModuleSetupCommands emits.
    'ATFCSD300000', 'ATFCSM1',
    // Receive filter/mask for the 11-bit manufacturer-ECU discovery sweep:
    // accepts a reply from any header in 0x700-0x7FF, since the ECU that
    // answers a given request header is not known in advance.
    'ATCF700', 'ATCM700',
  };

  static const Set<String> _allowedProtocolSelectCommands = {'ATSP6', 'ATSP7'};

  static const Set<String> _allowedFunctionalHeaders = {'7DF', '18DB33F1'};

  @override
  bool allows(String normalizedCommand) {
    if (normalizedCommand.startsWith('AT') ||
        normalizedCommand.startsWith('ST')) {
      return _allowsAdapterCommand(normalizedCommand);
    }
    if (!_hex.hasMatch(normalizedCommand) ||
        normalizedCommand.length % 2 != 0) {
      return false;
    }
    final service = normalizedCommand.substring(0, 2);
    switch (service) {
      case '01':
        return normalizedCommand.length == 4;
      case '22':
        return _allowsReadDataByIdentifier(normalizedCommand.substring(2));
      case '19':
        return normalizedCommand == readDtcByStatusMaskCommand;
      default:
        return false;
    }
  }

  static bool _allowsReadDataByIdentifier(String didHex) {
    if (didHex.isEmpty ||
        didHex.length % 4 != 0 ||
        didHex.length > 4 * HardGuard.maxDidsPerRead) {
      return false;
    }
    final dids = [
      for (var i = 0; i < didHex.length; i += 4) didHex.substring(i, i + 4),
    ];
    return dids.toSet().length == dids.length &&
        !dids.any((did) => vinDids.contains(did) || did == serialNumberDid);
  }

  static bool _allowsAdapterCommand(String normalized) {
    if (_allowedAdapterCommands.contains(normalized) ||
        _allowedProtocolSelectCommands.contains(normalized) ||
        _responseTimeoutCommand.hasMatch(normalized)) {
      return true;
    }
    final headerMatch = _headerCommand.firstMatch(normalized);
    if (headerMatch != null) {
      return _isAllowedHeader(headerMatch.group(2)!);
    }
    return false;
  }

  static bool _isAllowedHeader(String header) {
    if (_allowedFunctionalHeaders.contains(header)) {
      return true;
    }
    if (header.length == 3) {
      if (!_elevenBitPhysical.hasMatch(header)) {
        return false;
      }
      final value = int.parse(header, radix: 16);
      return value >= 0x700 && value <= 0x7EF;
    }
    if (header.length == 8) {
      return _twentyNineBitPhysicalRequest.hasMatch(header) ||
          _twentyNineBitPhysicalResponse.hasMatch(header) ||
          _vagPhysicalRequest.hasMatch(header) ||
          _vagPhysicalResponse.hasMatch(header);
    }
    return false;
  }
}
