import json
import logging

import pytest
from fastapi.testclient import TestClient

from app.main import VERSION, create_app


@pytest.fixture()
def client():
    return TestClient(create_app(), raise_server_exceptions=False)


def test_root_returns_expected_payload(client):
    r = client.get("/")
    assert r.status_code == 200
    assert r.json() == {
        "message": "Hello from DevOps Task!",
        "status": "running",
        "version": VERSION,
    }


def test_health_ok(client):
    r = client.get("/health")
    assert r.status_code == 200
    assert r.json()["status"] == "ok"


def test_metrics_exposes_required_series(client):
    client.get("/")
    body = client.get("/metrics").text
    assert 'http_requests_total{method="GET",path="/",status="200"}' in body
    assert "http_request_errors_total" in body
    assert "http_request_duration_seconds_bucket" in body


def test_unknown_path_uses_bounded_label(client):
    assert client.get("/does/not/exist/123").status_code == 404
    body = client.get("/metrics").text
    assert 'path="unmatched"' in body
    assert "/does/not/exist/123" not in body


def test_fault_endpoint_disabled_by_default(client):
    assert client.get("/error").status_code == 404


def test_fault_endpoint_counts_errors(client, monkeypatch):
    monkeypatch.setenv("ENABLE_FAULT_ENDPOINT", "true")
    assert client.get("/error").status_code == 500
    body = client.get("/metrics").text
    assert 'http_request_errors_total{method="GET",path="/error"}' in body


def test_logs_are_json(client, capsys):
    logging.getLogger("app").setLevel(logging.INFO)
    client.get("/")
    line = capsys.readouterr().out.strip().splitlines()[-1]
    entry = json.loads(line)
    assert entry["level"] == "info"
    assert entry["path"] == "/"
    assert entry["status"] == 200
