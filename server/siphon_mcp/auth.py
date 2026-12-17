"""OAuth resource-server policy using a fresh Zitadel introspection per request."""

import base64
import time
from collections.abc import Awaitable, Callable, Mapping
from dataclasses import dataclass
from urllib.parse import quote_plus, urlsplit

import httpx


@dataclass(frozen=True)
class Caller:
    issuer: str
    subject: str


class InvalidToken(Exception):
    pass


class RoleDenied(Exception):
    pass


class AuthorizationUnavailable(Exception):
    pass


Introspect = Callable[[str], Awaitable[Mapping[str, object]]]


def https_url(value: str):
    parts = urlsplit(value)
    if (
        parts.scheme != "https"
        or not parts.hostname
        or parts.username is not None
        or parts.query
        or parts.fragment
        or any(ord(char) < 33 or ord(char) > 126 or char in '"\\' for char in value)
    ):
        raise ValueError("Expected a fixed HTTPS URL")
    # Validate the configured authority even when no explicit port is in use.
    _ = parts.port
    return parts


class ZitadelIntrospection:
    """Use a dedicated Zitadel API application's client secret for introspection."""

    def __init__(self, issuer: str, client: httpx.AsyncClient, client_id: str, secret: str):
        https_url(issuer)
        if not client_id or not secret:
            raise ValueError("An introspection client ID and secret are required")
        self.endpoint = issuer.rstrip("/") + "/oauth/v2/introspect"
        self.client = client
        credentials = f"{quote_plus(client_id)}:{quote_plus(secret)}".encode("ascii")
        self.authorization = "Basic " + base64.b64encode(credentials).decode("ascii")

    async def __call__(self, token: str) -> Mapping[str, object]:
        try:
            response = await self.client.post(
                self.endpoint,
                headers={"Authorization": self.authorization, "Accept": "application/json"},
                data={"token": token, "token_type_hint": "access_token"},
                follow_redirects=False,
            )
            response.raise_for_status()
            claims = response.json()
        except (httpx.HTTPError, ValueError, RecursionError) as error:
            raise AuthorizationUnavailable from error
        if not isinstance(claims, dict) or type(claims.get("active")) is not bool:
            raise AuthorizationUnavailable
        return claims


@dataclass(frozen=True)
class OAuthBoundary:
    issuer: str
    audience: str
    client_ids: frozenset[str]
    introspection_client_id: str
    role_project_id: str
    organization_id: str
    introspect: Introspect

    def __post_init__(self):
        https_url(self.issuer)
        if not all((self.audience, self.introspection_client_id, self.role_project_id, self.organization_id)):
            raise ValueError("MCP and role project IDs, introspector client ID, and organization ID are required")
        if not self.client_ids or "" in self.client_ids:
            raise ValueError("A nonempty client allowlist is required")
        if self.audience == self.role_project_id or self.audience == self.introspection_client_id:
            raise ValueError("The MCP audience must be a dedicated Zitadel project")
        if self.introspection_client_id in self.client_ids:
            raise ValueError("The introspection application cannot also be a public client")

    @property
    def supported_scopes(self) -> list[str]:
        return [
            "openid",
            "offline_access",
            f"urn:zitadel:iam:org:project:id:{self.introspection_client_id}:aud",
        ]

    async def authorize(self, token: str) -> Caller:
        claims = await self.introspect(token)
        client_id = claims.get("client_id")
        subject = claims.get("sub")
        audience = claims.get("aud")
        expiry = claims.get("exp")
        not_before = claims.get("nbf", 0)
        now = time.time()
        if (
            claims.get("active") is not True
            or claims.get("token_type") != "Bearer"
            or claims.get("iss") != self.issuer
            or not isinstance(subject, str)
            or not subject.strip()
            or not isinstance(client_id, str)
            or client_id not in self.client_ids
            or "act" in claims
            or not isinstance(audience, list)
            or self.audience not in audience
            or self.introspection_client_id not in audience
            or self.role_project_id in audience
            or type(expiry) is not int
            or expiry <= now
            or type(not_before) is not int
            or not_before > now
        ):
            raise InvalidToken

        # Inspect through the API app in the existing Homestacks project.
        # Zitadel recomputes its project role map for each active access token.
        roles = claims.get(f"urn:zitadel:iam:org:project:{self.role_project_id}:roles")
        organizations = roles.get("siphon") if isinstance(roles, dict) else None
        domain = organizations.get(self.organization_id) if isinstance(organizations, dict) else None
        if not isinstance(domain, str) or not domain:
            raise RoleDenied
        return Caller(self.issuer, subject)
