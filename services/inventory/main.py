"""inventory service.

Only reachable from orders (NetworkPolicy). Still verifies the relayed user
token (audience inventory-api, group app-orders-write) - network position is
never treated as identity. Config comes from Vault KV via Vault Agent.
"""

from __future__ import annotations

import json
import os
import threading
from pathlib import Path
from typing import Any

from fastapi import Depends, FastAPI, HTTPException, Request
from pydantic import BaseModel, Field

from common.auth import Principal, TokenVerifier, require_groups
from common.observability import configure_logging, instrument

SERVICE = "inventory"
log = configure_logging(SERVICE)

DEFAULT_STOCK = {"WIDGET-1": 100, "WIDGET-2": 25, "GADGET-9": 3}


class Reservation(BaseModel):
    sku: str = Field(min_length=1, max_length=64, pattern=r"^[A-Z0-9-]+$")
    quantity: int = Field(gt=0, le=1000)


class Inventory:
    def __init__(self, stock: dict[str, int], low_stock_threshold: int = 5) -> None:
        self._stock = dict(stock)
        self._lock = threading.Lock()
        self.low_stock_threshold = low_stock_threshold

    def snapshot(self) -> dict[str, int]:
        with self._lock:
            return dict(self._stock)

    def reserve(self, sku: str, quantity: int) -> int:
        with self._lock:
            available = self._stock.get(sku)
            if available is None:
                raise KeyError(sku)
            if available < quantity:
                raise ValueError("insufficient stock")
            self._stock[sku] = available - quantity
            return self._stock[sku]


def load_config() -> dict[str, Any]:
    path = os.environ.get("INVENTORY_CONFIG_FILE")
    if path and Path(path).exists():
        try:
            return json.loads(Path(path).read_text())
        except json.JSONDecodeError:
            log.warning("config file is not valid JSON; using defaults")
    return {}


def create_app(verifier: TokenVerifier | None = None, inventory: Inventory | None = None) -> FastAPI:
    cfg = load_config()
    app = FastAPI(title="inventory", version="0.1.0", docs_url=None, redoc_url=None)
    app.state.verifier = verifier or TokenVerifier.from_env()
    app.state.inventory = inventory or Inventory(
        DEFAULT_STOCK, low_stock_threshold=int(cfg.get("low_stock_threshold", 5))
    )
    instrument(app, SERVICE)

    @app.get("/healthz", include_in_schema=False)
    def healthz() -> dict[str, str]:
        return {"status": "ok"}

    @app.get("/readyz", include_in_schema=False)
    def readyz() -> dict[str, str]:
        return {"status": "ready"}

    @app.get("/stock")
    def stock(
        request: Request,
        principal: Principal = Depends(require_groups("app-orders-read", "app-orders-write")),
    ) -> dict[str, int]:
        return request.app.state.inventory.snapshot()

    @app.post("/reserve")
    def reserve(
        body: Reservation,
        request: Request,
        principal: Principal = Depends(require_groups("app-orders-write")),
    ) -> dict[str, Any]:
        inv: Inventory = request.app.state.inventory
        try:
            remaining = inv.reserve(body.sku, body.quantity)
        except KeyError as exc:
            raise HTTPException(status_code=404, detail="unknown sku") from exc
        except ValueError as exc:
            raise HTTPException(status_code=409, detail="insufficient stock") from exc
        if remaining <= inv.low_stock_threshold:
            log.warning("low stock", extra={"fields": {"sku": body.sku, "remaining": remaining}})
        return {"sku": body.sku, "reserved": body.quantity, "remaining": remaining}

    return app


app = create_app() if os.environ.get("OIDC_ISSUER") else None
