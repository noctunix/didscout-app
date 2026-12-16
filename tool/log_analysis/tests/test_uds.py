import pytest

from didscout_logs.isotp import reassemble
from didscout_logs.uds import (
    Negative,
    NoAnswer,
    NoAnswerReason,
    Outcome,
    Positive,
    decode_reply,
    describe_reply,
    grouped_dids,
    nrc_name,
    outcome_label,
    positive_replies,
)
from tests.synthetic import frames

READ_1234 = bytes.fromhex("221234")


def decode(text: str, request: bytes = READ_1234) -> Outcome:
    return decode_reply(request, reassemble(text))


def test_positive_single_frame() -> None:
    assert decode("7E80562123401FF\r") == Positive(bytes.fromhex("01FF"))


def test_positive_multi_frame_29_bit() -> None:
    text = "18DAF110100A621234010203\r18DAF1102104050607AAAAAA\r"
    assert decode(text) == Positive(bytes.fromhex("01020304050607"))


def test_positive_with_empty_payload() -> None:
    assert decode("7E803621234\r") == Positive(b"")


def test_response_pending_followed_by_real_answer() -> None:
    assert decode("7E8037F2278\r7E80462123442\r") == Positive(bytes.fromhex("42"))


def test_response_pending_followed_by_negative_answer() -> None:
    assert decode("7E8037F2278\r7E8037F2231\r") == Negative(0x31)


def test_response_pending_without_final_answer() -> None:
    assert decode("7E8037F2278\r") == NoAnswer(NoAnswerReason.PENDING)


def test_truncated_answer_after_response_pending_is_incomplete() -> None:
    text = "7E8037F2278\r7E8100A621234FFFFFF\r"
    assert decode(text) == NoAnswer(NoAnswerReason.INCOMPLETE)


def test_negative_for_another_service_is_ignored() -> None:
    assert decode("7E8037F1931\r") == NoAnswer(NoAnswerReason.UNRECOGNIZED)


def test_late_answer_for_another_did_is_skipped() -> None:
    text = "7E80462123301\r7E80462123402\r"
    assert decode(text) == Positive(bytes.fromhex("02"))
    assert decode("7E80462123301\r") == NoAnswer(NoAnswerReason.UNRECOGNIZED)


def test_multi_did_positive_keeps_the_did_echoes() -> None:
    request = bytes.fromhex("22111122223333")
    assert decode("7E8076222220133330A\r", request) == Positive(bytes.fromhex("22220133330A"))


def test_multi_did_reply_starting_with_an_unrequested_did_is_not_positive() -> None:
    request = bytes.fromhex("22111122223333")
    assert decode("7E80462444401\r", request) == NoAnswer(NoAnswerReason.UNRECOGNIZED)


def test_multi_did_negative_answer() -> None:
    request = bytes.fromhex("22111122223333")
    assert decode("7E8037F2231\r", request) == Negative(0x31)


def test_no_data() -> None:
    assert decode("NO DATA\r\r") == NoAnswer(NoAnswerReason.NO_DATA)


def test_empty_reply() -> None:
    assert decode("") == NoAnswer(NoAnswerReason.EMPTY)


def test_obd_mode_01_positive() -> None:
    assert decode("7E804410D3200\r", bytes.fromhex("010D")) == Positive(bytes.fromhex("3200"))


@pytest.mark.parametrize(
    ("nrc", "name"),
    [(0x31, "requestOutOfRange"), (0x78, "responsePending"), (0x99, "nrc99")],
)
def test_nrc_name(nrc: int, name: str) -> None:
    assert nrc_name(nrc) == name


def test_outcome_label() -> None:
    assert outcome_label(Positive(b"")) == "positive"
    assert outcome_label(Negative(0x22)) == "NRC 22 conditionsNotCorrect"
    assert outcome_label(NoAnswer(NoAnswerReason.NO_DATA)) == "no data"


def test_describe_reply_names_nrcs_and_incomplete_messages() -> None:
    text = "7E8037F2278\r7E8100A621234010203\r"
    assert describe_reply(reassemble(text)) == (
        "7E8 7F 22 78 (responsePending) | 7E8 62 12 34 01 02 03 (incomplete 6/10)"
    )


def test_describe_reply_shortens_long_messages() -> None:
    text = "7E8100E621234010203\r7E8210405060708090A\r7E8220BAAAAAAAAAAAA\r"
    assert describe_reply(reassemble(text)) == "7E8 62 12 34 01 02 03 04 05 06 07 08 09 ..."


def test_describe_reply_keeps_other_lines_and_empty_reply() -> None:
    assert describe_reply(reassemble("NO DATA\r")) == "NO DATA"
    assert describe_reply(reassemble("")) == "(no reply)"


def test_positive_replies_lists_every_responding_header() -> None:
    request = bytes.fromhex("0100")
    payload_a = bytes([0xC0, 0x00, 0x00, 0x00])
    payload_b = bytes([0x00, 0x80, 0x00, 0x00])
    lines = frames("7E8", bytes([0x41, 0x00]) + payload_a) + frames(
        "7E9", bytes([0x41, 0x00]) + payload_b
    )
    reply = reassemble("\r".join(lines))
    assert positive_replies(request, reply) == [("7E8", payload_a), ("7E9", payload_b)]


def test_positive_replies_ignores_negative_and_incomplete_messages() -> None:
    request = bytes.fromhex("0100")
    payload = bytes([0xC0, 0x00, 0x00, 0x00])
    incomplete_first_frame = frames("7EA", bytes([0x41, 0x00]) + bytes(10))[0]
    lines = [
        *frames("7E8", bytes([0x7F, 0x01, 0x11])),
        *frames("7E9", bytes([0x41, 0x00]) + payload),
        incomplete_first_frame,
    ]
    reply = reassemble("\r".join(lines))
    assert positive_replies(request, reply) == [("7E9", payload)]


@pytest.mark.parametrize(
    ("request_hex", "expected"),
    [
        ("22A001A002", ["A001", "A002"]),
        ("22A001A002A003", ["A001", "A002", "A003"]),
        ("22A001", []),
        ("22A001A0", []),
        ("19020F", []),
        ("01A001A002", []),
    ],
)
def test_grouped_dids_lists_only_whole_dids_of_a_grouped_read(
    request_hex: str, expected: list[str]
) -> None:
    assert [did.hex().upper() for did in grouped_dids(bytes.fromhex(request_hex))] == expected
