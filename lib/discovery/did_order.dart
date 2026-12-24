/// DID scan ordering and the moving-vehicle safety blocklist, ported from
/// didscout's `discovery_did_order`/`MOVING_DISCOVERY_BLOCKED_NAME_PARTS`.
library;

/// VIN DIDs -- never read under any mode, by any discovery path.
const Set<String> vinDids = {'F190', 'F802'};

/// The ECU serial number DID -- never read by generic discovery (it isn't
/// a VIN, but carries the same privacy weight).
const String serialNumberDid = 'F18C';

/// DIDs that carry the vehicle identification number although they are not
/// a standard VIN DID: `2C55` on nearly every ECU, `0232` on the gateway,
/// `04E0` and `0911` on the HCP1. Discovery, the survey, focus samples and
/// experiments leave them alone; the one read of the number a recording
/// makes is [finDid] on the gateway.
const Set<String> vinCarryingDids = {'2C55', '0232', '04E0', '0911'};

/// The DID the recording reads once, on the gateway, for the number.
const String finDid = '2C55';

/// Whether [did] (4 upper-case hex digits) is one no generic read may
/// request: a VIN DID, the serial number or a [vinCarryingDids] member.
bool isUnreadableDid(String did) =>
    vinDids.contains(did) ||
    did == serialNumberDid ||
    vinCarryingDids.contains(did);

/// A module's own profile `discover` ranges are scanned first; these are
/// the standardized ranges most likely to answer next.
const List<(int, int)> discoveryPriorityRanges = [
  (0xF180, 0xF1FF),
  (0x0100, 0x0FFF),
  (0x1000, 0x1FFF),
  (0x2000, 0x2FFF),
];

/// Per request header, ranges scanned before everything else: where
/// related VW-group platforms keep outside-temperature and
/// battery-management measurements (for `742` and `18DA0FF1` the Taycan's
/// public signal set, https://github.com/OBDb/Porsche-Taycan), plus, for
/// the HV battery controller at `17FC007B`, the 06xx DIDs it lists itself
/// in DID 0250 and then the rest of 0300-0FFF, where its predicted maximum
/// charging power is still to be found. Telematics (`753`, which carries
/// its own GNSS receiver for emergency calls) and infotainment (`773`)
/// are searched for a vehicle position; where they keep it is not known,
/// so they get the measurement ranges their scan has not reached yet.
/// Climate (`767`) is searched for the half-degree outside and inside
/// temperatures the car displays (`F446` resolves whole degrees only),
/// from where its scan stopped. New ranges go at
/// the end of a list: an ECU keeps its scan position then.
const Map<String, List<(int, int)>> targetedDiscoverRanges = {
  '753': [(0x0100, 0x0FFF), (0x1000, 0x2FFF)],
  '773': [(0x1000, 0x2FFF)],
  '767': [(0x08C2, 0x0FFF), (0x1000, 0x2FFF)],
  '742': [(0x2600, 0x27FF), (0x4700, 0x47FF)],
  '18DA0FF1': [(0x1800, 0x18FF)],
  '17FC007B': [
    (0x1E00, 0x1EFF),
    (0x1800, 0x18FF),
    (0x2A00, 0x2AFF),
    (0x0600, 0x06FF),
    (0x0300, 0x05FF),
    (0x0700, 0x0FFF),
  ],
};

/// Whether [a] and [b] list the same ranges in the same order.
bool sameRanges(List<(int, int)> a, List<(int, int)> b) {
  if (a.length != b.length) {
    return false;
  }
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) {
      return false;
    }
  }
  return true;
}

/// F4xx/F5xx and F8xx stay announcement-only via OBDonUDS; never offered
/// to the generic per-ECU discovery scan.
const List<(int, int)> discoveryExcludedRanges = [
  (0xF400, 0xF5FF),
  (0xF800, 0xF8FF),
];

const (int, int) discoveryFullRange = (0x0000, 0xFFFF);

/// Builds a DID order from [ranges] in order -- skipping the DIDs
/// [isUnreadableDid] names and [discoveryExcludedRanges], and never visiting the
/// same DID twice even if it falls in more than one range.
List<int> _didOrderFrom(Iterable<(int, int)> ranges) {
  final ordered = <int>[];
  final seen = <int>{};

  for (final range in ranges) {
    for (var did = range.$1; did <= range.$2; did++) {
      if (!seen.add(did)) {
        continue;
      }
      final hex = did.toRadixString(16).toUpperCase().padLeft(4, '0');
      if (isUnreadableDid(hex)) {
        continue;
      }
      if (discoveryExcludedRanges.any(
        (excluded) => did >= excluded.$1 && did <= excluded.$2,
      )) {
        continue;
      }
      ordered.add(did);
    }
  }
  return ordered;
}

/// The DIDs [profileRanges] alone contribute -- a prefix of
/// [discoveryDidOrder].
List<int> profileDidOrder(List<(int, int)> profileRanges) =>
    _didOrderFrom(profileRanges);

/// The DIDs most likely to answer for one ECU: [profileRanges] first, then
/// the standardized [discoveryPriorityRanges] -- a prefix of
/// [discoveryDidOrder], used to size scan progress against the DIDs worth
/// chasing rather than the whole 64k DID space.
List<int> priorityDidOrder(List<(int, int)> profileRanges) =>
    _didOrderFrom([...profileRanges, ...discoveryPriorityRanges]);

/// The DID scan order for one ECU's discovery: [priorityDidOrder], then the
/// rest of the DID space ascending.
List<int> discoveryDidOrder(List<(int, int)> profileRanges) => _didOrderFrom([
  ...profileRanges,
  ...discoveryPriorityRanges,
  discoveryFullRange,
]);

/// Substrings (case-insensitive) of an F197 system name that block
/// discovery on that ECU while the vehicle is moving, regardless of any
/// other opt-in -- steering/braking systems should never see discovery
/// traffic while the vehicle is in motion.
const List<String> movingDiscoveryBlockedNameParts = [
  'abs',
  'esc',
  'esp',
  'eps',
  'lenk',
  'steer',
  'airbag',
  'brems',
  'brake',
  'parksp',
  // The gear selector identifies as `GSM`, the long range radar as
  // `WBA Bosch PPE`.
  'gsm',
  'wba',
  'radar',
];

/// True if [f197Name] (an ECU's identified system name, or null if
/// unknown) matches [movingDiscoveryBlockedNameParts] -- or is unknown: an
/// ECU that hasn't told us what it is may well be a steering or braking
/// system, so it fails closed.
bool movingDiscoveryBlocked(String? f197Name) {
  if (f197Name == null) {
    return true;
  }
  final lowered = f197Name.toLowerCase();
  return movingDiscoveryBlockedNameParts.any(lowered.contains);
}
