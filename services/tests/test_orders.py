from __future__ import annotations

import httpx
import pytest
from fastapi.testclient import TestClient

from orders.main import MemoryStore, create_app


def inventory_stub(status_code: int = 200, seen: list[httpx.Request] | None = None) -> httpx.Client:
    def handler(request: httpx.Request) -> httpx.Response:
        if seen is not None:
            seen.append(request)
        return httpx.Response(status_code, json={"ok": status_code < 400})

    return httpx.Client(base_url="http://inventory", transport=httpx.MockTransport(handler))


@pytest.fixture
def client_factory(verifier_factory):
    def _factory(inventory_status: int = 200, seen=None) -> TestClient:
        app = create_app(
            verifier=verifier_factory("orders-api"),
            store=MemoryStore(),
            inventory_client=inventory_stub(inventory_status, seen),
        )
        return TestClient(app)

    return _factory


def auth(token: str) -> dict[str, str]:
    return {"Authorization": f"Bearer {token}"}


def test_health_endpoints_are_open(client_factory):
    c = client_factory()
    assert c.get("/healthz").status_code == 200
    assert c.get("/readyz").status_code == 200


def test_missing_token_is_401(client_factory):
    r = client_factory().get("/orders")
    assert r.status_code == 401
    assert r.headers["www-authenticate"].startswith("Bearer")


def test_token_signed_by_unknown_key_is_401(client_factory, make_token, other_key):
    r = client_factory().get("/orders", headers=auth(make_token(["app-orders-read"], key=other_key)))
    assert r.status_code == 401


def test_wrong_audience_is_401(client_factory, make_token):
    r = client_factory().get("/orders", headers=auth(make_token(["app-orders-read"], audience="grafana")))
    assert r.status_code == 401


def test_wrong_issuer_is_401(client_factory, make_token):
    r = client_factory().get(
        "/orders", headers=auth(make_token(["app-orders-read"], issuer="https://evil.example/realms/x"))
    )
    assert r.status_code == 401


def test_expired_token_is_401(client_factory, make_token):
    r = client_factory().get("/orders", headers=auth(make_token(["app-orders-read"], expires_in=-120)))
    assert r.status_code == 401


def test_reader_can_list_but_not_create(client_factory, make_token):
    c = client_factory()
    tok = make_token(["app-orders-read"], username="bob")
    assert c.get("/orders", headers=auth(tok)).status_code == 200
    r = c.post("/orders", headers=auth(tok), json={"sku": "WIDGET-1", "quantity": 1})
    assert r.status_code == 403


def test_user_without_groups_is_403(client_factory, make_token):
    r = client_factory().get("/orders", headers=auth(make_token(["vpn-users"])))
    assert r.status_code == 403


def test_writer_creates_order_and_relays_token(client_factory, make_token):
    seen: list[httpx.Request] = []
    c = client_factory(seen=seen)
    tok = make_token(["app-orders-write"])
    r = c.post("/orders", headers=auth(tok), json={"sku": "WIDGET-1", "quantity": 2})
    assert r.status_code == 201, r.text
    body = r.json()
    assert body["created_by"] == "alice"
    assert body["quantity"] == 2
    # Token relay: inventory receives the caller's identity, not a service secret.
    assert seen and seen[0].headers["authorization"] == f"Bearer {tok}"
    listed = c.get("/orders", headers=auth(tok)).json()
    assert [o["id"] for o in listed] == [body["id"]]


def test_group_paths_are_normalised(client_factory, make_token):
    tok = make_token(["/app-orders-write"])
    r = client_factory().post("/orders", headers=auth(tok), json={"sku": "WIDGET-1", "quantity": 1})
    assert r.status_code == 201


@pytest.mark.parametrize(
    "payload",
    [
        {"sku": "", "quantity": 1},
        {"sku": "w;drop", "quantity": 1},
        {"sku": "WIDGET-1", "quantity": 0},
        {"sku": "WIDGET-1", "quantity": 5000},
    ],
)
def test_input_validation(client_factory, make_token, payload):
    r = client_factory().post("/orders", headers=auth(make_token(["app-orders-write"])), json=payload)
    assert r.status_code == 422


def test_inventory_conflict_maps_to_409(client_factory, make_token):
    r = client_factory(inventory_status=409).post(
        "/orders", headers=auth(make_token(["app-orders-write"])), json={"sku": "GADGET-9", "quantity": 99}
    )
    assert r.status_code == 409


def test_inventory_outage_is_503(verifier_factory, make_token):
    def boom(_request: httpx.Request) -> httpx.Response:
        raise httpx.ConnectError("no route")

    app = create_app(
        verifier=verifier_factory("orders-api"),
        store=MemoryStore(),
        inventory_client=httpx.Client(base_url="http://inventory", transport=httpx.MockTransport(boom)),
    )
    r = TestClient(app).post(
        "/orders", headers=auth(make_token(["app-orders-write"])), json={"sku": "WIDGET-1", "quantity": 1}
    )
    assert r.status_code == 503


def test_metrics_exposed_with_slo_labels(client_factory, make_token):
    c = client_factory()
    c.get("/orders", headers=auth(make_token(["app-orders-read"])))
    text = c.get("/metrics").text
    assert 'http_requests_total{method="GET",route="/orders",service="orders",status="200"}' in text
    assert "http_request_duration_seconds_bucket" in text
    assert 'le="0.3"' in text
