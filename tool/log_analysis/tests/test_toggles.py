from collections.abc import Callable
from pathlib import Path

import pytest

from didscout_logs.cli import main
from didscout_logs.experiments import experiment_runs
from didscout_logs.sessions import ExperimentStep, Read, Session
from didscout_logs.toggles import RunAnalysis, SkippedRun, analyse_toggles
from didscout_logs.uds import Positive
from tests.synthetic import BASE_MS, SessionLog

S = 1000
EXPERIMENT = "door"
TAPS = (10, 30, 50, 70)
FINISH = 80


def make_read(module: str, did: bytes, at_s: float, payload: bytes, sequence: int) -> Read:
    return Read(
        session_id="aaaa0001",
        sequence=sequence,
        module=module,
        request=bytes([0x22]) + did,
        started_ms=int(BASE_MS + at_s * S),
        received_ms=int(BASE_MS + at_s * S + 100),
        duration_ns=100_000_000,
        transport="ok",
        one_shot=False,
        reply_text="",
        outcome=Positive(payload),
    )


def step(name: str, at_s: float, experiment_id: str = EXPERIMENT) -> ExperimentStep:
    return ExperimentStep(experiment_id, name, BASE_MS + at_s * S, None)


def series_steps(
    taps: tuple[int, ...] = TAPS, last: str = "finish", at_s: float = FINISH
) -> tuple[ExperimentStep, ...]:
    return (step("before", 0), *(step("toggle", tap) for tap in taps), step(last, at_s))


def make_session(reads: list[Read], steps: tuple[ExperimentStep, ...]) -> Session:
    return Session("aaaa0001", BASE_MS, tuple(reads), (), steps, {})


def sampled(
    payload_at: Callable[[float], bytes], module: str = "climate", did: bytes = b"\x01\x00"
) -> list[Read]:
    return [make_read(module, did, t, payload_at(t), t) for t in range(1, 90, 2)]


def analyse(
    session: Session, *, modules: frozenset[str] = frozenset(), min_toggles: int = 2
) -> tuple[list[RunAnalysis], list[SkippedRun]]:
    return analyse_toggles(
        [session], before_s=3, after_s=6, min_toggles=min_toggles, modules=modules
    )


def door_payload(at_s: float) -> bytes:
    flips = sum(at_s >= tap + 1 for tap in TAPS)
    drift = int(at_s >= 11)
    wander = 0 if at_s < 11 else 1 if at_s < 22 else 2
    return bytes([flips % 2, drift, wander, 7])


def test_alternating_byte_ranks_above_drift_and_stray() -> None:
    session = make_session(sampled(door_payload), series_steps())
    analysed, skipped = analyse(session)
    assert skipped == []
    (result,) = analysed
    by_index = {byte.index: byte for byte in result.bytes}
    assert [byte.index for byte in result.bytes] == [0, 1, 2]
    alternating, drift, wander = (by_index[0], by_index[1], by_index[2])
    assert (alternating.hits, alternating.toggles, alternating.strays) == (4, 4, 0)
    assert alternating.alternates is True
    assert alternating.states == (1, 0)
    assert (drift.hits, drift.strays, drift.alternates) == (1, 0, False)
    assert drift.states == (0, 1)
    assert (wander.hits, wander.strays, wander.alternates) == (1, 1, False)
    assert wander.states == (0, 1, 2)
    assert {byte.module for byte in result.bytes} == {"climate"}
    assert {byte.did for byte in result.bytes} == {"0100"}


def test_run_summary_reports_length_and_read_rate() -> None:
    session = make_session(sampled(door_payload), series_steps())
    (result,), _ = analyse(session)
    assert result.length_s == FINISH
    # 43 reads end inside the window [0 s, finish + 6 s] of 86 s.
    assert result.reads_per_s == pytest.approx(0.5)
    assert len(result.run.toggle_ms) == len(TAPS)


def test_change_outside_every_window_is_not_a_hit() -> None:
    def payload(at_s: float) -> bytes:
        return bytes([int(at_s >= 22)])

    (result,), _ = analyse(make_session(sampled(payload), series_steps()))
    assert result.bytes == ()


def test_byte_missing_from_short_payloads_does_not_change() -> None:
    reads = [
        make_read("climate", b"\x01\x00", t, bytes([0, 0]) if t % 4 == 1 else bytes([0]), t)
        for t in range(1, 90, 2)
    ]
    (result,), _ = analyse(make_session(reads, series_steps()))
    assert result.bytes == ()


def test_two_toggles_cannot_tell_alternation() -> None:
    def payload(at_s: float) -> bytes:
        return bytes([sum(at_s >= tap + 1 for tap in (10, 30)) % 2])

    session = make_session(sampled(payload), series_steps((10, 30), at_s=50))
    (result,), _ = analyse(session)
    (byte,) = result.bytes
    assert (byte.hits, byte.toggles, byte.alternates) == (2, 2, None)
    assert byte.states == (0, 1)


def test_module_filter_limits_the_reads() -> None:
    reads = [
        *sampled(door_payload, module="climate"),
        *sampled(door_payload, module="door", did=b"\x02\x00"),
    ]
    session = make_session(reads, series_steps())
    (result,), _ = analyse(session, modules=frozenset({"door"}))
    assert {byte.module for byte in result.bytes} == {"door"}
    (both,), _ = analyse(session)
    assert {byte.module for byte in both.bytes} == {"climate", "door"}


@pytest.mark.parametrize(
    ("steps", "reason"),
    [
        (series_steps((10,), at_s=30), "1 of 2 toggles"),
        (series_steps(last="cancelled"), "cancelled"),
        (series_steps()[:-1], "not finished"),
        (
            (
                *series_steps()[:-1],
                ExperimentStep(EXPERIMENT, "cancelled", BASE_MS + 75 * S, "moving"),
            ),
            "cancelled (moving)",
        ),
    ],
)
def test_unusable_series_are_skipped_with_a_reason(
    steps: tuple[ExperimentStep, ...], reason: str
) -> None:
    analysed, skipped = analyse(make_session(sampled(door_payload), steps))
    assert analysed == []
    assert skipped == [SkippedRun("aaaa0001", EXPERIMENT, reason)]


def test_series_are_told_apart_from_before_after_runs() -> None:
    steps = (
        step("before", 100, "fan"),
        step("action", 101, "fan"),
        step("after", 102, "fan"),
        *series_steps(),
        step("before", 200, "fan"),
        step("cancelled", 201, "fan"),
    )
    session = make_session([], steps)
    assert [run.is_series for run in experiment_runs(session)] == [False, True, False]
    analysed, skipped = analyse(session)
    assert [run.run.experiment_id for run in analysed] == [EXPERIMENT]
    assert skipped == []


@pytest.fixture
def logs(tmp_path: Path) -> Path:
    log = SessionLog("aaaa0001")
    log.experiment("fan", "before", BASE_MS - 20 * S)
    log.positive("climate", "0100", BASE_MS - 19 * S, bytes([0]))
    log.experiment("fan", "after", BASE_MS - 15 * S)
    log.positive("climate", "0100", BASE_MS - 14 * S, bytes([1]))
    log.experiment(EXPERIMENT, "before", BASE_MS)
    for tap in TAPS:
        log.experiment(EXPERIMENT, "toggle", BASE_MS + tap * S)
    log.experiment(EXPERIMENT, "finish", BASE_MS + FINISH * S)
    for t in range(1, 90, 2):
        log.positive("climate", "0100", BASE_MS + t * S, door_payload(t))
    log.write(tmp_path)
    return tmp_path


def run_cli(capsys: pytest.CaptureFixture[str], *args: str) -> list[str]:
    assert main(list(args)) == 0
    return capsys.readouterr().out.splitlines()


def test_experiments_command_ignores_series_runs(
    capsys: pytest.CaptureFixture[str], logs: Path
) -> None:
    out = run_cli(capsys, "experiments", "--logs", str(logs))
    assert [line.split()[:2] for line in out if line.startswith("aaaa0001")] == [
        ["aaaa0001", "fan"]
    ]
    assert not any(EXPERIMENT in line or "toggle" in line or "finish" in line for line in out)
    assert any("climate" in line and "0100" in line for line in out)


def test_toggles_command_prints_a_table_per_run(
    capsys: pytest.CaptureFixture[str], logs: Path
) -> None:
    out = run_cli(capsys, "toggles", "--logs", str(logs), "--limit", "2")
    assert out[0].startswith("aaaa0001  door  4 toggles  80 s  busiest DID 0.50 reads/s")
    assert out[1].split() == ["module", "DID", "byte", "hits", "strays", "alternates", "states"]
    assert out[2].split() == ["climate", "0100", "0", "4/4", "0", "yes", "01", "<->", "00"]
    assert out[3].split()[:6] == ["climate", "0100", "1", "1/4", "0", "no"]
    assert len(out) == 5
    assert out[-1] == ""


def test_toggles_command_lists_skipped_runs(
    capsys: pytest.CaptureFixture[str], logs: Path
) -> None:
    out = run_cli(capsys, "toggles", "--logs", str(logs), "--min-toggles", "5")
    assert out == ["aaaa0001  door  skipped: 4 of 5 toggles"]


def test_toggles_command_without_series(
    capsys: pytest.CaptureFixture[str], tmp_path: Path
) -> None:
    SessionLog("bbbb0001").write(tmp_path)
    assert run_cli(capsys, "toggles", "--logs", str(tmp_path)) == ["no toggle series"]
