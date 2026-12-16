# Siphon MCP server

The server exposes two tools over stateless Streamable HTTP at `/mcp`.

| Tool | Argument | Result |
| --- | --- | --- |
| `submit_video` | `url` | A private `job_id` and the submission status |
| `get_submission_status` | `job_id` | The job's current status |

The adapter accepts individual YouTube watch, Shorts, and youtu.be links and
rebuilds them as canonical HTTPS watch URLs. It sends fixed video download
options to MeTube. Playlist-only, channel, and other site links are outside
this pilot's supported input. An unknown status covers cases where the
adapter cannot prove that MeTube created or still retains the submission.
Check a returned job handle before making another submission. The adapter
sends each add request once.

## MeTube contract and queue ownership

The [Homestacks deployment](https://github.com/gpdl49/homestacks/blob/e05c1b3a/clusters/centerpoint/siphon-system/install/03-deployment.yaml)
pins `ghcr.io/alexta69/metube:2026.12.14@sha256:cc363cb533d73651ccccd03f80dda4458226ae4708eef6bb9e663cbb6c2dfe8e`.
That tag resolves to `209badf54d2837df6ed31775b9e68efca5c57ca6`. Its
[`/add` handler](https://github.com/alexta69/metube/blob/209badf54d2837df6ed31775b9e68efca5c57ca6/app/main.py#L1094-L1112)
returns JSON encoded as text without an ID. An active or pending duplicate
returns `status: ok` with an `Already in queue` message. The
[queue implementation](https://github.com/alexta69/metube/blob/209badf54d2837df6ed31775b9e68efca5c57ca6/app/ytdl.py#L2045-L2073)
deduplicates by yt-dlp's extracted webpage URL. The
[`/history` handler](https://github.com/alexta69/metube/blob/209badf54d2837df6ed31775b9e68efca5c57ca6/app/main.py#L1400-L1415)
returns all queue, pending and finished records.

Siphon generates independent random values for the private job handle and
MeTube's `custom_name_prefix`. After a clean add response it matches the
canonical URL and prefix and records the entry's nanosecond timestamp.
Subsequent lookups require all three values. The prefix is visible in the
MeTube title and filename. SQLite persists the private handle and its
verified issuer and subject. Forged handles, unknown handles and handles
owned by another account return the same error before any MeTube lookup.
The adapter returns only the handle and a fixed status. It cannot grant
privacy inside the existing MeTube web or native Siphon shared queue.
Recheck the add and history contract when Homestacks updates MeTube.

## Authorization

The public resource URL is fixed in configuration. A missing or unusable
bearer token gets HTTP 401 with a `WWW-Authenticate` challenge linking to
`/.well-known/oauth-protected-resource/mcp`. The resource metadata gives the
configured Zitadel issuer. Clients use per-human authorization code with
S256 PKCE and pre-registered public client IDs and redirect URIs. The
Zitadel v4.19.2 shared proof verified confidential introspection of access
tokens and showed that Zitadel accepts a resource URI without using it as
the token audience. The MCP adapter requires both its dedicated Zitadel
project ID in the introspected audience and an allowlisted client ID.
It verifies the issuer, subject, token type, and validity window. The
existing Siphon iOS ID token is rejected by this authorization path.

Every MCP request checks current active-human state and the Homestacks
`siphon` grant via the Zitadel API. Denials get HTTP 403 and a failed
authorization dependency gets HTTP 503. MCP request arguments, forwarded
identity headers, and token group claims cannot supply ownership or roles.
This server has no dynamic client registration endpoint.

## Local checks

```fish
cd server
uv run --locked --python 3.12 pytest
```

The tests use fake MeTube and Zitadel HTTP responses and run the authenticated
MCP endpoint in process.

## Homestacks deployment handoff

Keep production exposure disabled. The shared disposable Zitadel proof
passed. App registration, the least-privilege reader, and the selected
client's browser flow must be verified before routing production traffic.

- Run the adapter alongside MeTube in the existing Centerpoint Siphon pod.
  MeTube binds `http://127.0.0.1:8081/` and its Service publishes
  oauth2-proxy only. The adapter uses loopback for `POST /add` and
  `GET /history`. Keep the MeTube listener private. The existing app and
  web route continue through oauth2-proxy.
- Use one adapter process with a private persistent volume for its SQLite
  database and WAL files. Do not mount the MeTube downloads or state
  directories. Resolve SQLite storage ownership and retention as part of the
  deployment. Route only `/mcp` and its protected-resource metadata to the
  adapter when exposure is approved. Preserve the external Host header and
  allow the adapter to reach Zitadel over HTTPS. Apply a request deadline
  suitable for MeTube's synchronous extraction before add completes.
- Register a dedicated Siphon MCP project, its allowed public PKCE clients,
  and a confidential API app for introspection. Verify both the user read
  and project grant search with a dedicated read identity scoped to the
  intended organization and project. Keep the introspection secret and
  role reader credential in the deployment secret store. The disposable
  proof used broader privileges than a production reader should receive.
- Build the Python component from this directory and install the locked
  dependencies. The ASGI factory is
  `siphon_mcp.runtime:configured_app`. A private instance can be started
  from this directory with this command once its configuration exists.

  ```fish
  uv run --locked --no-dev uvicorn siphon_mcp.runtime:configured_app --factory --host 127.0.0.1
  ```

| Environment variable | Meaning |
| --- | --- |
| `SIPHON_MCP_RESOURCE_URL` | Canonical HTTPS URL ending in `/mcp` |
| `SIPHON_ZITADEL_ISSUER` | Exact token issuer, expected to be `https://z.vidur.xyz` |
| `SIPHON_MCP_PROJECT_ID` | Dedicated Siphon MCP Zitadel project ID |
| `SIPHON_MCP_CLIENT_IDS` | Comma-separated allowlist of registered public OAuth client IDs |
| `SIPHON_INTROSPECTION_CLIENT_ID` | Confidential API app client ID within the MCP project |
| `SIPHON_INTROSPECTION_CLIENT_SECRET` | Confidential API app secret |
| `SIPHON_ZITADEL_ROLE_READER_TOKEN` | Bearer credential for user and grant reads |
| `SIPHON_ZITADEL_ORG_ID` | Organization that owns the Homestacks project and `siphon` grants |
| `SIPHON_HOMESTACKS_PROJECT_ID` | Existing project that defines the `siphon` role |
| `SIPHON_MCP_DATABASE` | Private, writable SQLite database path |
