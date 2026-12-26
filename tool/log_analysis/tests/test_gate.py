from pathlib import Path

import pytest

from didscout_logs.gate import GateRules, GateState, analyse_gate
from didscout_logs.sessions import Session, load_session
from tests.synthetic import BASE_MS, SessionLog, iso, reply

RULES = GateRules(
    gated=frozenset({"7A1", "7A2"}),
    shutting=frozenset({"18DA99F1"}),
    settle_ms=5500,
    recover_ms=46000,
)
NO_DATA = "NO DATA\r\r"


def _log() -> SessionLog:
    log = SessionLog("aaaa0001")
    log.markers.append(
        {
            "type": "modules",
            "at": iso(BASE_MS),
            "modules": [
                {"id": "wheel", "request": "7A1", "response": "7A9"},
                {"id": "brake", "request": "7A2", "response": "7AA"},
                {"id": "motor", "request": "18DA99F1", "response": "18DAF199"},
                {"id": "other", "request": "7B0", "response": "7B8"},
            ],
        }
    )
    return log


def _load(log: SessionLog, tmp_path: Path) -> Session:
    return load_session(log.write(tmp_path))


def _states(session: Session) -> list[tuple[str, GateState, bool]]:
    return [
        (gated.read.did, gated.state, gated.answered)
        for gated in analyse_gate(session, RULES).reads
    ]


def test_a_request_soon_after_a_shutting_one_is_settling(tmp_path: Path) -> None:
    log = _log()
    log.positive("motor", "F40D", BASE_MS, bytes([5]), header="18DAF199")
    log.read("wheel", "18A0", BASE_MS + 5400, NO_DATA)
    log.positive("motor", "F40D", BASE_MS + 60_000, bytes([5]), header="18DAF199")
    log.positive("wheel", "18A0", BASE_MS + 65_600, bytes([1, 2]), header="7A9")
    assert _states(_load(log, tmp_path)) == [
        ("18A0", GateState.SETTLING, False),
        ("18A0", GateState.OPEN, True),
    ]


def test_an_unanswered_request_starts_the_recovery(tmp_path: Path) -> None:
    log = _log()
    log.read("wheel", "18A0", BASE_MS, NO_DATA)
    log.read("brake", "0300", BASE_MS + 45_900, NO_DATA)
    log.read("wheel", "18A0", BASE_MS + 45_900 + 45_000, NO_DATA)
    log.positive("wheel", "18A0", BASE_MS + 45_900 + 45_000 + 46_000, bytes([1]), header="7A9")
    assert [state for _, state, _ in _states(_load(log, tmp_path))] == [
        GateState.OPEN,
        GateState.RECOVERING,
        GateState.RECOVERING,
        GateState.OPEN,
    ]


def test_the_first_shutting_request_after_an_answer_starts_the_recovery(tmp_path: Path) -> None:
    log = _log()
    log.positive("wheel", "18A0", BASE_MS, bytes([1]), header="7A9")
    log.positive("other", "0100", BASE_MS + 1000, bytes([1]), header="7B8")
    log.positive("wheel", "18A1", BASE_MS + 20_000, bytes([1]), header="7A9")
    log.positive("motor", "F40D", BASE_MS + 30_000, bytes([5]), header="18DAF199")
    log.positive("motor", "F40D", BASE_MS + 50_000, bytes([5]), header="18DAF199")
    log.read("wheel", "18A0", BASE_MS + 70_000, NO_DATA)
    log.read("wheel", "18A0", BASE_MS + 70_000 + 45_000, NO_DATA)
    assert _states(_load(log, tmp_path)) == [
        ("18A0", GateState.OPEN, True),
        ("18A1", GateState.OPEN, True),
        ("18A0", GateState.RECOVERING, False),
        ("18A0", GateState.RECOVERING, False),
    ]


def test_a_final_negative_response_is_an_answer(tmp_path: Path) -> None:
    log = _log()
    log.read("brake", "0300", BASE_MS, reply("7AA037F2231"))
    log.read("brake", "0301", BASE_MS + 200, reply("7AA037F2278"))
    assert [answered for _, _, answered in _states(_load(log, tmp_path))] == [True, False]


def test_requests_that_never_reached_the_bus_do_not_count(tmp_path: Path) -> None:
    log = _log()
    log.read("motor", "F40D", BASE_MS, "", transport="writeFailed", duration_ms=0)
    log.read("wheel", "18A0", BASE_MS + 100, "", transport="cancelled", duration_ms=0)
    log.positive("wheel", "18A0", BASE_MS + 200, bytes([1]), header="7A9")
    log.read("wheel", "18A1", BASE_MS + 400, "", transport="timeout", duration_ms=2000)
    assert _states(_load(log, tmp_path)) == [
        ("18A0", GateState.OPEN, True),
        ("18A1", GateState.OPEN, False),
    ]


def test_a_grouped_request_is_one_request(tmp_path: Path) -> None:
    log = _log()
    log.positive("brake", "0300", BASE_MS, bytes([1]), header="7AA")
    log.positive("brake", "0301", BASE_MS + 200, bytes([2, 3]), header="7AA")
    log.grouped_positive(
        "brake",
        ["0300", "0301"],
        BASE_MS + 400,
        [("0300", bytes([1])), ("0301", bytes([2, 3]))],
        header="7AA",
    )
    assert len(analyse_gate(_load(log, tmp_path), RULES).reads) == 3


def test_bursts_and_the_longest_hold(tmp_path: Path) -> None:
    log = _log()
    log.positive("motor", "F40D", BASE_MS, bytes([5]), header="18DAF199")
    log.positive("wheel", "18A0", BASE_MS + 6000, bytes([1]), header="7A9")
    log.positive("brake", "0300", BASE_MS + 6200, bytes([1]), header="7AA")
    log.positive("wheel", "18A1", BASE_MS + 6400, bytes([1]), header="7A9")
    log.positive("motor", "F40D", BASE_MS + 7000, bytes([5]), header="18DAF199")
    log.positive("motor", "F40D", BASE_MS + 9000, bytes([5]), header="18DAF199")
    log.positive("wheel", "18A0", BASE_MS + 70_000, bytes([1]), header="7A9")
    log.positive("wheel", "18A1", BASE_MS + 80_000, bytes([1]), header="7A9")
    report = analyse_gate(_load(log, tmp_path), RULES)
    assert [(burst.reads, burst.modules) for burst in report.bursts] == [
        (3, ("wheel", "brake")),
        (1, ("wheel",)),
        (1, ("wheel",)),
    ]
    assert report.bursts[0].started_ms == BASE_MS + 6000
    assert report.bursts[0].duration_ms == pytest.approx(500)
    assert report.longest_hold_ms == pytest.approx(7000)


def test_a_session_without_gated_requests_is_empty(tmp_path: Path) -> None:
    log = _log()
    log.positive("other", "0100", BASE_MS, bytes([1]), header="7B8")
    report = analyse_gate(_load(log, tmp_path), RULES)
    assert report.reads == ()
    assert report.bursts == ()
    assert report.longest_hold_ms is None


def test_a_gated_read_carries_the_phase_it_was_sent_in(tmp_path: Path) -> None:
    log = _log()
    log.markers.append({"type": "phase", "phase": "charge", "at": iso(BASE_MS + 1000)})
    log.positive("wheel", "18A0", BASE_MS, bytes([1]), header="7A9")
    log.positive("wheel", "18A1", BASE_MS + 1000, bytes([1]), header="7A9")
    report = analyse_gate(_load(log, tmp_path), RULES)
    assert [read.phase for read in report.reads] == [None, "charge"]
