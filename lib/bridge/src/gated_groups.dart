/// The chassis ECUs the vehicle admits only while its OBD ECUs are left
/// alone, as the gated group obdbridge reads in bursts, and the role every
/// module of a plan or a one-shot batch has in that group.
library;

import 'package:obdbridge/obdbridge.dart';

const String chassisGatedGroupId = 'chassis';

/// Request headers of the ECUs that answer diagnostics only while
/// [chassisShuttingRequestHeaders] are left alone: tyre pressure monitor
/// (`70B`), steering (`712`), brakes (`713`), airbag (`715`), steering
/// column (`70C`), gear selector (`753`) and long range radar (`756`).
///
/// They are deaf for 5.5 s after the start of any request to a shutting
/// ECU. They are deaf for 46 s after one of their own requests went
/// unanswered, and for 46 s after the first request to a shutting ECU that
/// follows an answered request to one of them.
const Set<String> chassisGatedRequestHeaders = {
  '70B',
  '712',
  '713',
  '715',
  '70C',
  '753',
  '756',
};

/// Request headers, in upper case, of further ECUs found to answer only as
/// part of the chassis group. The recording that starts replaces them with
/// the ones its discovery state knows, and its inventory adds what it
/// finds.
final Set<String> learnedChassisRequestHeaders = {};

/// Request headers of the OBD ECUs whose requests make
/// [chassisGatedRequestHeaders] deaf.
const Set<String> chassisShuttingRequestHeaders = {
  '18DA04F1',
  '18DA06F1',
  '18DA07F1',
};

/// The measured 5.5 s after a request to a shutting ECU, with a margin.
const int _chassisSettleMs = 6000;

/// The measured 46 s the group stays deaf once shut, with a margin.
const int _chassisRecoverMs = 47000;

/// How long a burst may last: enough for three discovery slices with their
/// first reads.
const int _chassisMaxOpenMs = 8000;

/// Adapter timing for the first read on each ECU of a burst, which takes
/// 160-440 ms where the ones after it take about 100 ms: adaptive timing
/// off and a reply timeout of 0x7D x 4 ms = 500 ms.
const List<String> _chassisFirstReadSetup = ['ATAT0', 'ATST7D'];

/// The gated group of [chassisGatedRequestHeaders], for a plan's
/// [ObdPlanMessage.gatedGroups].
ObdGatedGroupMessage chassisGatedGroup() => ObdGatedGroupMessage(
  groupId: chassisGatedGroupId,
  settleMs: _chassisSettleMs,
  recoverMs: _chassisRecoverMs,
  maxOpenMs: _chassisMaxOpenMs,
  firstReadSetup: _chassisFirstReadSetup,
);

/// [module] with its role in the chassis group, told by the request header
/// its setup addresses (`ATSH`): a member of the group for one of
/// [chassisGatedRequestHeaders] or [learnedChassisRequestHeaders],
/// shutting it for one of [chassisShuttingRequestHeaders]. A module with
/// any other header, or with a setup without `ATSH`, is returned as it is.
ObdModuleMessage withGatedGroups(ObdModuleMessage module) {
  final requestHeader = _requestHeaderOf(module.setup);
  if (requestHeader == null) return module;
  final gated = isChassisGatedRequestHeader(requestHeader);
  final shuts = chassisShuttingRequestHeaders.contains(
    requestHeader.toUpperCase(),
  );
  if (!gated && !shuts) return module;
  return ObdModuleMessage(
    moduleId: module.moduleId,
    protocol: module.protocol,
    setup: module.setup,
    readDeadlineMs: module.readDeadlineMs,
    exemptFromQuietBackoff: module.exemptFromQuietBackoff,
    gatedGroupId: gated ? chassisGatedGroupId : null,
    shutsGatedGroupIds: shuts ? [chassisGatedGroupId] : null,
  );
}

/// Whether [requestHeader] addresses one of [chassisGatedRequestHeaders]
/// or [learnedChassisRequestHeaders], whatever its letter case.
bool isChassisGatedRequestHeader(String requestHeader) {
  final header = requestHeader.toUpperCase();
  return chassisGatedRequestHeaders.contains(header) ||
      learnedChassisRequestHeaders.contains(header);
}

String? _requestHeaderOf(List<String> setup) {
  for (final command in setup) {
    if (command.startsWith('ATSH')) return command.substring(4);
  }
  return null;
}
