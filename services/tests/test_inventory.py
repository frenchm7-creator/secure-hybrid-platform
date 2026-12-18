from __future__ import annotations

import pytest
from fastapi.testclient import TestClient

from inventory.main import Inventory, create_app


@pytest.fixture
def client(verifier_factory) -> TestClient:
    app = create_app(verifier=verifier_factory("inventory-api"), inventory=Inventory({"WIDGET-1": 10}, 2))
    return TestClient(app)


def auth(token: str) -> dict[str, str]:
    return {"Authorization": f"Bearer {token}"}


def test_reserve_decrements_stock(client, make_token):
    tok = make_token(["app-orders-write"])
    r = client.post("/reserve", headers=auth(tok), json={"sku": "WIDGET-1", "quantity": 4})
    assert r.status_code == 200
    assert r.json()["remaining"] == 6
    assert client.get("/stock", headers=auth(tok)).json() == {"WIDGET-1": 6}


def test_insufficient_stock_is_409(client, make_token):
    r = client.post(
        "/reserve", headers=auth(make_token(["app-orders-write"])), json={"sku": "WIDGET-1", "quantity": 11}
    )
    assert r.status_code == 409


def test_unknown_sku_is_404(client, make_token):
    r = client.post("/reserve", headers=auth(make_token(["app-orders-write"])), json={"sku": "NOPE-1", "quantity": 1})
    assert r.status_code == 404


def test_reader_cannot_reserve(client, make_token):
    r = client.post("/reserve", headers=auth(make_token(["app-orders-read"])), json={"sku": "WIDGET-1", "quantity": 1})
    assert r.status_code == 403


def test_token_for_other_audience_rejected(client, make_token):
    r = client.post(
        "/reserve",
        headers=auth(make_token(["app-orders-write"], audience="orders-api")),
        json={"sku": "WIDGET-1", "quantity": 1},
    )
    assert r.status_code == 401
