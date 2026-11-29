"""Output schemas: the response envelope, validation, and strict-mode checks."""

import json
from typing import Any, Optional

from jsonschema import Draft202012Validator
from jsonschema.exceptions import SchemaError

ENVELOPE_KEY = "value"


class InvalidSchema(ValueError):
    pass


def check_schema(schema: dict) -> None:
    try:
        Draft202012Validator.check_schema(schema)
    except SchemaError as exc:
        raise InvalidSchema(exc.message) from exc


def envelope(schema: dict, allow_abstain: bool) -> dict:
    """Wrap any output schema in an object, since providers require an object root.

    With allow_abstain, a null value means the model declined to answer.
    """
    value = {"anyOf": [schema, {"type": "null"}]} if allow_abstain else schema
    return {
        "type": "object",
        "properties": {ENVELOPE_KEY: value},
        "required": [ENVELOPE_KEY],
        "additionalProperties": False,
    }


def validation_errors(instance: Any, schema: dict, limit: int = 5) -> list[str]:
    validator = Draft202012Validator(schema, format_checker=Draft202012Validator.FORMAT_CHECKER)
    errors = sorted(validator.iter_errors(instance), key=lambda e: list(e.absolute_path))
    return [
        f"{'/'.join(str(p) for p in e.absolute_path) or '(root)'}: {e.message}"
        for e in errors[:limit]
    ]


def parse_json(text: str) -> Any:
    """Parse model output as JSON, allowing a surrounding Markdown code fence.

    Raises ValueError on anything else: invalid output is never guessed at.
    """
    stripped = text.strip()
    if stripped.startswith("```"):
        stripped = stripped.split("\n", 1)[1] if "\n" in stripped else ""
        if stripped.rstrip().endswith("```"):
            stripped = stripped.rstrip()[:-3]
    return json.loads(stripped)


_STRICT_UNSUPPORTED = {"patternProperties", "dependentSchemas", "if", "then", "else", "not", "$ref"}


def is_strict_compatible(schema: Any) -> bool:
    """Whether a schema fits the strict structured-output subset that providers enforce:
    every object closed (additionalProperties false) with all properties required."""
    if isinstance(schema, list):
        return all(is_strict_compatible(s) for s in schema)
    if not isinstance(schema, dict):
        return True
    if schema == {} or _STRICT_UNSUPPORTED & schema.keys():
        return False
    types = schema.get("type")
    if types == "object" or (isinstance(types, list) and "object" in types):
        props = schema.get("properties", {})
        if schema.get("additionalProperties") is not False or set(schema.get("required", [])) != set(props):
            return False
    for key in ("properties", "$defs"):
        if key in schema and not all(is_strict_compatible(s) for s in schema[key].values()):
            return False
    for key in ("items", "anyOf", "oneOf", "allOf", "prefixItems"):
        if key in schema and not is_strict_compatible(schema[key]):
            return False
    return True


def synthesize(schema: Optional[dict]) -> Any:
    """A minimal instance of a schema; used by the fake provider."""
    if not schema:
        return None
    if "const" in schema:
        return schema["const"]
    if "enum" in schema:
        return next((v for v in schema["enum"] if v is not None), None)
    if "anyOf" in schema or "oneOf" in schema:
        options = schema.get("anyOf") or schema.get("oneOf")
        non_null = [o for o in options if o.get("type") != "null"]
        return synthesize(non_null[0] if non_null else options[0])
    types = schema.get("type")
    if isinstance(types, list):
        types = next((t for t in types if t != "null"), "null")
    if types == "object":
        return {k: synthesize(v) for k, v in schema.get("properties", {}).items()}
    if types == "array":
        return []
    if types == "string":
        return {"date": "2000-01-01", "date-time": "2000-01-01T00:00:00Z", "time": "00:00:00",
                "uuid": "00000000-0000-0000-0000-000000000000"}.get(schema.get("format"), "")
    return {"integer": 0, "number": 0, "boolean": False}.get(types)
