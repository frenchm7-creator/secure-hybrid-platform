"""orders service.

- Callers need group app-orders-read (GET) or app-orders-write (POST).
- POST reserves stock in the inventory service, relaying the caller's token
  (inventory enforces its own audience and groups).
- Database credentials are short-lived and come from Vault Agent at
  $ORDERS_DB_URL_FILE; the file is re-read on every connection so rotated
  credentials are picked up without a restart. Without the file (unit tests,
  laptop runs) an in-memory store is used.
"""

from __future__ import annotations

import os
import threading
from datetime import UTC, datetime
from pathlib import Path
from typing import Any, Protocol

import httpx
from fastapi import Depends, FastAPI, HTTPException, Request, status
from pydantic import BaseModel, Field

from common.auth import Principal, TokenVerifier, require_groups
from common.observability import configure_logging, instrument

SERVICE = "orders"
READ_GROUPS = ("app-orders-read", "app-orders-write")
WRITE_GROUPS = ("app-orders-write",)

log = configure_logging(SERVICE)


class OrderIn(BaseModel):
    sku: str = Field(min_length=1, max_length=64, pattern=r"^[A-Z0-9-]+$")
    quantity: int = Field(gt=0, le=1000)


class Order(OrderIn):
    id: int
    created_by: str
    created_at: datetime


class Store(Protocol):
    def list(self, limit: int) -> list[Order]: ...
    def add(self, order: OrderIn, created_by: str) -> Order: ...
    def ready(self) -> bool: ...


class MemoryStore:
    def __init__(self) -> None:
        self._orders: list[Order] = []
        self._lock = threading.Lock()

    def list(self, limit: int) -> list[Order]:
        with self._lock:
            return list(reversed(self._orders))[:limit]

    def add(self, order: OrderIn, created_by: str) -> Order:
        with self._lock:
            o = Order(
                id=len(self._orders) + 1,
                sku=order.sku,
                quantity=order.quantity,
                created_by=created_by,
                created_at=datetime.now(UTC),
            )
            self._orders.append(o)
            return o

    def ready(self) -> bool:
        return True


class PostgresStore:
    def __init__(self, url_file: Path) -> None:
        self.url_file = url_file

    def _connect(self):  # type: ignore[no-untyped-def]
        import psycopg

        return psycopg.connect(self.url_file.read_text().strip(), connect_timeout=3)

    def list(self, limit: int) -> list[Order]:
        with self._connect() as conn:
            rows = conn.execute(
                "SELECT id, sku, quantity, created_by, created_at FROM orders ORDER BY id DESC LIMIT %s",
                (limit,),
            ).fetchall()
        return [Order(id=r[0], sku=r[1], quantity=r[2], created_by=r[3], created_at=r[4]) for r in rows]

    def add(self, order: OrderIn, created_by: str) -> Order:
        with self._connect() as conn:
            row = conn.execute(
                "INSERT INTO orders (sku, quantity, created_by) VALUES (%s, %s, %s) RETURNING id, created_at",
                (order.sku, order.quantity, created_by),
            ).fetchone()
        assert row is not None
        return Order(id=row[0], sku=order.sku, quantity=order.quantity, created_by=created_by, created_at=row[1])

    def ready(self) -> bool:
        if not self.url_file.exists():
            return False
        try:
            with self._connect() as conn:
                conn.execute("SELECT 1")
            return True
        except Exception:  # noqa: BLE001 - readiness must never raise
            return False


def build_store() -> Store:
    url_file = os.environ.get("ORDERS_DB_URL_FILE")
    if url_file:
        return PostgresStore(Path(url_file))
    return MemoryStore()


def create_app(
    verifier: TokenVerifier | None = None,
    store: Store | None = None,
    inventory_client: httpx.Client | None = None,
) -> FastAPI:
    app = FastAPI(title="orders", version="0.1.0", docs_url=None, redoc_url=None)
    app.state.verifier = verifier or TokenVerifier.from_env()
    app.state.store = store or build_store()
    app.state.inventory = inventory_client or httpx.Client(
        base_url=os.environ.get("INVENTORY_URL", "http://inventory:8080"), timeout=2.0
    )
    instrument(app, SERVICE)

    @app.get("/healthz", include_in_schema=False)
    def healthz() -> dict[str, str]:
        return {"status": "ok"}

    @app.get("/readyz", include_in_schema=False)
    def readyz(request: Request) -> dict[str, str]:
        if not request.app.state.store.ready():
            raise HTTPException(status_code=503, detail="database not ready")
        return {"status": "ready"}

    @app.get("/orders", response_model=list[Order])
    def list_orders(
        request: Request,
        limit: int = 50,
        principal: Principal = Depends(require_groups(*READ_GROUPS)),
    ) -> list[Order]:
        return request.app.state.store.list(max(1, min(limit, 200)))

    @app.post("/orders", response_model=Order, status_code=status.HTTP_201_CREATED)
    def create_order(
        body: OrderIn,
        request: Request,
        principal: Principal = Depends(require_groups(*WRITE_GROUPS)),
    ) -> Order:
        try:
            resp = request.app.state.inventory.post(
                "/reserve",
                json=body.model_dump(),
                headers={"Authorization": f"Bearer {principal.token}"},
            )
        except httpx.HTTPError as exc:
            log.error("inventory unreachable", extra={"fields": {"error": str(exc)}})
            raise HTTPException(status_code=503, detail="inventory unavailable") from exc

        if resp.status_code == 409:
            raise HTTPException(status_code=409, detail="insufficient stock")
        if resp.status_code in (401, 403):
            raise HTTPException(status_code=resp.status_code, detail="inventory denied reservation")
        if resp.status_code >= 400:
            raise HTTPException(status_code=502, detail="inventory error")

        order = request.app.state.store.add(body, principal.username)
        log.info(
            "order created",
            extra={"fields": {"order_id": order.id, "sku": order.sku, "user": principal.username}},
        )
        return order

    return app


def _app_factory() -> Any:
    return create_app()


# uvicorn orders.main:app
app = _app_factory() if os.environ.get("OIDC_ISSUER") else None
