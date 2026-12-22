"""Finding the DID bytes that follow a toggle series.

In a toggle series the owner flips one thing under test back and
forth, tapping at each flip, while the app keeps re-reading a small
set of DIDs. A byte that belongs to the thing changes shortly after
every tap, and its steady value alternates between two states.
"""

from collections import defaultdict
from collections.abc import Sequence
from dataclasses import dataclass
from itertools import pairwise
from typing import Final

from didscout_logs.experiments import (
    STEP_CANCELLED,
    STEP_FINISH,
    STEP_TOGGLE,
    ExperimentRun,
    experiment_runs,
)
from didscout_logs.sessions import Read, Session

_MS_PER_S: Final = 1000
_MIN_ALTERNATION_TOGGLES: Final = 3
_SHOWN_VALUES: Final = 4


@dataclass(frozen=True, slots=True)
class SeriesRun:
    """One toggle series of a session.

    Attributes:
        session_id: The session the series belongs to.
        experiment_id: The experiment's catalog id.
        before_ms: When the series began, in Unix milliseconds.
        toggle_ms: When the owner tapped at each toggle, in order.
        finish_ms: When the series was finished, or None if it was
            not.
        cancel_reason: Why the series was cancelled, or None if it was
            not.
    """

    session_id: str
    experiment_id: str
    before_ms: float
    toggle_ms: tuple[float, ...]
    finish_ms: float | None
    cancel_reason: str | None


@dataclass(frozen=True, slots=True)
class SkippedRun:
    """A toggle series that was not analysed.

    Attributes:
        session_id: The session the series belongs to.
        experiment_id: The experiment's catalog id.
        reason: Why it was left out.
    """

    session_id: str
    experiment_id: str
    reason: str


@dataclass(frozen=True, slots=True)
class ByteResult:
    """How one payload byte behaved around the toggles.

    Attributes:
        module: The module id.
        did: The DID.
        index: The byte's index in the payload.
        hits: The toggles with a change of this byte nearby.
        toggles: The run's toggle count.
        strays: The changes outside every toggle's window.
        alternates: Whether the steady value after the toggles
            alternates between two values; None if the run has too few
            toggles to tell.
        states: The two values of an alternating byte, otherwise its
            first distinct values in order of appearance.
    """

    module: str
    did: str
    index: int
    hits: int
    toggles: int
    strays: int
    alternates: bool | None
    states: tuple[int, ...]


@dataclass(frozen=True, slots=True)
class RunAnalysis:
    """The analysed bytes of one toggle series.

    Attributes:
        run: The series.
        length_s: The series' length from `before` to `finish` in
            seconds.
        reads_per_s: How often the busiest DID was read per second of
            the analysed window.
        bytes: The bytes with at least one hit, best first.
    """

    run: SeriesRun
    length_s: float
    reads_per_s: float
    bytes: tuple[ByteResult, ...]


def series_runs(session: Session) -> list[SeriesRun]:
    """Split a session's experiment markers into toggle series.

    Args:
        session: The session.

    Returns:
        The series, in session order.
    """
    return [_to_series(run) for run in experiment_runs(session) if run.is_series]


def _to_series(run: ExperimentRun) -> SeriesRun:
    return SeriesRun(
        session_id=run.session_id,
        experiment_id=run.experiment_id,
        before_ms=run.steps[0].at_ms,
        toggle_ms=tuple(step.at_ms for step in run.steps if step.step == STEP_TOGGLE),
        finish_ms=run.at(STEP_FINISH),
        cancel_reason=run.cancel_reason,
    )


def skip_reason(run: SeriesRun, min_toggles: int) -> str | None:
    """Tell why a series cannot be analysed.

    Args:
        run: The series.
        min_toggles: The fewest toggles an analysed series needs.

    Returns:
        The reason, or None if the series qualifies.
    """
    if run.cancel_reason is not None:
        return (
            "cancelled"
            if run.cancel_reason == STEP_CANCELLED
            else f"cancelled ({run.cancel_reason})"
        )
    if run.finish_ms is None:
        return "not finished"
    if len(run.toggle_ms) < min_toggles:
        return f"{len(run.toggle_ms)} of {min_toggles} toggles"
    return None


def analyse_toggles(
    sessions: Sequence[Session],
    *,
    before_s: float,
    after_s: float,
    min_toggles: int,
    modules: frozenset[str],
) -> tuple[list[RunAnalysis], list[SkippedRun]]:
    """Analyse every toggle series of the sessions.

    Args:
        sessions: The sessions.
        before_s: How long before a toggle tap a change still counts
            as caused by it.
        after_s: How long after a toggle tap, and after the finish,
            reads are considered.
        min_toggles: The fewest toggles an analysed series needs.
        modules: Only these module ids; empty means every module.

    Returns:
        The analysed series and the skipped ones, each in session
        order.
    """
    analysed: list[RunAnalysis] = []
    skipped: list[SkippedRun] = []
    for session in sessions:
        for run in series_runs(session):
            reason = skip_reason(run, min_toggles)
            if reason is None:
                analysed.append(
                    analyse_run(
                        session.reads, run, before_s=before_s, after_s=after_s, modules=modules
                    )
                )
            else:
                skipped.append(SkippedRun(run.session_id, run.experiment_id, reason))
    return analysed, skipped


def analyse_run(
    reads: Sequence[Read],
    run: SeriesRun,
    *,
    before_s: float,
    after_s: float,
    modules: frozenset[str],
) -> RunAnalysis:
    """Rank the payload bytes of one finished series by toggle response.

    The window runs from `before` to `after_s` after the finish. A
    byte changes when two consecutive positive reads of its DID differ
    in it; the change is dated at the later read's end. Toggle k hits
    a byte if a change lies within [tap - before_s, tap + after_s].
    The steady value after a toggle is the last one seen before the
    next toggle's window opens, or before the window ends.

    Args:
        reads: The session's reads.
        run: A series with a finish step.
        before_s: How long before a tap a change still counts.
        after_s: How long after a tap and after the finish reads
            count.
        modules: Only these module ids; empty means every module.

    Returns:
        The bytes with at least one hit ranked by alternation, hits
        (more first) and strays (fewer first), then by module, DID and
        index.

    Raises:
        ValueError: If the series has no finish step.
    """
    if run.finish_ms is None:
        raise ValueError("series without a finish step")
    window_end = run.finish_ms + after_s * _MS_PER_S
    by_did: defaultdict[tuple[str, str], list[tuple[float, bytes]]] = defaultdict(list)
    for read in reads:
        payload = read.payload
        if (
            payload is not None
            and run.before_ms <= read.end_ms <= window_end
            and (not modules or read.module in modules)
        ):
            by_did[(read.module, read.did)].append((read.end_ms, payload))
    windows = [(tap - before_s * _MS_PER_S, tap + after_s * _MS_PER_S) for tap in run.toggle_ms]
    results: list[ByteResult] = []
    for (module, did), samples in by_did.items():
        samples.sort(key=lambda sample: sample[0])
        for index in range(max(len(payload) for _, payload in samples)):
            series = [(at, payload[index]) for at, payload in samples if len(payload) > index]
            result = _byte_result(module, did, index, series, windows, window_end)
            if result.hits:
                results.append(result)
    results.sort(
        key=lambda r: (r.alternates is not True, -r.hits, r.strays, r.module, r.did, r.index)
    )
    busiest = max((len(samples) for samples in by_did.values()), default=0)
    seconds = (window_end - run.before_ms) / _MS_PER_S
    return RunAnalysis(
        run,
        (run.finish_ms - run.before_ms) / _MS_PER_S,
        busiest / seconds if seconds > 0 else 0.0,
        tuple(results),
    )


def _byte_result(
    module: str,
    did: str,
    index: int,
    series: Sequence[tuple[float, int]],
    windows: Sequence[tuple[float, float]],
    window_end: float,
) -> ByteResult:
    changes = [
        later_at for (_, earlier), (later_at, later) in pairwise(series) if earlier != later
    ]
    hits = sum(any(low <= at <= high for at in changes) for low, high in windows)
    strays = sum(not any(low <= at <= high for low, high in windows) for at in changes)
    steady = _steady_values(series, [low for low, _ in windows[1:]] + [window_end])
    alternates = _alternates(steady) if len(windows) >= _MIN_ALTERNATION_TOGGLES else None
    states: tuple[int, ...]
    if steady is not None and alternates:
        states = (steady[0], steady[1])
    else:
        states = tuple(dict.fromkeys(value for _, value in series))[:_SHOWN_VALUES]
    return ByteResult(module, did, index, hits, len(windows), strays, alternates, states)


def _steady_values(
    series: Sequence[tuple[float, int]], bounds: Sequence[float]
) -> list[int] | None:
    values = [
        next((value for at, value in reversed(series) if at <= bound), None) for bound in bounds
    ]
    return None if None in values else [value for value in values if value is not None]


def _alternates(steady: Sequence[int] | None) -> bool:
    return (
        steady is not None and len(set(steady)) == 2 and all(a != b for a, b in pairwise(steady))
    )
