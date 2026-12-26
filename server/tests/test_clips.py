import asyncio
import base64
import json

import httpx
import pytest
from pydantic import ValidationError
from starlette.testclient import TestClient

from siphon_mcp.auth import Caller
from siphon_mcp.clips import Clips, Settings
from siphon_mcp.http import create_app
from siphon_mcp.jobs import JobError
from test_http import HEADERS, ISSUER, ROLE_CLAIM, SERVER, IdentityProvider, rpc

OWNER = Caller(ISSUER, "human")
OTHER = Caller(ISSUER, "somebody-else")


class Source:
    async def clip_filename(self, issuer, subject, job_id):
        if (issuer, subject, job_id) != (ISSUER, "human", "mine"):
            raise JobError("Unavailable")
        return "example + movie.mp4"


def respond(request):
    assert request.url.host == "127.0.0.1"
    assert "Authorization" not in request.headers
    if request.url.path == "/clips/subtitles":
        assert request.url.params["filename"] == "example + movie.mp4"
        return httpx.Response(200, headers={"Content-Type": "text/vtt; charset=utf-8"},
                              text="WEBVTT\n\n00:20.000 --> 00:21.000\nHello\n")
    assert json.loads(request.content) == {"filename": "example + movie.mp4", "start": 20, "end": 22}
    return httpx.Response(200, headers={"Content-Type": "video/mp4"}, content=b"abcdef")


@pytest.fixture
async def clips(tmp_path):
    async with httpx.AsyncClient(base_url="http://127.0.0.1:8080/", transport=httpx.MockTransport(respond)) as client:
        service = Clips(Source(), client, tmp_path)
        yield service
        await service.close()
        assert not list(tmp_path.iterdir())


@pytest.mark.parametrize("args", [
    {"start": 0, "end": 301}, {"start": 0, "end": 30.01, "format": "gif"},
    {"start": 0, "end": float("nan")}, {"start": 1, "end": 1},
    {"start": 0, "end": 1, "format": "audio", "crop": "portrait"},
    {"start": 2, "end": 3, "captions": [{"start": 1, "end": 2, "text": "gone"}]},
    {"start": 0, "end": 1, "size": 2}, {"start": 0, "end": 1, "filename": "anything"},
])
def test_validation(args):
    with pytest.raises(ValidationError):
        Settings(**args)


async def test_owner_read_expiry_and_limits(clips):
    settings = Settings(start=20, end=22)
    with pytest.raises(JobError):
        await clips.create(OTHER, "mine", settings)
    clip_id = (await clips.create(OWNER, "mine", settings))["clip_id"]
    with pytest.raises(JobError, match="busy"):
        await clips.create(OWNER, "mine", settings)
    await clips.entries[clip_id].task
    assert clips.status(OWNER, clip_id)["bytes"] == 6
    for caller in (OTHER, Caller("other-issuer", OWNER.subject)):
        with pytest.raises(JobError):
            clips.read(caller, clip_id, 0, 6)
        with pytest.raises(JobError):
            await clips.delete(caller, clip_id)
    with pytest.raises(JobError):
        clips.read(OWNER, clip_id, 0, 49153)
    first = clips.read(OWNER, clip_id, 0, 2)
    second = clips.read(OWNER, clip_id, first["next_offset"], 5)
    assert base64.b64decode(first["data"]) + base64.b64decode(second["data"]) == b"abcdef"
    assert second["next_offset"] is None
    clips._expire(clip_id)
    with pytest.raises(JobError):
        clips.status(OWNER, clip_id)


@pytest.mark.parametrize("source", ["subtitles", "speech"])
async def test_editable_caption_times(clips, source, monkeypatch):
    async def transcribe(path):
        return [{"text": "Hello", "start": 0, "end": 1}]

    async def render(path, output, settings, captions):
        assert captions == [{"text": "Hello", "start": 20, "end": 21}]
        output.write_bytes(b"rendered")

    monkeypatch.setattr("siphon_mcp.clips.caption_tools.transcribe", transcribe)
    monkeypatch.setattr("siphon_mcp.clips.render", render)
    clip_id = (await clips.create(OWNER, "mine", Settings(start=20, end=22, caption_source=source)))["clip_id"]
    await clips.entries[clip_id].task
    assert clips.status(OWNER, clip_id)["captions"][0]["start"] == 20


async def test_cancel_and_error_cleanup(clips, monkeypatch):
    started = asyncio.Event()

    async def render(path, output, *_):
        output.write_bytes(b"partial")
        started.set()
        await asyncio.Event().wait()

    monkeypatch.setattr("siphon_mcp.clips.render", render)
    clip_id = (await clips.create(OWNER, "mine", Settings(start=20, end=22, format="silent")))["clip_id"]
    await asyncio.wait_for(started.wait(), 2)
    await clips.delete(OWNER, clip_id)
    assert not list(clips.directory.iterdir())


def test_clip_rpc_and_download_reauthorize(tmp_path):
    identity = IdentityProvider()
    jobs = Source()
    sidecar = httpx.AsyncClient(base_url="http://127.0.0.1:8080/", transport=httpx.MockTransport(respond))
    service = Clips(jobs, sidecar, tmp_path)
    app = create_app(jobs, identity.boundary(), resource_url=SERVER + "/mcp", clips=service)
    with TestClient(app, base_url=SERVER) as client:
        def call(name, **arguments):
            return rpc(client, "tools/call", {"name": name, "arguments": arguments}).json()["result"]

        names = {t["name"] for t in rpc(client, "tools/list").json()["result"]["tools"]}
        assert names == {"submit_video", "get_submission_status", "create_clip", "get_clip_status",
                         "read_clip", "delete_clip", "preview_clip"}
        assert call("create_clip", job_id="mine", start=0, end=301)["isError"]
        created = call("create_clip", job_id="mine", start=20, end=22)["structuredContent"]
        clip_id = created["clip_id"]
        status = call("get_clip_status", clip_id=clip_id)["structuredContent"]
        url = status["download_url"]
        assert client.get(url).status_code == 401
        assert client.get(url, headers=HEADERS).content == b"abcdef"
        assert call("read_clip", clip_id=clip_id)["structuredContent"]["data"] == "YWJjZGVm"
        identity.claims["sub"] = OTHER.subject
        assert client.get(url, headers=HEADERS).status_code == 404
        assert call("delete_clip", clip_id=clip_id)["isError"]
        assert call("preview_clip", clip_id=clip_id)["isError"]
        identity.claims["sub"] = OWNER.subject
        roles = identity.claims.pop(ROLE_CLAIM)
        assert client.get(url, headers=HEADERS).status_code == 403
        identity.claims[ROLE_CLAIM] = roles
        assert call("delete_clip", clip_id=clip_id)["structuredContent"]["status"] == "deleted"
        assert client.get(url, headers=HEADERS).status_code == 404
