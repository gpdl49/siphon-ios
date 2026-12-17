import time

import httpx
import pytest
from starlette.testclient import TestClient

from siphon_mcp.auth import (
    AuthorizationUnavailable,
    OAuthBoundary,
    ZitadelIntrospection,
)
from siphon_mcp.http import create_app
from siphon_mcp.jobs import Jobs
from siphon_mcp.runtime import configured_app

ISSUER = "https://issuer.example"
SERVER = "https://siphon.example"
ROLE_CLAIM = "urn:zitadel:iam:org:project:homestacks:roles"
HEADERS = {
    "Accept": "application/json, text/event-stream",
    "MCP-Protocol-Version": "2025-11-25",
    "Authorization": "Bearer access-token",
}


class RecordingJobs:
    def __init__(self):
        self.calls = []

    async def submit(self, issuer, subject, url):
        self.calls.append(("submit", issuer, subject, url))
        return {"job_id": "private", "status": "queued"}

    async def status(self, issuer, subject, job_id):
        self.calls.append(("status", issuer, subject, job_id))
        return {"job_id": job_id, "status": "queued"}


class IdentityProvider:
    def __init__(self):
        self.claims = {
            "active": True,
            "token_type": "Bearer",
            "client_id": "mcp-client",
            "iss": ISSUER,
            "sub": "human",
            "aud": ["mcp-project", "introspector"],
            ROLE_CLAIM: {"siphon": {"trusted-org": "homestacks.example"}},
            "exp": int(time.time()) + 120,
        }
        self.unavailable = False
        self.tokens = []

    async def introspect(self, token):
        self.tokens.append(token)
        if self.unavailable:
            raise AuthorizationUnavailable
        return self.claims

    def boundary(self):
        return OAuthBoundary(
            issuer=ISSUER,
            audience="mcp-project",
            client_ids=frozenset({"mcp-client"}),
            introspection_client_id="introspector",
            role_project_id="homestacks",
            organization_id="trusted-org",
            introspect=self.introspect,
        )


@pytest.fixture
def server():
    identity = IdentityProvider()
    jobs = RecordingJobs()
    authorization = identity.boundary()
    app = create_app(jobs, authorization, resource_url=SERVER + "/mcp")
    with TestClient(app, base_url=SERVER) as client:
        yield client, identity, jobs


def rpc(client, method, params=None, headers=HEADERS):
    return client.post(
        "/mcp",
        headers=headers,
        json={"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}},
    )


def test_metadata_and_bearer_challenge(server):
    client, identity, jobs = server
    challenge = client.get("/mcp")
    assert challenge.status_code == 401
    assert challenge.headers["www-authenticate"] == (
        'Bearer resource_metadata="https://siphon.example/.well-known/oauth-protected-resource/mcp"'
    )
    response = client.get("/.well-known/oauth-protected-resource/mcp")
    assert response.status_code == 200
    assert response.json() == {
        "resource": SERVER + "/mcp",
        "authorization_servers": [ISSUER],
        "bearer_methods_supported": ["header"],
        "scopes_supported": ["openid", "offline_access", "urn:zitadel:iam:org:project:id:introspector:aud"],
    }
    assert not identity.tokens
    assert not jobs.calls


@pytest.mark.parametrize("setting,value,error", [
    ("SIPHON_MCP_PROJECT_ID", "homestacks", "dedicated Zitadel project"),
    ("SIPHON_MCP_CLIENT_IDS", "client, introspector", "cannot also be a public client"),
])
def test_runtime_rejects_mixed_identity_configuration(monkeypatch, setting, value, error):
    for name, default in {
        "SIPHON_MCP_RESOURCE_URL": SERVER + "/mcp",
        "SIPHON_ZITADEL_ISSUER": ISSUER,
        "SIPHON_MCP_PROJECT_ID": "dedicated-mcp",
        "SIPHON_HOMESTACKS_PROJECT_ID": "homestacks",
        "SIPHON_INTROSPECTION_CLIENT_ID": "introspector",
        "SIPHON_INTROSPECTION_CLIENT_SECRET": "fixture-secret",
        "SIPHON_ZITADEL_ORG_ID": "trusted-org",
        "SIPHON_MCP_CLIENT_IDS": "client",
    }.items():
        monkeypatch.setenv(name, default)
    monkeypatch.setenv(setting, value)
    with pytest.raises(ValueError, match=error):
        configured_app()


@pytest.mark.parametrize("status,body,expected", [
    (200, {"version": "2026.12.14", "yt-dlp": "2026.12.14"}, 200),
    (200, {"unexpected": "login or another service"}, 503),
    (302, {}, 503),
    (500, {}, 503),
])
def test_internal_probes_use_only_the_fixed_metube_version_endpoint(status, body, expected):
    identity = IdentityProvider()
    authorization = identity.boundary()

    def handle(request):
        assert request.method == "GET"
        assert str(request.url) == "http://127.0.0.1:8081/version"
        assert "authorization" not in request.headers
        return httpx.Response(status, json=body, headers={"Location": "https://other.example"})

    metube = httpx.AsyncClient(
        base_url="http://127.0.0.1:8081/", transport=httpx.MockTransport(handle)
    )
    jobs = Jobs(metube, ":memory:")
    app = create_app(jobs, authorization, resource_url=SERVER + "/mcp")
    try:
        with TestClient(app, base_url=SERVER) as client:
            assert client.get("/healthz").status_code == 200
            readiness = client.get("/readyz", headers=HEADERS)
            assert readiness.status_code == expected
            assert readiness.json() == {"status": "ok" if expected == 200 else "unavailable"}
            client.portal.call(metube.aclose)
    finally:
        jobs.close()
    assert not identity.tokens


@pytest.mark.parametrize("claim,value", [
    ("active", False),
    ("aud", ["other-project", "introspector"]),
    ("aud", ["mcp-project"]),
    ("aud", ["mcp-project", "introspector", "homestacks"]),
    ("act", {"sub": "delegated-actor"}),
    ("act", None),
    ("client_id", "native-ios"),
    ("client_id", ["mcp-client"]),
    ("iss", ISSUER + "/"),
    ("sub", ""),
    ("sub", None),
    ("exp", 0),
    ("exp", True),
    ("nbf", 9_999_999_999),
    ("token_type", "id_token"),
])
def test_invalid_tokens_always_challenged(server, claim, value):
    client, identity, jobs = server
    identity.claims[claim] = value
    response = rpc(client, "tools/list")
    assert response.status_code == 401
    assert 'error="invalid_token"' in response.headers["www-authenticate"]
    assert not jobs.calls


def test_query_tokens_and_untrusted_origins(server):
    client, identity, _ = server
    assert client.get("/mcp?access_token=anything").status_code == 401
    assert rpc(client, "tools/list", headers={**HEADERS, "Origin": "https://other.example"}).status_code == 403
    assert not identity.tokens


def test_submit_uses_verified_claims_instead_of_identity_headers(server):
    client, identity, jobs = server
    url = "https://youtu.be/dQw4w9WgXcQ"
    response = rpc(
        client,
        "tools/call",
        {"name": "submit_video", "arguments": {"url": url}},
        headers={**HEADERS, "X-Forwarded-User": "another-user"},
    )
    assert response.json()["result"]["structuredContent"] == {
        "job_id": "private", "status": "queued",
    }
    assert identity.tokens == ["access-token"]
    assert jobs.calls == [("submit", ISSUER, "human", url)]
    for path in ("/add", "/history", "/download/example", "/delete"):
        assert client.get(path, headers=HEADERS).status_code == 404


def test_role_is_checked_again_before_tool_execution(server):
    client, identity, jobs = server
    response = rpc(client, "initialize", {
        "protocolVersion": "2025-11-25",
        "capabilities": {},
        "clientInfo": {"name": "test", "version": "1"},
    })
    assert response.status_code == 200
    assert response.json()["result"]["protocolVersion"] == "2025-11-25"
    assert "mcp-session-id" not in response.headers

    listing = rpc(client, "tools/list")
    assert listing.status_code == 200
    assert {tool["name"] for tool in listing.json()["result"]["tools"]} == {
        "submit_video", "get_submission_status",
    }

    args = {"name": "get_submission_status", "arguments": {"job_id": "private"}}
    assert rpc(client, "tools/call", args).json()["result"]["structuredContent"] == {
        "job_id": "private", "status": "queued",
    }
    assert jobs.calls == [("status", ISSUER, "human", "private")]
    del identity.claims[ROLE_CLAIM]
    identity.claims["groups"] = ["siphon"]
    assert rpc(client, "tools/call", args).status_code == 403
    identity.unavailable = True
    assert rpc(client, "tools/call", args).status_code == 503
    assert len(jobs.calls) == 1
    assert identity.tokens == ["access-token"] * 5


@pytest.mark.parametrize("status,body", [(200, {"active": False}), (302, {}), (401, {}), (200, [])])
async def test_zitadel_introspection_uses_fixed_endpoint(status, body):
    async def handle(request):
        assert str(request.url) == ISSUER + "/oauth/v2/introspect"
        assert request.method == "POST"
        assert request.headers["authorization"] == "Basic YXBpOnNlY3JldA=="
        assert request.content == b"token=token&token_type_hint=access_token"
        return httpx.Response(status, json=body, headers={"Location": "https://other.example"})

    async with httpx.AsyncClient(transport=httpx.MockTransport(handle), follow_redirects=True) as client:
        introspect = ZitadelIntrospection(ISSUER, client, "api", "secret")
        if body == {"active": False}:
            assert await introspect("token") == body
        else:
            with pytest.raises(AuthorizationUnavailable):
                await introspect("token")


@pytest.mark.parametrize("roles", [
    {"siphon": {"other-org": "homestacks.example"}},
    {"other-role": {"trusted-org": "homestacks.example"}},
    {"siphon": ["trusted-org"]},
    {"siphon": {"trusted-org": None}},
    ["siphon"],
])
def test_role_requires_the_exact_project_role_and_organization(server, roles):
    client, identity, jobs = server
    identity.claims[ROLE_CLAIM] = roles
    identity.claims["urn:zitadel:iam:org:project:other:roles"] = {
        "siphon": {"trusted-org": "homestacks.example"}
    }
    assert rpc(client, "tools/list").status_code == 403
    assert not jobs.calls
