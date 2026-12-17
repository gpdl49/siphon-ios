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

For a private source checkout with configuration available, run the
ASGI factory from this directory.

```fish
uv run --locked --no-dev uvicorn siphon_mcp.runtime:configured_app --factory --host 127.0.0.1
```

## Container release

The Siphon MCP workflow builds and smoke-tests the locked image on native
amd64 and arm64 Linux runners. The smoke test uses the pinned MeTube image
in a network namespace without internet access and sends no download
requests.

After release approval, dispatch `Siphon MCP` from `main` with
`publish=true`. The publishing job uses the `siphon-mcp-publish` GitHub
environment. Configure its required reviewers before enabling release
publishing. Capture the verified
`ghcr.io/gpdl49/siphon-mcp:sha-<commit>@sha256:<index-digest>` reference
and confirm Centerpoint has read access to the package. The workflow has
no cluster credentials or deployment step.

## Homestacks deployment handoff

Stage Siphon after the Wardrobe pilot. The previous two-user disposable
Zitadel proof established the token contract. The production application
registrations, scoped credential, and selected client's login still need
to be verified in the rollout environment.

Centerpoint's `centerpoint` node is amd64 and has the ZFS pool used by the
current Siphon PVC. The `centerpoint-pi5` worker is arm64 and does not host
that pool. Build both `linux/amd64` and `linux/arm64`, and use the verified
multi-platform index digest as the Deployment image pin. The existing
MeTube and oauth2-proxy images keep their current release paths.

### Centerpoint manifests

Paths in this table are relative to
[`clusters/centerpoint/siphon-system`](https://github.com/gpdl49/homestacks/tree/002e86f43904ea7c4a383d0d9da8ecee9ec00864/clusters/centerpoint/siphon-system).

| Manifest | Change after the Wardrobe pilot |
| --- | --- |
| `install/02b-pvc-mcp-jobs.yaml` and `install/kustomization.yaml` | Add the `siphon-mcp-jobs` PVC, 1 GiB `ReadWriteOnce` on `openebs-zfs`, and include it. SQLite creates its WAL beside the database and needs a writable directory on local storage. |
| `install/03-deployment.yaml` | Add `siphon-mcp` to the existing single-replica `Recreate` Deployment. Bind the adapter to `0.0.0.0:8000` as named port `mcp` and mount only its PVC at `/var/lib/siphon-mcp`. Initialize ownership for UID/GID 65532 on that mount alone, with mode 0700. Run the adapter with a read-only root filesystem, no added capabilities and privilege escalation disabled. Use the Siphon MCP Secrets below and add them to the Reloader annotation. |
| `install/04b-service-mcp.yaml` and `install/kustomization.yaml` | Include a separate ClusterIP Service named `siphon-mcp`, selecting the `siphon` pod and mapping TCP 8000 to `mcp`. The current Service on 4180 serves the web and iOS clients. |
| `install/05-network-policies.yaml` | Extend staged gateway ingress to TCP 8000. Keep DNS and HTTPS egress to the fixed Zitadel issuer. Verify the allow and deny paths once policy enforcement is available. |
| `routing/02-httproute-siphon-mcp.yaml` and `routing/kustomization.yaml` | Add and include the route only after the private checks below. Use the existing `centerpoint-gateway` HTTPS wildcard listener for `siphon-mcp.vidur.xyz`. Confirm this hostname resolves to the gateway. Match `Exact` paths `/mcp` and `/.well-known/oauth-protected-resource/mcp` to `siphon-mcp:8000`, preserving the external Host and bearer header. Set `SIPHON_MCP_RESOURCE_URL=https://siphon-mcp.vidur.xyz/mcp`. Give the MCP rule a 90 s request timeout for MeTube extraction, the subsequent history lookup, and identity checks. The existing web and iOS hostname continues through oauth2-proxy. |

`flux/install.yaml` already waits for `nfs-server` and `openebs-install`.
`flux/routing.yaml` waits for `siphon-system` and `kgateway-config`. Stage
the workload and routing changes separately. The Wardrobe pilot is an
ordering dependency for the rollout, outside the steady-state Flux
dependency graph. For a private image, include a namespace-scoped
registry pull Secret in `secrets/kustomization.yaml` and reference it from
the Deployment's `imagePullSecrets`.

MeTube stays on `127.0.0.1:8081` within the pod's network namespace. The
adapter uses its fixed loopback client for `POST /add`, `GET /history`,
and the read-only `GET /version` connectivity check. It holds no MeTube
credentials and needs no MeTube volume. Use `GET /healthz` for container
liveness. Check `GET /readyz` privately through port-forwarding before
routing. It returns 200 when MeTube's version response is reachable and
503 otherwise. Keep it off the Pod readiness gate because that gate
also controls Service endpoints for the web and iOS clients. Keep both
probe paths out of the Gateway route.

### Zitadel and secrets

Use the Sinkhole provisioning tree
[`crossplane-system/zitadel-apps`](https://github.com/gpdl49/homestacks/tree/002e86f43904ea7c4a383d0d9da8ecee9ec00864/clusters/sinkhole/crossplane-system/zitadel-apps)
for the dedicated Siphon MCP audience project, public PKCE clients and
confidential introspection application. Keep the existing Siphon role
definition in `56-roles-siphon.yaml`. Deliver `project_id`, `oidc_client_id`,
`introspection_client_id`, and `introspection_client_secret` keys in
`siphon-mcp-zitadel` and the dedicated reader's `token` key in
`siphon-mcp-role-reader`. If the credentials are provisioned in Sinkhole,
add dedicated PushSecrets under
[`external-secrets-system/push`](https://github.com/gpdl49/homestacks/tree/002e86f43904ea7c4a383d0d9da8ecee9ec00864/clusters/sinkhole/external-secrets-system/push),
include them in its kustomization, and reuse
`stores/secretstore-centerpoint-siphon-system.yaml` to deliver them to
Centerpoint. Bind only the MCP container to these Secrets.

Before adding the route, confirm image pull by digest, database creation
on the new PVC, loopback readiness, metadata discovery, and the missing
bearer challenge. With the selected client, check PKCE sign-in, a
valid-user tool listing, a denied role, role removal with a previously
issued token, and native ID token rejection. These checks require no
video submission.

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
| `SIPHON_MCP_DATABASE` | Private, writable SQLite path. The image defaults to `/var/lib/siphon-mcp/jobs.sqlite3`. |
