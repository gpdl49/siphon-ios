"""ASGI factory for a private Siphon MCP instance."""

import os

import httpx
from starlette.types import ASGIApp, Receive, Scope, Send

from .auth import OAuthBoundary, ZitadelIntrospection, ZitadelSiphonRole
from .http import create_app
from .jobs import Jobs


def configured_app() -> ASGIApp:
    resource_url = os.environ["SIPHON_MCP_RESOURCE_URL"]
    issuer = os.environ["SIPHON_ZITADEL_ISSUER"]
    audience = os.environ["SIPHON_MCP_PROJECT_ID"]
    homestacks_project = os.environ["SIPHON_HOMESTACKS_PROJECT_ID"]
    introspection_client_id = os.environ["SIPHON_INTROSPECTION_CLIENT_ID"]
    client_ids = frozenset(
        client_id.strip() for client_id in os.environ["SIPHON_MCP_CLIENT_IDS"].split(",")
    )
    if audience == homestacks_project:
        raise ValueError("The MCP audience must be a dedicated Zitadel project")
    if introspection_client_id in client_ids:
        raise ValueError("The introspection application cannot also be a public client")

    identity = httpx.AsyncClient(timeout=5, trust_env=False)
    metube = httpx.AsyncClient(
        base_url="http://127.0.0.1:8081/",
        timeout=httpx.Timeout(60, connect=5),
        trust_env=False,
    )
    authorization = OAuthBoundary(
        issuer=issuer,
        audience=audience,
        client_ids=client_ids,
        introspect=ZitadelIntrospection(
            issuer,
            identity,
            introspection_client_id,
            os.environ["SIPHON_INTROSPECTION_CLIENT_SECRET"],
        ),
        has_live_role=ZitadelSiphonRole(
            issuer,
            identity,
            os.environ["SIPHON_ZITADEL_ROLE_READER_TOKEN"],
            os.environ["SIPHON_ZITADEL_ORG_ID"],
            homestacks_project,
        ),
    )
    jobs = Jobs(metube, os.environ["SIPHON_MCP_DATABASE"])
    app = create_app(jobs, authorization, resource_url=resource_url)

    async def lifespan_app(scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] == "lifespan":
            try:
                async with identity, metube:
                    await app(scope, receive, send)
            finally:
                jobs.close()
        else:
            await app(scope, receive, send)

    return lifespan_app
