# Siphon Clips

A synchronous FFmpeg service for completed MeTube videos. The Homestacks
sidecar listens on `127.0.0.1:8080` in the Siphon pod. The existing OAuth2
Proxy authenticates callers and checks the `siphon` role.

For native OIDC, keep the sidecar on loopback and expose clip routes only
through the MeTube broker. Set `SIPHON_OWNER_MEDIA=true` and mount the MeTube
download root read-only at `/downloads` (or set `DOWNLOAD_DIR`). The broker
must authorize the owner and pass the resolved relative filename in
`.metube-oidc/media/<64 lowercase hex>/<file>` form. The sidecar confines both
video and WebVTT reads to that owner directory. Leave the flag unset for
the legacy proxy deployment.

## API

Use the literal relative filename returned by MeTube history, including
subdirectories, spaces and punctuation. Send the literal name in JSON and
let the HTTP client URL-encode it when building the subtitle query.

| Request | Success |
| --- | --- |
| `POST /clips` with `Content-Type: application/json` and `{"filename":"Example [id].mp4","start":12.5,"end":40}` | `200 video/mp4`, with a finalized fast-start MP4 body. Times are seconds, with `0 ≤ start < end` and a maximum span of 300 seconds. FFmpeg seeks and re-encodes the selected interval as H.264 plus AAC when audio is present. The result ends at EOF if the file is shorter than the requested end. |
| `GET /clips/subtitles?filename=Example%20%5Bid%5D.mp4` | `200 text/vtt; charset=utf-8` with the original WebVTT sidecar on the source timeline. Checks `Example [id].vtt`, `Example [id].mp4.vtt`, then yt-dlp language-suffixed files. Prefers `.en.vtt`, then `.en-*.vtt`, then other languages in lexical order. Embedded tracks and formats other than WebVTT fall outside this endpoint. |
| `GET /healthz` | `200` on the pod loopback for exec probes. |

The service returns `400` for invalid filenames or intervals, `404` for
unavailable source files or WebVTT, `413` for bodies above 8 KiB, `415`
for clip requests without JSON content type, `422` when the video cannot
produce a clip, `503` when a worker is busy or the encoder is unavailable,
and `504` when encoding exceeds 120 seconds. Busy responses include
`Retry-After: 5`. The clip worker slot stays occupied until the response
finishes. The HTTP write deadline is 180 seconds.

## Homestacks integration

Add the clip container to the existing Siphon pod so OAuth2 Proxy and Clips
share loopback. Keep the Service and HTTPRoute pointed at OAuth2 Proxy on
port 4180. The only clip upstream paths are `/clips` and
`/clips/subtitles`. OAuth2 Proxy 7.15.x matches upstream URLs without a
trailing slash exactly and selects the longest matching path. [OAuth2 Proxy upstream documentation](https://oauth2-proxy.github.io/oauth2-proxy/configuration/overview/#upstreams-configuration)

Update these two settings on the existing OAuth2 Proxy container:

```yaml
- name: OAUTH2_PROXY_UPSTREAMS
  value: http://127.0.0.1:8080/clips,http://127.0.0.1:8080/clips/subtitles,http://127.0.0.1:8081/
- name: OAUTH2_PROXY_API_ROUTES
  value: '^/(add|history|delete|start|formats|cancel-add|retry|clips|clips/subtitles)(\?.*)?$'
```

Keep `OAUTH2_PROXY_ALLOWED_GROUPS=siphon`, the existing browser and iOS
authentication settings, and the existing `GET=^/version$` auth exemption.
The API regex includes an optional query string because OAuth2 Proxy matches
the request URI. Anonymous API calls receive an authentication error. Apply
a request and backend timeout of at least 185 seconds at the gateway for
the two exact clip paths through the same OAuth2 Proxy backend. The
existing one-hour OAuth2 Proxy upstream timeout covers this.

| Container setting | Value |
| --- | --- |
| Image | `ghcr.io/gpdl49/siphon-clips:sha-<commit>@sha256:<index-digest>` |
| User and group | `65532:65532`, non-root, with read and directory traversal permissions on the download mount |
| MeTube media | Existing `media` volume with `subPath: Downloads/siphon`, mounted read-only at `/downloads` |
| Scratch | Writable `/tmp` sized at 192 MiB, accessible to UID 65532. For a disk-backed `emptyDir`, account for the volume in the pod ephemeral-storage budget. |
| Security context | Read-only root filesystem, drop all capabilities, `allowPrivilegeEscalation: false`, RuntimeDefault seccomp |
| Readiness and liveness | Exec `/usr/local/bin/siphon-clips healthcheck`, with a probe timeout of at least 3 seconds |
| Resource limits | Start with 2 CPUs and 1 GiB RAM, then check representative 300-second clips against the render timeout. Allow for scratch memory as well if `/tmp` is a memory-backed volume. |

The service runs one encoder and up to four subtitle lookups at once. It
admits regular video sources up to 32 GiB through a confined download root.
FFmpeg receives a seekable file descriptor and an input protocol allowlist
limited to that descriptor protocol. The encoder caps decoded frame size,
threads and output settings, and writes each result to a private scratch
directory with a 160 MiB output limit. The server removes the directory
after the response or an error. Subtitle reads are capped at 4 MiB and
language fallback scans up to 32,768 directory entries.

After wiring the pod, check both clip URLs with no credentials, an account
without the `siphon` role, and a Siphon iOS bearer token with that role.
Verify the first two are denied and that the third can retrieve a short
clip and a known sidecar. Also verify that MeTube's `/history` and public
`/version` behave as before, and that the clip health endpoint is reachable
only from the pod.

## Tests and image publishing

Run `go test ./...` in this directory with Go 1.26+, FFmpeg 7.1+ and
FFprobe. The integration test generates its own synthetic video and checks
the clip contents, fractional timing and cleanup. To use the image's exact
FFmpeg package, run `docker build --target test --progress plain clip-server`
from the repository root.

The dedicated Siphon Clips workflow tests both Linux amd64 and arm64, then
builds and smoke-tests the corresponding runtime images. Pushes to
`main` that touch the service or its workflow publish the tested images
and a multi-arch `sha-<full commit SHA>` tag. The workflow summary reports
the index digest for the Homestacks image reference.
