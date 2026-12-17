import json
import time

import httpx
import pytest
from starlette.testclient import TestClient

from siphon_mcp.auth import (
    AuthorizationUnavailable,
    Caller,
    OAuthBoundary,
    ZitadelIntrospection,
    ZitadelSiphonRole,
)
from siphon_mcp.http import create_app
from siphon_mcp.jobs import Jobs
from siphon_mcp.runtime import configured_app

ISSUER = "https://issuer.example"
SERVER = "https://siphon.example"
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
            "aud": ["mcp-project"],
            "exp": int(time.time()) + 120,
        }
        self.allowed = True
        self.role_checks = []
        self.tokens = []

    async def introspect(self, token):
        self.tokens.append(token)
        return self.claims

    async def live_role(self, caller):
        self.role_checks.append(caller)
        if self.allowed is None:
            raise AuthorizationUnavailable
        return self.allowed


@pytest.fixture
def server():
    identity = IdentityProvider()
    jobs = RecordingJobs()
    authorization = OAuthBoundary(
        ISSUER, "mcp-project", frozenset({"mcp-client"}), identity.introspect, identity.live_role
    )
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
    authorization = OAuthBoundary(
        ISSUER, "mcp-project", frozenset({"mcp-client"}), identity.introspect, identity.live_role
    )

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
    ("aud", ["other-project"]),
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
    assert not identity.role_checks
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
    identity.allowed = False
    identity.claims["groups"] = ["siphon"]
    assert rpc(client, "tools/call", args).status_code == 403
    identity.allowed = None
    assert rpc(client, "tools/call", args).status_code == 503
    assert len(jobs.calls) == 1
    assert identity.role_checks == [Caller(ISSUER, "human")] * 5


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


async def test_live_role_checks_the_human_and_exact_grant_on_every_request():
    active_human = True
    grants = [{
        "userId": "123",
        "projectId": "homestacks",
        "state": "USER_GRANT_STATE_ACTIVE",
        "details": {"resourceOwner": "org"},
        "roleKeys": ["siphon"],
    }]
    calls = []

    async def handle(request):
        calls.append(request.url.path)
        assert request.headers["authorization"] == "Bearer reader"
        assert request.headers["x-zitadel-orgid"] == "org"
        if request.url.path == "/v2/users/123":
            return httpx.Response(200, json={"user": {
                "userId": "123",
                "state": "USER_STATE_ACTIVE",
                "human" if active_human else "machine": {},
            }})
        assert request.url.path == "/management/v1/users/grants/_search"
        assert request.method == "POST"
        assert json.loads(request.content)["queries"] == [
            {"userIdQuery": {"userId": "123"}},
            {"projectIdQuery": {"projectId": "homestacks"}},
        ]
        return httpx.Response(200, json={"result": grants})

    async with httpx.AsyncClient(transport=httpx.MockTransport(handle)) as client:
        role = ZitadelSiphonRole(ISSUER, client, "reader", "org", "homestacks")
        caller = Caller(ISSUER, "123")
        assert await role(caller)
        grants[0]["details"] = {"resourceOwner": "another-org"}
        assert not await role(caller)
        grants[0]["details"] = {"resourceOwner": "org"}
        grants[0]["roleKeys"] = ["unrelated"]
        assert not await role(caller)
        active_human = False
        assert not await role(caller)
        assert calls.count("/v2/users/123") == 4
        assert calls.count("/management/v1/users/grants/_search") == 3
