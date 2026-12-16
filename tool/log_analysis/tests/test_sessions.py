import json
from pathlib import Path

import pytest

from didscout_logs.sessions import (
    LogError,
    find_buffers,
    load_session,
    load_sessions,
    session_created_ms,
)
from didscout_logs.uds import Negative, NoAnswer, NoAnswerReason, Positive
from tests.synthetic import BASE_MS, SessionLog, frames, iso, reply


def test_load_session_parses_reads_and_skips_gap_lines(tmp_path: Path) -> None:
    log = SessionLog("aaaa0001")
    log.positive("bcm", "1234", BASE_MS + 1000, bytes([7]))
    log.gap()
    log.read("bcm", "1235", BASE_MS + 2000, "", transport="timeout", duration_ms=2000)
    session = load_session(log.write(tmp_path))
    assert session.id == "aaaa0001"
    assert session.created_ms == BASE_MS
    first, second = session.reads
    assert (first.module, first.did, first.request) == ("bcm", "1234", bytes.fromhex("221234"))
    assert first.outcome == Positive(bytes([7]))
    assert first.payload == bytes([7])
    assert first.received_ms == BASE_MS + 1100
    assert second.received_ms is None
    assert second.end_ms == BASE_MS + 4000
    assert second.outcome == NoAnswer(NoAnswerReason.EMPTY)
    assert second.payload is None


def test_module_ids_may_contain_dashes(tmp_path: Path) -> None:
    log = SessionLog("aaaa0001")
    log.read("vag29-7B", "1E10", BASE_MS, reply("18DAF1100462ABCD07"))
    read = load_session(log.write(tmp_path)).reads[0]
    assert (read.module, read.did) == ("vag29-7B", "1E10")


def test_markers_are_parsed_and_unknown_ones_tolerated(tmp_path: Path) -> None:
    log = SessionLog("aaaa0001")
    log.reading("soc", 55, BASE_MS + 5000, source="stepped")
    log.experiment("door", "before", BASE_MS + 6000)
    log.experiment("door", "rewind", BASE_MS + 6500)
    log.experiment("door", "cancelled", BASE_MS + 7000, reason="noAnswer")
    log.markers.extend(
        [
            {"timestamp": iso(BASE_MS), "kind": "note", "text": "legacy"},
            {"timestamp": iso(BASE_MS), "kind": "phase", "phase": "drive"},
            {"type": "phase", "phase": "park", "at": iso(BASE_MS)},
            {"type": "note", "text": "x", "at": iso(BASE_MS)},
            {"type": "event", "label": "x", "at": iso(BASE_MS)},
            {"type": "future", "anything": 1},
            {
                "type": "plan",
                "planId": "p",
                "planVersion": 1,
                "at": iso(BASE_MS),
                "modules": [{"id": "bcm", "request": "70E", "response": "778", "protocol": "6"}],
            },
            {
                "type": "modules",
                "at": iso(BASE_MS),
                "modules": [
                    {"id": "bms", "request": "17FC0010", "response": "17FE0010", "protocol": "7"}
                ],
            },
        ]
    )
    session = load_session(log.write(tmp_path))
    (reading,) = session.readings
    assert (reading.quantity, reading.value, reading.source) == ("soc", 55, "stepped")
    assert reading.at_ms == pytest.approx(BASE_MS + 5000)
    assert [step.step for step in session.experiment_steps] == ["before", "rewind", "cancelled"]
    assert session.experiment_steps[-1].reason == "noAnswer"
    assert session.request_headers == {"bcm": "70E", "bms": "17FC0010"}


def test_missing_markers_file_means_no_markers(tmp_path: Path) -> None:
    session = load_session(SessionLog("aaaa0001").write(tmp_path))
    assert session.readings == ()
    assert session.experiment_steps == ()


def test_bad_line_names_file_and_line(tmp_path: Path) -> None:
    buffer = SessionLog("aaaa0001").write(tmp_path)
    with buffer.open("a", encoding="utf-8") as lines:
        lines.write(json.dumps({"sequence": 1, "signalId": "nounderscore"}) + "\n")
    with pytest.raises(LogError, match=r"aaaa0001\.jsonl:2:"):
        load_session(buffer)


def test_bad_marker_names_file_and_line(tmp_path: Path) -> None:
    log = SessionLog("aaaa0001")
    log.markers.append({"type": "reading", "quantity": "soc"})
    with pytest.raises(LogError, match=r"markers\.jsonl:1:"):
        load_session(log.write(tmp_path))


def test_find_buffers_selects_by_prefix_and_skips_marker_files(tmp_path: Path) -> None:
    for session_id in ["aaaa0001", "aaaa0002", "bbbb0001"]:
        log = SessionLog(session_id)
        log.reading("soc", 1, BASE_MS)
        log.write(tmp_path)
    assert [p.name for p in find_buffers(tmp_path, [])] == [
        "aaaa0001.jsonl",
        "aaaa0002.jsonl",
        "bbbb0001.jsonl",
    ]
    assert [p.name for p in find_buffers(tmp_path, ["bbbb", "aaaa0002", "bb"])] == [
        "aaaa0002.jsonl",
        "bbbb0001.jsonl",
    ]
    with pytest.raises(LogError, match="cccc"):
        find_buffers(tmp_path, ["cccc"])
    with pytest.raises(LogError, match="not found"):
        find_buffers(tmp_path / "missing", [])


def test_load_sessions_orders_by_creation_time(tmp_path: Path) -> None:
    SessionLog("aaaa0001", created_ms=BASE_MS + 10).write(tmp_path)
    SessionLog("bbbb0001", created_ms=BASE_MS).write(tmp_path)
    assert [s.id for s in load_sessions(tmp_path, [])] == ["bbbb0001", "aaaa0001"]


def test_session_created_ms_needs_a_unique_prefix(tmp_path: Path) -> None:
    SessionLog("aaaa0001", created_ms=BASE_MS + 10).write(tmp_path)
    SessionLog("aaaa0002").write(tmp_path)
    assert session_created_ms(tmp_path, "aaaa0001") == BASE_MS + 10
    with pytest.raises(LogError, match="matches 2 sessions"):
        session_created_ms(tmp_path, "aaaa")


GROUP = ["A001", "A002", "A003"]
GROUP_REQUEST = bytes.fromhex("22A001A002A003")


def _singles(log: SessionLog, sizes: dict[str, int], module: str = "bms") -> None:
    for step, (did, size) in enumerate(sizes.items()):
        log.positive(module, did, BASE_MS + step * 10, bytes(range(1, size + 1)))


def test_grouped_read_becomes_one_read_per_did(tmp_path: Path) -> None:
    log = SessionLog("aaaa0001")
    _singles(log, {"A001": 2, "A002": 1, "A003": 2})
    records = [
        ("A001", bytes([0x11, 0x12])),
        ("A002", bytes([0x21])),
        ("A003", bytes([0x31, 0x32])),
    ]
    log.grouped_positive("bms", GROUP, BASE_MS + 1000, records)
    session = load_session(log.write(tmp_path))
    singles, grouped = session.reads[:3], session.reads[3:]
    assert [read.group_request for read in singles] == [None] * 3
    assert [(read.did, read.payload) for read in grouped] == [
        ("A001", bytes([0x11, 0x12])),
        ("A002", bytes([0x21])),
        ("A003", bytes([0x31, 0x32])),
    ]
    assert {read.group_request for read in grouped} == {GROUP_REQUEST}
    assert {(r.sequence, r.started_ms, r.received_ms, r.reply_text) for r in grouped} == {
        (4, BASE_MS + 1000, BASE_MS + 1100, grouped[0].reply_text)
    }
    assert (session.grouped_split, session.grouped_unsplit) == (1, 0)


def test_multi_frame_grouped_reply_is_split(tmp_path: Path) -> None:
    log = SessionLog("aaaa0001")
    _singles(log, {"A001": 4, "A002": 5, "A003": 4})
    records = [
        (did, bytes([0x40 + i] * size))
        for i, (did, size) in enumerate(zip(GROUP, (4, 5, 4), strict=True))
    ]
    log.grouped_positive("bms", GROUP, BASE_MS + 1000, records)
    grouped = load_session(log.write(tmp_path)).reads[3:]
    assert [read.payload for read in grouped] == [data for _, data in records]


def test_omitted_did_yields_no_read(tmp_path: Path) -> None:
    log = SessionLog("aaaa0001")
    _singles(log, {"A001": 2, "A002": 1, "A003": 2})
    log.grouped_positive(
        "bms",
        GROUP,
        BASE_MS + 1000,
        [("A001", bytes([0x11, 0x12])), ("A003", bytes([0x31, 0x32]))],
    )
    grouped = load_session(log.write(tmp_path)).reads[3:]
    assert [read.did for read in grouped] == ["A001", "A003"]


def test_unknown_length_is_resolved_by_the_only_fitting_segmentation(tmp_path: Path) -> None:
    log = SessionLog("aaaa0001")
    _singles(log, {"A001": 2, "A002": 1})
    records = [
        ("A001", bytes([0x11, 0x12])),
        ("A002", bytes([0x21])),
        ("A003", bytes([0x31, 0x32, 0x33])),
    ]
    log.grouped_positive("bms", GROUP, BASE_MS + 1000, records)
    session = load_session(log.write(tmp_path))
    assert [(read.did, read.payload) for read in session.reads[2:]] == [
        (did, data) for did, data in records
    ]
    assert session.grouped_split == 1


def test_ambiguous_grouped_read_stays_one_read_and_is_counted(tmp_path: Path) -> None:
    log = SessionLog("aaaa0001")
    log.grouped_positive("bms", GROUP, BASE_MS, [("A001", bytes([0x11])), ("A002", bytes([0x21]))])
    session = load_session(log.write(tmp_path))
    (read,) = session.reads
    assert read.did == "A001A002A003"
    assert read.group_request is None
    assert read.payload == bytes.fromhex("A00111A00221")
    assert (session.grouped_split, session.grouped_unsplit) == (0, 1)


def test_known_length_keeps_an_echo_inside_the_data(tmp_path: Path) -> None:
    log = SessionLog("aaaa0001")
    _singles(log, {"A001": 4, "A002": 1})
    inner = bytes([0x11]) + bytes.fromhex("A002") + bytes([0x12])
    log.grouped_positive(
        "bms", ["A001", "A002"], BASE_MS + 1000, [("A001", inner), ("A002", bytes([0x21]))]
    )
    grouped = load_session(log.write(tmp_path)).reads[2:]
    assert [(read.did, read.payload) for read in grouped] == [
        ("A001", inner),
        ("A002", bytes([0x21])),
    ]


def test_did_with_two_observed_lengths_is_not_known(tmp_path: Path) -> None:
    inner = bytes([0x11]) + bytes.fromhex("A002") + bytes([0x12])
    reply_records = [("A001", inner), ("A002", bytes([0x21]))]

    consistent = SessionLog("aaaa0001")
    _singles(consistent, {"A001": 4, "A002": 1})
    consistent.grouped_positive("bms", ["A001", "A002"], BASE_MS + 1000, reply_records)
    assert load_session(consistent.write(tmp_path)).grouped_split == 1

    conflicting = SessionLog("bbbb0001")
    _singles(conflicting, {"A001": 4, "A002": 1})
    conflicting.positive("bms", "A001", BASE_MS + 500, bytes([0x61, 0x62]))
    conflicting.grouped_positive("bms", ["A001", "A002"], BASE_MS + 1000, reply_records)
    session = load_session(conflicting.write(tmp_path))
    assert (session.grouped_split, session.grouped_unsplit) == (0, 1)


def test_negative_response_to_a_grouped_request_is_untouched(tmp_path: Path) -> None:
    log = SessionLog("aaaa0001")
    _singles(log, {"A001": 2, "A002": 1, "A003": 2})
    log.read(
        "bms", "".join(GROUP), BASE_MS + 1000, reply(*frames("7E8", bytes([0x7F, 0x22, 0x31])))
    )
    session = load_session(log.write(tmp_path))
    read = session.reads[-1]
    assert (read.did, read.group_request, read.outcome) == ("A001A002A003", None, Negative(0x31))
    assert (session.grouped_split, session.grouped_unsplit) == (0, 0)


def test_lengths_are_learned_per_module(tmp_path: Path) -> None:
    log = SessionLog("aaaa0001")
    _singles(log, {"A001": 2, "A002": 1, "A003": 2}, module="other")
    log.grouped_positive(
        "bms", GROUP, BASE_MS + 1000, [("A001", bytes([0x11])), ("A002", bytes([0x21]))]
    )
    assert load_session(log.write(tmp_path)).grouped_unsplit == 1


def test_load_sessions_learns_lengths_across_sessions(tmp_path: Path) -> None:
    learning = SessionLog("aaaa0001")
    _singles(learning, {"A001": 2, "A002": 1, "A003": 2})
    learning.write(tmp_path)
    grouped = SessionLog("bbbb0001", created_ms=BASE_MS + 10_000)
    records = [
        ("A001", bytes([0x11, 0x12])),
        ("A002", bytes([0x21])),
        ("A003", bytes([0x31, 0x32])),
    ]
    grouped.grouped_positive("bms", GROUP, BASE_MS + 11_000, records)
    path = grouped.write(tmp_path)

    assert load_session(path).grouped_unsplit == 1
    first, second = load_sessions(tmp_path, [])
    assert (first.grouped_split, second.grouped_split, second.grouped_unsplit) == (0, 1, 0)
    assert [read.did for read in second.reads] == GROUP
