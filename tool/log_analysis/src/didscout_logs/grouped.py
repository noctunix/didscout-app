"""Splitting grouped ReadDataByIdentifier payloads into records."""

from collections.abc import Mapping, Sequence
from dataclasses import dataclass
from functools import cache

from didscout_logs.uds import DID_LENGTH

_MAX_SEGMENTATIONS = 2


@dataclass(frozen=True, slots=True)
class Record:
    """One DID's answer inside a grouped reply.

    Attributes:
        did: The two-byte DID.
        data: The bytes after the DID echo.
    """

    did: bytes
    data: bytes


def split_payload(
    dids: Sequence[bytes], payload: bytes, lengths: Mapping[bytes, int]
) -> list[Record] | None:
    """Split a grouped positive payload at its DID echoes.

    The payload is the reply after the service id: for each answered
    DID, in request order, its echo and its data, with no length fields
    and unsupported DIDs omitted (ISO 14229-1, 10.2). A DID with a
    known data length ends where that length says; one without may end
    at any later position that is the end of the payload or the echo of
    a DID requested after it. The payload splits only if exactly one
    segmentation covers all of it.

    Args:
        dids: The requested two-byte DIDs, distinct, in request order.
        payload: The positive response payload.
        lengths: Data length (echo excluded) of the DIDs known to have
            one; DIDs missing from it may have any non-empty length.

    Returns:
        The records in request order, or None if no segmentation or
        more than one fits.
    """

    @cache
    def walk(position: int, first: int) -> tuple[tuple[Record, ...], ...]:
        if position == len(payload):
            return ((),)
        found: list[tuple[Record, ...]] = []
        start = position + DID_LENGTH
        for index in range(first, len(dids)):
            did = dids[index]
            if payload[position:start] != did:
                continue
            ends = [start + lengths[did]] if did in lengths else range(start + 1, len(payload) + 1)
            for end in ends:
                if end > len(payload):
                    break
                for tail in walk(end, index + 1):
                    found.append((Record(did, payload[start:end]), *tail))
                    if len(found) == _MAX_SEGMENTATIONS:
                        return tuple(found)
        return tuple(found)

    segmentations = walk(0, 0)
    return list(segmentations[0]) if len(segmentations) == 1 else None
