"""Reads on gated ECUs against the rules that open and shut them."""

from collections.abc import Iterable
from dataclasses import dataclass
from enum import StrEnum

from didscout_logs.sessions import TRANSPORT_OK, Read, Session
from didscout_logs.uds import Negative, Positive

_TRANSPORT_TIMEOUT = "timeout"
_BURST_GAP_MS = 5000


class GateState(StrEnum):
    """Where the gate stood when a gated read was sent."""

    SETTLING = "settling"
    RECOVERING = "recovering"
    OPEN = "open"


@dataclass(frozen=True, slots=True)
class GateRules:
    """The rules a group of ECUs is gated by.

    Attributes:
        gated: Request headers of the gated ECUs.
        shutting: Request headers of the ECUs whose requests shut the
            gate.
        settle_ms: How long after the start of a request to a shutting
            ECU the gated ones stay silent.
        recover_ms: How long the gated ECUs stay silent once the gate
            was shut: after an unanswered request to one of them, and
            after the first request to a shutting ECU that follows an
            answered one.
    """

    gated: frozenset[str]
    shutting: frozenset[str]
    settle_ms: float
    recover_ms: float


@dataclass(frozen=True, slots=True)
class GatedRead:
    """One request to a gated ECU.

    Attributes:
        read: The read; of a grouped request its first DID.
        state: Where the gate stood by the rules when it was sent.
        answered: Whether the ECU answered, positively or with a
            final negative response.
        phase: The recording phase the vehicle was in; None before the
            first phase marker.
    """

    read: Read
    state: GateState
    answered: bool
    phase: str | None


@dataclass(frozen=True, slots=True)
class Burst:
    """Answered requests to gated ECUs in a row.

    Attributes:
        started_ms: When the first request was sent.
        duration_ms: From the first request to the end of the last.
        reads: The number of requests.
        modules: The module ids addressed, in order of first use.
    """

    started_ms: float
    duration_ms: float
    reads: int
    modules: tuple[str, ...]


@dataclass(frozen=True, slots=True)
class GateReport:
    """What one session shows about a gate.

    Attributes:
        reads: Every request to a gated ECU, in order.
        bursts: The runs of answered requests.
        longest_hold_ms: The longest time between two requests to
            shutting ECUs that spans a request to a gated one; None if
            there is none.
    """

    reads: tuple[GatedRead, ...]
    bursts: tuple[Burst, ...]
    longest_hold_ms: float | None


def _exchanges(session: Session) -> Iterable[Read]:
    """Yield one read per request that went onto the bus, in order.

    A grouped request, split into one read per DID, is one request. A
    read that never reached the adapter (write failed, cancelled) is no
    request.
    """
    last_sequence: int | None = None
    for read in session.reads:
        if read.sequence == last_sequence:
            continue
        last_sequence = read.sequence
        if read.transport in (TRANSPORT_OK, _TRANSPORT_TIMEOUT):
            yield read


def analyse_gate(session: Session, rules: GateRules) -> GateReport:
    """Hold a session's requests to gated ECUs against the gate rules.

    A module's ECU is looked up by its request header in the session's
    plan and modules markers; a module without one is ignored.

    Args:
        session: The session.
        rules: The gate rules.

    Returns:
        Every gated request with the state the rules give the gate at
        that moment, the bursts of answered requests and the longest
        time the shutting ECUs went unaddressed around one.
    """
    reads: list[GatedRead] = []
    bursts: list[Burst] = []
    last_shutting_ms: float | None = None
    shut_at_ms: float | None = None
    answered_since_shut = False
    gated_since_shutting = False
    longest_hold_ms: float | None = None
    burst: list[Read] = []

    def close_burst() -> None:
        if burst:
            modules = tuple(dict.fromkeys(read.module for read in burst))
            bursts.append(
                Burst(
                    started_ms=burst[0].started_ms,
                    duration_ms=burst[-1].end_ms - burst[0].started_ms,
                    reads=len(burst),
                    modules=modules,
                )
            )
            burst.clear()

    for read in _exchanges(session):
        header = session.request_headers.get(read.module)
        if header in rules.shutting:
            if gated_since_shutting and last_shutting_ms is not None:
                hold_ms = read.started_ms - last_shutting_ms
                longest_hold_ms = max(longest_hold_ms or 0.0, hold_ms)
            gated_since_shutting = False
            last_shutting_ms = read.started_ms
            if answered_since_shut:
                shut_at_ms = read.started_ms
                answered_since_shut = False
            close_burst()
        elif header in rules.gated:
            gated_since_shutting = True
            if (
                last_shutting_ms is not None
                and read.started_ms - last_shutting_ms < rules.settle_ms
            ):
                state = GateState.SETTLING
            elif shut_at_ms is not None and read.started_ms - shut_at_ms < rules.recover_ms:
                state = GateState.RECOVERING
            else:
                state = GateState.OPEN
            answered = read.transport == TRANSPORT_OK and isinstance(
                read.outcome, Positive | Negative
            )
            reads.append(GatedRead(read, state, answered, session.phase_at(read.started_ms)))
            if answered:
                answered_since_shut = True
                if burst and read.started_ms - burst[-1].end_ms > _BURST_GAP_MS:
                    close_burst()
                burst.append(read)
            else:
                answered_since_shut = False
                shut_at_ms = read.started_ms
                close_burst()
    close_burst()
    return GateReport(tuple(reads), tuple(bursts), longest_hold_ms)
