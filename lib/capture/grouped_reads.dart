import 'dart:typed_data';

import 'isotp.dart';

/// Payload length in bytes of every battery management DID the plan reads,
/// by upper-case DID (without the `22` service byte), not counting the
/// two-byte DID echo. A ReadDataByIdentifier reply carries no length field,
/// so these are what a grouped reply is split by.
const Map<String, int> bmsReplyLengths = {
  '1E10': 2,
  '0319': 2,
  '0340': 25,
  '06C7': 2,
  '06C8': 2,
  '0588': 4,
};

final RegExp _readRequest = RegExp(r'^22(?:[0-9A-F]{4})+$');

/// Splits the reply to a grouped ReadDataByIdentifier request into the
/// payload of each requested DID.
///
/// The reply must be a positive one (`62`) from [responseHeader] that
/// consists of exactly the requested DIDs, in request order, each echo
/// followed by exactly the number of bytes [lengths] gives for it, with
/// nothing after the last record. Anything else (a negative response, a
/// missing, reordered or differently sized record, trailing bytes, another
/// responder) yields `null` for the whole read: a reply that does not fit
/// cannot be trusted to put any record where the table says.
///
/// [command] is the request, `22` followed by one or more four-digit DIDs.
/// [response] is the adapter's raw reply text for it. [responseHeader] is
/// the responder to accept (`X` matches any hex digit) or `null` for any.
/// [lengths] maps each DID to its payload length (see [bmsReplyLengths]).
///
/// Returns the payload of each DID, keyed by upper-case DID in request
/// order, or `null` if the reply does not split as described. Also
/// `null` for a [command] that is not `22` plus whole DIDs, repeats a DID
/// or names one missing from [lengths].
Map<String, Uint8List>? splitGroupedReadReply({
  required String command,
  required String response,
  required String? responseHeader,
  required Map<String, int> lengths,
}) {
  final request = command.toUpperCase();
  if (!_readRequest.hasMatch(request)) return null;
  final dids = [
    for (var i = 2; i < request.length; i += 4) request.substring(i, i + 4),
  ];
  if (dids.toSet().length != dids.length) return null;
  if (dids.any((did) => !lengths.containsKey(did))) return null;

  final reply = decodePositiveServiceReply(command, response, responseHeader);
  if (reply == null) return null;
  final payloads = <String, Uint8List>{};
  var offset = 0;
  for (final did in dids) {
    final length = lengths[did]!;
    final end = offset + 2 + length;
    if (end > reply.length ||
        reply[offset] != int.parse(did.substring(0, 2), radix: 16) ||
        reply[offset + 1] != int.parse(did.substring(2), radix: 16)) {
      return null;
    }
    payloads[did] = Uint8List.fromList(reply.sublist(offset + 2, end));
    offset = end;
  }
  return offset == reply.length ? payloads : null;
}
