from __future__ import annotations

import sys
import time
from collections.abc import Callable
from pathlib import Path

import jwt
import pytest
from cryptography.hazmat.primitives.asymmetric import rsa

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from common.auth import TokenVerifier  # noqa: E402

ISSUER = "https://sso.platform.internal/realms/platform"


@pytest.fixture(scope="session")
def signing_key() -> rsa.RSAPrivateKey:
    return rsa.generate_private_key(public_exponent=65537, key_size=2048)


@pytest.fixture(scope="session")
def other_key() -> rsa.RSAPrivateKey:
    return rsa.generate_private_key(public_exponent=65537, key_size=2048)


@pytest.fixture
def make_token(signing_key: rsa.RSAPrivateKey) -> Callable[..., str]:
    def _make(
        groups: list[str],
        audience: str | list[str] = ("orders-api", "inventory-api"),  # type: ignore[assignment]
        issuer: str = ISSUER,
        expires_in: int = 300,
        key: rsa.RSAPrivateKey | None = None,
        username: str = "alice",
    ) -> str:
        now = int(time.time())
        claims = {
            "iss": issuer,
            "sub": f"sub-{username}",
            "aud": list(audience) if not isinstance(audience, str) else audience,
            "iat": now,
            "exp": now + expires_in,
            "preferred_username": username,
            "groups": groups,
        }
        return jwt.encode(claims, key or signing_key, algorithm="RS256", headers={"kid": "test"})

    return _make


@pytest.fixture
def verifier_factory(signing_key: rsa.RSAPrivateKey) -> Callable[[str], TokenVerifier]:
    public = signing_key.public_key()

    def _factory(audience: str) -> TokenVerifier:
        return TokenVerifier(issuer=ISSUER, audience=audience, key_resolver=lambda _t: public)

    return _factory
