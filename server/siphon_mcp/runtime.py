"""ASGI factory for a private Siphon MCP instance."""

import os
from pathlib import Path
from tempfile import TemporaryDirectory

import httpx
from starlette.types import ASGIApp, Receive, Scope, Send

from .auth import OAuthBoundary, ZitadelIntrospection
from .http import create_app
from .jobs import Jobs
from .clips import Clips


def configured_app() -> ASGIApp:
    resource_url = os.environ["SIPHON_MCP_RESOURCE_URL"]
    issuer = os.environ["SIPHON_ZITADEL_ISSUER"]
    audience = os.environ["SIPHON_MCP_PROJECT_ID"]
    homestacks_project = os.environ["SIPHON_HOMESTACKS_PROJECT_ID"]
    introspection_client_id = os.environ["SIPHON_INTROSPECTION_CLIENT_ID"]
    client_ids = frozenset(
        client_id.strip() for client_id in os.environ["SIPHON_MCP_CLIENT_IDS"].split(",")
    )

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
        introspection_client_id=introspection_client_id,
        role_project_id=homestacks_project,
        organization_id=os.environ["SIPHON_ZITADEL_ORG_ID"],
        introspect=ZitadelIntrospection(
            issuer,
            identity,
            introspection_client_id,
            os.environ["SIPHON_INTROSPECTION_CLIENT_SECRET"],
        ),
    )
    jobs = Jobs(metube, os.environ["SIPHON_MCP_DATABASE"])
    sidecar = httpx.AsyncClient(base_url="http://127.0.0.1:8080/", timeout=190, trust_env=False)
    directory = TemporaryDirectory(prefix="siphon-exports-")
    clips = Clips(jobs, sidecar, Path(directory.name))
    app = create_app(jobs, authorization, resource_url=resource_url, clips=clips)

    async def lifespan_app(scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] == "lifespan":
            try:
                async with identity, metube, sidecar:
                    await app(scope, receive, send)
            finally:
                await clips.close()
                directory.cleanup()
                jobs.close()
        else:
            await app(scope, receive, send)

    return lifespan_app
