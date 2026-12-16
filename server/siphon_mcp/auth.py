"""OAuth resource-server policy. The live Zitadel integration supplies the role check."""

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
LiveRoleCheck = Callable[[Caller], Awaitable[bool]]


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
    introspect: Introspect
    has_live_role: LiveRoleCheck

    def __post_init__(self):
        https_url(self.issuer)
        if not self.audience or not self.client_ids or "" in self.client_ids:
            raise ValueError("An MCP audience and a nonempty client allowlist are required")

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
            or not (
                audience == self.audience
                or isinstance(audience, list) and self.audience in audience
            )
            or type(expiry) is not int
            or expiry <= now
            or type(not_before) is not int
            or not_before > now
        ):
            raise InvalidToken
        caller = Caller(self.issuer, subject)
        if await self.has_live_role(caller) is not True:
            raise RoleDenied
        if expiry <= time.time():
            raise InvalidToken
        return caller


class ZitadelSiphonRole:
    """Check the current active-human state and Homestacks project grants."""

    def __init__(
        self,
        issuer: str,
        client: httpx.AsyncClient,
        reader_token: str,
        organization_id: str,
        project_id: str,
    ):
        https_url(issuer)
        if not reader_token or not organization_id or not project_id:
            raise ValueError("A role reader credential, organization, and project are required")
        self.issuer = issuer
        self.client = client
        self.organization_id = organization_id
        self.project_id = project_id
        self.headers = {
            "Authorization": f"Bearer {reader_token}",
            "x-zitadel-orgid": organization_id,
            "Accept": "application/json",
        }

    async def __call__(self, caller: Caller) -> bool:
        if caller.issuer != self.issuer or not caller.subject.isascii() or not caller.subject.isdecimal():
            return False
        user = await self._request("GET", f"/v2/users/{caller.subject}")
        if user is None:
            return False
        profile = user.get("user")
        if not isinstance(profile, dict):
            raise AuthorizationUnavailable
        if (
            profile.get("userId") != caller.subject
            or profile.get("state") != "USER_STATE_ACTIVE"
            or not isinstance(profile.get("human"), dict)
        ):
            return False

        path = "/management/v1/users/grants/_search"
        page_size = 100
        for offset in range(0, 10_000, page_size):
            page = await self._request("POST", path, json={
                "query": {"offset": str(offset), "limit": page_size, "asc": True},
                "queries": [
                    {"userIdQuery": {"userId": caller.subject}},
                    {"projectIdQuery": {"projectId": self.project_id}},
                ],
            })
            grants = page.get("result", []) if page is not None else None
            if not isinstance(grants, list):
                raise AuthorizationUnavailable
            if any(self._has_siphon(grant, caller.subject) for grant in grants):
                return True
            if len(grants) < page_size:
                return False
        raise AuthorizationUnavailable

    def _has_siphon(self, grant: object, subject: str) -> bool:
        if not isinstance(grant, dict):
            return False
        details = grant.get("details")
        roles = grant.get("roleKeys")
        return (
            grant.get("userId") == subject
            and grant.get("projectId") == self.project_id
            and grant.get("state") == "USER_GRANT_STATE_ACTIVE"
            and isinstance(details, dict)
            and details.get("resourceOwner") == self.organization_id
            and isinstance(roles, list)
            and "siphon" in roles
        )

    async def _request(self, method: str, path: str, **kwargs) -> dict | None:
        try:
            response = await self.client.request(
                method,
                self.issuer.rstrip("/") + path,
                headers=self.headers,
                follow_redirects=False,
                **kwargs,
            )
            if method == "GET" and response.status_code == 404:
                return None
            response.raise_for_status()
            body = response.json()
        except (httpx.HTTPError, ValueError, RecursionError) as error:
            raise AuthorizationUnavailable from error
        if not isinstance(body, dict):
            raise AuthorizationUnavailable
        return body
