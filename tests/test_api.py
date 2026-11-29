import pytest
from fastapi.testclient import TestClient

from tests.conftest import API_KEY

AUTH = {"Authorization": f"Bearer {API_KEY}"}
SPEC = {"instructions": "Classify.", "output_schema": {"type": "string", "enum": ["billing", "bug"]}}


@pytest.fixture(scope="module")
def client(settings):
    from modelcall.app import create_app

    with TestClient(create_app(settings)) as c:
        yield c


def test_health_needs_no_key(client):
    assert client.get("/v1/health").json()["database"] is True


def test_missing_or_wrong_key_is_401(client):
    assert client.post("/v1/run", json={"spec": SPEC, "inputs": ["x"]}).status_code == 401
    assert client.post("/v1/run", json={"spec": SPEC, "inputs": ["x"]},
                       headers={"Authorization": "Bearer wrong"}).status_code == 401
    assert client.post("/v1/run", json={"spec": SPEC, "inputs": ["x"]},
                       headers={"X-API-Key": "wrong"}).status_code == 401


def test_run_returns_one_result_per_input(client, add_model):
    model = add_model("api_model", {"responses": {"refund": "billing", "crash": "bug"}})
    response = client.post("/v1/run", headers=AUTH,
                           json={"spec": SPEC, "inputs": ["refund", "crash"], "model": model, "use_cache": False})
    assert response.status_code == 200
    assert [r["output"] for r in response.json()["results"]] == ["billing", "bug"]


def test_request_errors_use_http_statuses(client, add_model):
    model = add_model("api_model2")
    assert client.post("/v1/run", headers=AUTH,
                       json={"task": "nope", "spec": SPEC, "inputs": ["x"]}).status_code == 422
    assert client.post("/v1/run", headers=AUTH, json={"spec": SPEC, "inputs": []}).status_code == 422
    missing = client.post("/v1/run", headers=AUTH, json={"task": "nope", "inputs": ["x"]})
    assert missing.status_code == 404 and missing.json()["detail"]["code"] == "not_found"
    unknown = client.post("/v1/run", headers=AUTH, json={"spec": SPEC, "inputs": ["x"], "model": "nope"})
    assert unknown.status_code == 400 and unknown.json()["detail"]["code"] == "config_error"
    # a per-input failure is still a 200, with its status in the result
    add_model(model, {"fail": "auth_error"})
    failed = client.post("/v1/run", headers=AUTH, json={"spec": SPEC, "inputs": ["x"], "model": model})
    assert failed.status_code == 200 and failed.json()["results"][0]["status"] == "error"
