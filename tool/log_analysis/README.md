# didscout-logs

Offline analysis of the app's recording logs: the buffer `<session>.jsonl`
and its marker sidecar `<session>.jsonl.markers.jsonl`. Read-only; it never
writes into the logs directory.

## Setup

Needs [uv](https://docs.astral.sh/uv/) and Python 3.12 or newer.

```sh
cd tool/log_analysis
uv sync
```

## Usage

Run from anywhere inside the Flutter project: by default the tool reads
`logs/` next to the enclosing `pubspec.yaml`. `--logs DIR` points elsewhere,
`--sessions PREFIX...` picks sessions by id prefix (default: all).
`uv run didscout-logs <command> --help` lists every option.

```sh
# Rank every DID byte offset (u8, u16, s16 big-endian) by how well a line
# value = a*x + b reproduces the typed display readings.
uv run didscout-logs fit soc
uv run didscout-logs fit battery_temp --module bms --max-gap 300 --min-n 5

# Old sessions recorded the predicted maximum as charge_power.
uv run didscout-logs fit charge_power_max \
    --alias charge_power=charge_power_max --before 2026-11-02

# Every non-ok read by module, DID and transport, with the reply decoded.
uv run didscout-logs timeouts --transport timeout

# Runs of >= 10 consecutive writeFailed reads and what came right before.
uv run didscout-logs bursts --sessions 0123abcd

# Per experiment run: DIDs whose payload changed from before to after.
uv run didscout-logs experiments --module climate

# Toggle series: bytes that change within 3 s before to 6 s after each tap
# and settle alternately on two values.
uv run didscout-logs toggles --module climate --before-s 3 --after-s 6

# One DID over time, decoded, with the owner's readings interleaved.
uv run didscout-logs series bms 1E10 --decode 'u16@0*0.125-40' \
    --quantity battery_temp --changes-only

# The one-shot testplan check's probes: outcomes and the latest decode.
uv run didscout-logs testplan --sessions 0123abcd

# DIDs that could carry the GNSS position, ranked by how well the distance
# between decoded positions matches the distance driven. Prints no coordinates.
uv run didscout-logs gps --min-steps 20 --top 10

# ECUs that answer only while others are left alone: how their requests fared
# with the gate open, settling or recovering.
uv run didscout-logs gate --gated 7A1 7A2 --shutting 18DA99F1
# The same per recording phase: whether the rules hold depends on the
# vehicle's state.
uv run didscout-logs gate --gated 7A1 7A2 --shutting 18DA99F1 --by-phase
```

### How the commands decide

- **grouped reads**: a `22` request for several DIDs is split into one
  sample per DID where its reply allows exactly one segmentation. A DID's
  data length is learned per module from its positive single-DID reads in
  all loaded sessions (`--sessions` narrows that too; a DID seen with two
  lengths is unknown). A DID of unknown length splits only as the last one
  answered, since otherwise it could also have swallowed the following
  echoes. Other grouped replies stay one read under the combined DID and
  `fit` reports how many were split and left unsplit.
- **fit**: each reading is paired with the two positive samples of a DID
  that bracket it in time within its session (reply time), and every
  feature is interpolated linearly between them. Pairs farther apart than
  `--max-gap` seconds (default 120) are skipped. Candidates need `--min-n`
  readings (default 10) and are ranked by the 90th-percentile absolute
  error (nearest rank), then the maximum. SoC readings with source
  `confirmed` are left out.
- **timeouts**: replies are reassembled from the ISO-TP frames and decoded
  into positive, final NRC, responsePending without a final answer,
  incomplete, `NO DATA`, empty or unrecognized.
- **bursts**: shows the non-positive reads right before each run (start
  relative to the run), the gap from the end of the previous read, and the
  time until the next positive read.
- **experiments**: compares each DID's last payload between the `before`
  and the following step with its first payload after `after` (and after
  `undone`, if recorded; the window between `undo` and `undone` is when
  the owner takes the action back and is left out). The markers do not name the target ECUs, so every
  module read in both windows is listed; `~` marks a DID that changed
  within the before window on its own.
- **toggles**: a series runs from `before` over the `toggle` taps to
  `finish`; one that is cancelled, unfinished or has fewer than
  `--min-toggles` taps is listed as skipped. For every byte of every DID
  read in `[before, finish + --after-s]`, a change is two consecutive
  positive reads differing in it, dated at the later read's end. A tap
  hits a byte if a change falls in `[tap - --before-s, tap + --after-s]`;
  changes outside every such window are strays. The byte alternates if
  its steady value after each tap (the last one seen before the next
  tap's window opens, or before the window ends) runs A, B, A, B; this
  needs 3 taps, else `n/a`. Bytes without a hit are left out; the rest are
  ranked by alternation, hits, then strays. The `experiments` command
  leaves series out.
- **gps**: for every DID (VIN and serial DIDs excluded) and every pair of
  32-bit signed values 4 or 8 bytes apart, in both byte orders and at the
  scales 1e-5, 1e-6, 1e-7, 1/3600000 and 180/2^31, the haversine distance
  between consecutive positive samples of a session is compared with the
  trapezoidal integral of the speed (`module7` `F40D`, byte 0, km/h) over
  the same interval. Steps whose interval is not covered by speed samples
  or spans more than 60 s between two of them are skipped. A pair needs
  `--min-steps` usable steps (default 10), non-constant values inside
  [-90, 90] and [-180, 180], and must move less than 0.05 km in every
  step where less than 0.05 km was driven. Pairs are ranked by the
  90th-percentile absolute difference (nearest rank), then the median;
  `ratio` is summed straight-line over summed driven distance, a bit below
  1 for a real position. Decoded coordinates are never printed.
- **gate**: a request counts if it reached the bus (transport `ok` or
  `timeout`); a grouped request is one request. A module's ECU is the
  request header its `plan` or `modules` marker gives it. The gate is
  *settling* for `--settle-s` after the start of any request to a shutting
  ECU. It is *recovering* for `--recover-s` after an unanswered request to
  a gated ECU and after the first shutting request that follows an answered
  one; settling wins where both apply. Otherwise it is *open*. An answer is
  a positive or a final negative response. Each column shows answered/all
  requests in that state. A burst is a run of answered requests without a
  shutting request or a pause of more than 5 s in between; the longest hold
  is the longest time between two shutting requests around a gated one.
  Unanswered requests at an open gate contradict the rules and are listed.
- **series** `--decode` takes `<u|s><bits>@<offset>[*<scale>][<+|-><add>]`,
  big-endian, bits 8/16/24/32.
- **testplan**: a mode 01 functional reply is decoded per responding
  header; the gateway and tyre pressure hypotheses are decoded too but
  always labelled `unverified` unless noted `verified`, since they come
  from a research dossier or another car's public catalogue and have not
  been checked on this car.

## Checks

```sh
scripts/check.sh
```

Tests use synthetic fixtures built in `tests/synthetic.py`; real captures
never go into the repository.
