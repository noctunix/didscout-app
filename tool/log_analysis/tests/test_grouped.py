from didscout_logs.grouped import Record, split_payload

A = bytes.fromhex("A001")
B = bytes.fromhex("A002")
C = bytes.fromhex("A003")


def test_known_lengths_split_in_request_order() -> None:
    payload = A + bytes([1, 2]) + B + bytes([3]) + C + bytes([4, 5])
    assert split_payload([A, B, C], payload, {A: 2, B: 1, C: 2}) == [
        Record(A, bytes([1, 2])),
        Record(B, bytes([3])),
        Record(C, bytes([4, 5])),
    ]


def test_omitted_did_is_skipped() -> None:
    payload = A + bytes([1, 2]) + C + bytes([4, 5])
    assert split_payload([A, B, C], payload, {A: 2, B: 1, C: 2}) == [
        Record(A, bytes([1, 2])),
        Record(C, bytes([4, 5])),
    ]


def test_unknown_length_is_taken_when_one_segmentation_fits() -> None:
    payload = A + bytes([1, 2]) + B + bytes([3]) + C + bytes([4, 5, 6])
    assert split_payload([A, B, C], payload, {A: 2, B: 1}) == [
        Record(A, bytes([1, 2])),
        Record(B, bytes([3])),
        Record(C, bytes([4, 5, 6])),
    ]


def test_only_answered_did_without_known_length_takes_the_rest() -> None:
    payload = A + bytes([1, 2, 3, 4])
    assert split_payload([A, B], payload, {}) == [Record(A, bytes([1, 2, 3, 4]))]


def test_unknown_length_before_another_answered_did_is_ambiguous() -> None:
    # B may also have swallowed C's echo and data, with C omitted.
    payload = A + bytes([1, 2]) + B + bytes([3, 4, 5]) + C + bytes([6])
    assert split_payload([A, B, C], payload, {A: 2, C: 1}) is None


def test_ambiguous_reply_is_not_split() -> None:
    # A's data may or may not contain B's echo and B's data.
    payload = A + bytes([1]) + B + bytes([2])
    assert split_payload([A, B], payload, {}) is None


def test_echo_inside_known_length_data_is_data() -> None:
    inner = bytes([1]) + B + bytes([2])
    payload = A + inner + B + bytes([3])
    assert split_payload([A, B], payload, {A: 4, B: 1}) == [
        Record(A, inner),
        Record(B, bytes([3])),
    ]


def test_known_length_that_does_not_fit_gives_no_split() -> None:
    assert split_payload([A, B], A + bytes([1, 2]) + B + bytes([3]), {A: 3, B: 1}) is None
    assert split_payload([A, B], A + bytes([1, 2]) + B + bytes([3, 9]), {A: 2, B: 1}) is None


def test_reply_not_starting_with_an_echo_gives_no_split() -> None:
    assert split_payload([A, B], bytes([9]) + A + bytes([1]), {A: 1}) is None


def test_echoes_must_follow_request_order() -> None:
    payload = B + bytes([3]) + A + bytes([1])
    assert split_payload([A, B], payload, {A: 1, B: 1}) is None
