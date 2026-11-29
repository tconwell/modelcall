import pytest

from modelcall.schema import (
    InvalidSchema,
    check_schema,
    envelope,
    is_strict_compatible,
    parse_json,
    synthesize,
    validation_errors,
)

LABELS = {"type": "string", "enum": ["billing", "bug"]}


def test_envelope_wraps_and_allows_abstain():
    wrapped = envelope(LABELS, allow_abstain=True)
    assert validation_errors({"value": "bug"}, wrapped) == []
    assert validation_errors({"value": None}, wrapped) == []
    assert validation_errors({"value": "other"}, wrapped)
    assert validation_errors({"value": None}, envelope(LABELS, allow_abstain=False))


def test_envelope_rejects_extra_keys():
    assert validation_errors({"value": "bug", "note": "x"}, envelope(LABELS, False))


def test_strict_compatibility():
    assert is_strict_compatible(envelope(LABELS, True))
    open_object = {"type": "object", "properties": {"a": {"type": "string"}}}
    assert not is_strict_compatible(envelope(open_object, False))
    partial = {"type": "object", "properties": {"a": {}, "b": {}}, "required": ["a"], "additionalProperties": False}
    assert not is_strict_compatible(partial)
    assert not is_strict_compatible(envelope({}, False))  # unconstrained (jsonb columns)


def test_parse_json_accepts_fences_and_rejects_prose():
    assert parse_json('```json\n{"value": 1}\n```') == {"value": 1}
    assert parse_json(' {"value": 1} ') == {"value": 1}
    with pytest.raises(ValueError):
        parse_json('Sure! {"value": 1}')


def test_formats_are_checked():
    schema = {"type": "string", "format": "date"}
    assert validation_errors("2024-02-30", schema)
    assert validation_errors("2024-02-28", schema) == []


def test_check_schema():
    check_schema(LABELS)
    with pytest.raises(InvalidSchema):
        check_schema({"type": "nope"})


def test_synthesize_satisfies_schema():
    schema = {
        "type": "object",
        "properties": {
            "n": {"type": ["integer", "null"]},
            "d": {"type": ["string", "null"], "format": "date"},
            "e": {"enum": ["x", None], "type": ["string", "null"]},
            "tags": {"anyOf": [{"type": "array", "items": {"type": "string"}}, {"type": "null"}]},
        },
        "required": ["n", "d", "e", "tags"],
        "additionalProperties": False,
    }
    assert validation_errors(synthesize(schema), schema) == []
