"""OIDC bearer-token verification shared by the services.

Tokens are issued by Keycloak (realm "platform"). The Gateway already checks
them, but every service verifies again: signature (JWKS), issuer, audience,
expiry, and group membership. A compromised neighbour pod gains nothing by
skipping the Gateway.
"""

from __future__ import annotations

import os
from collections.abc import Callable, Iterable
from dataclasses import dataclass

import jwt
from fastapi import Depends, HTTPException, Request, status
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer

ALLOWED_ALGORITHMS = ["RS256", "ES256", "PS256"]

KeyResolver = Callable[[str], object]


@dataclass
class Principal:
    subject: str
    username: str
    groups: frozenset[str]
    token: str


class TokenVerifier:
    def __init__(
        self,
        issuer: str,
        audience: str,
        jwks_url: str | None = None,
        key_resolver: KeyResolver | None = None,
        leeway: int = 30,
    ) -> None:
        if not jwks_url and not key_resolver:
            raise ValueError("either jwks_url or key_resolver is required")
        self.issuer = issuer
        self.audience = audience
        self.leeway = leeway
        self._jwks = jwt.PyJWKClient(jwks_url, cache_keys=True, lifespan=300) if jwks_url else None
        self._key_resolver = key_resolver

    @classmethod
    def from_env(cls) -> TokenVerifier:
        return cls(
            issuer=os.environ["OIDC_ISSUER"],
            audience=os.environ["OIDC_AUDIENCE"],
            jwks_url=os.environ["OIDC_JWKS_URL"],
        )

    def _key_for(self, token: str) -> object:
        if self._key_resolver is not None:
            return self._key_resolver(token)
        assert self._jwks is not None
        return self._jwks.get_signing_key_from_jwt(token).key

    def verify(self, token: str) -> Principal:
        try:
            claims = jwt.decode(
                token,
                self._key_for(token),
                algorithms=ALLOWED_ALGORITHMS,
                audience=self.audience,
                issuer=self.issuer,
                leeway=self.leeway,
                options={"require": ["exp", "iat", "iss", "aud", "sub"]},
            )
        except (jwt.PyJWTError, jwt.PyJWKClientError) as exc:
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail="invalid token",
                headers={"WWW-Authenticate": 'Bearer error="invalid_token"'},
            ) from exc

        groups = claims.get("groups") or []
        if not isinstance(groups, list):
            groups = []
        # Keycloak may emit "/group" paths when full.path is on; normalise.
        normalised = frozenset(g.lstrip("/") for g in groups if isinstance(g, str))
        return Principal(
            subject=claims["sub"],
            username=claims.get("preferred_username", claims["sub"]),
            groups=normalised,
            token=token,
        )


_bearer = HTTPBearer(auto_error=False)


def require_groups(*allowed: str) -> Callable[..., Principal]:
    """FastAPI dependency: valid token AND membership in any of `allowed`."""
    allowed_set = frozenset(allowed)

    def dependency(
        request: Request,
        creds: HTTPAuthorizationCredentials | None = Depends(_bearer),
    ) -> Principal:
        if creds is None or creds.scheme.lower() != "bearer":
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail="missing bearer token",
                headers={"WWW-Authenticate": "Bearer"},
            )
        verifier: TokenVerifier = request.app.state.verifier
        principal = verifier.verify(creds.credentials)
        if allowed_set and not (principal.groups & allowed_set):
            raise HTTPException(status_code=status.HTTP_403_FORBIDDEN, detail="insufficient group membership")
        return principal

    return dependency


def has_any(principal: Principal, groups: Iterable[str]) -> bool:
    return bool(principal.groups & frozenset(groups))
