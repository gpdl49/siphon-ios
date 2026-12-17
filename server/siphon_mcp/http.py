"""Authenticated, stateless Streamable HTTP transport for the two Siphon tools."""

import re
from contextvars import ContextVar

from mcp.server.fastmcp import FastMCP
from mcp.server.fastmcp.exceptions import ToolError
from mcp.server.transport_security import TransportSecuritySettings
from mcp.types import ToolAnnotations
from starlette.datastructures import Headers
from starlette.requests import Request
from starlette.responses import JSONResponse
from starlette.types import ASGIApp, Receive, Scope, Send

from .auth import AuthorizationUnavailable, Caller, InvalidToken, OAuthBoundary, RoleDenied, https_url
from .jobs import JobError, Jobs

BEARER = re.compile(r"Bearer +([A-Za-z0-9._~+/\-]+=*)", re.IGNORECASE)
MCP_PATH = "/mcp"
METADATA_PATH = "/.well-known/oauth-protected-resource" + MCP_PATH


def create_app(
    jobs: Jobs,
    authorization: OAuthBoundary,
    *,
    resource_url: str,
) -> ASGIApp:
    """Create the ASGI app with explicitly supplied authorization and job storage."""
    resource = https_url(resource_url)
    if resource.path != MCP_PATH:
        raise ValueError("Resource URL must end with /mcp")
    origin = f"{resource.scheme}://{resource.netloc}"
    metadata_url = origin + METADATA_PATH
    caller_context: ContextVar[Caller] = ContextVar("siphon_caller")

    mcp = FastMCP(
        "Siphon",
        stateless_http=True,
        json_response=True,
        max_request_body_size=16 * 1024,
        transport_security=TransportSecuritySettings(
            enable_dns_rebinding_protection=True,
            allowed_hosts=[resource.netloc],
            allowed_origins=[origin],
        ),
    )

    @mcp.tool(annotations=ToolAnnotations(
        destructiveHint=False, openWorldHint=True, idempotentHint=False
    ))
    async def submit_video(url: str) -> dict[str, str]:
        """Submit one YouTube video to Siphon and return its private job handle."""
        caller = caller_context.get()
        try:
            return await jobs.submit(caller.issuer, caller.subject, url)
        except JobError as error:
            raise ToolError(str(error)) from None

    @mcp.tool(annotations=ToolAnnotations(readOnlyHint=True, openWorldHint=True))
    async def get_submission_status(job_id: str) -> dict[str, str]:
        """Check the status of a Siphon submission that belongs to your account."""
        caller = caller_context.get()
        try:
            return await jobs.status(caller.issuer, caller.subject, job_id)
        except JobError as error:
            raise ToolError(str(error)) from None

    @mcp.custom_route(METADATA_PATH, methods=["GET"])
    async def metadata(_: Request) -> JSONResponse:
        return JSONResponse({
            "resource": resource_url,
            "authorization_servers": [authorization.issuer],
            "bearer_methods_supported": ["header"],
            "scopes_supported": authorization.supported_scopes,
        })

    @mcp.custom_route("/healthz", methods=["GET"])
    async def health(_: Request) -> JSONResponse:
        return JSONResponse({"status": "ok"}, headers={"Cache-Control": "no-store"})

    @mcp.custom_route("/readyz", methods=["GET"])
    async def ready(_: Request) -> JSONResponse:
        reachable = await jobs.metube_reachable()
        return JSONResponse(
            {"status": "ok" if reachable else "unavailable"},
            status_code=200 if reachable else 503,
            headers={"Cache-Control": "no-store"},
        )

    app = mcp.streamable_http_app()

    async def authenticated_app(scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http" or scope["path"] != MCP_PATH:
            await app(scope, receive, send)
            return

        headers = Headers(scope=scope)
        origins = headers.getlist("origin")
        if origins and origins != [origin]:
            response = JSONResponse({"error": "forbidden_origin"}, status_code=403)
            await response(scope, receive, send)
            return

        credentials = headers.getlist("authorization")
        bearer = BEARER.fullmatch(credentials[0]) if len(credentials) == 1 else None
        try:
            if bearer is None or len(bearer[1]) > 8192:
                raise InvalidToken
            caller = await authorization.authorize(bearer[1])
        except InvalidToken:
            challenge = f'Bearer resource_metadata="{metadata_url}"'
            if credentials:
                challenge += ', error="invalid_token"'
            response = JSONResponse(
                {"error": "unauthorized"},
                status_code=401,
                headers={"WWW-Authenticate": challenge, "Cache-Control": "no-store"},
            )
        except RoleDenied:
            response = JSONResponse({"error": "forbidden"}, status_code=403)
        except AuthorizationUnavailable:
            response = JSONResponse({"error": "authorization_unavailable"}, status_code=503)
        else:
            context_token = caller_context.set(caller)
            try:
                await app(scope, receive, send)
            finally:
                caller_context.reset(context_token)
            return
        await response(scope, receive, send)

    return authenticated_app
