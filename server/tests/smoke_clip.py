"""Run inside the network-isolated production image with its real media binaries."""

import asyncio
import json
import subprocess
import tempfile
from pathlib import Path

import httpx

from siphon_mcp.auth import Caller
from siphon_mcp.captions import transcribe
from siphon_mcp.clips import Clips, Settings


class Source:
    async def clip_filename(self, issuer, subject, job_id):
        return "sample.mp4"


async def main():
    owner = Caller("fixture", "viewer")
    with tempfile.TemporaryDirectory() as folder:
        directory = Path(folder)
        sample = directory / "sample.mp4"
        subprocess.run([
            "ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=320x240:rate=24",
            "-f", "lavfi", "-i", "anullsrc", "-t", "1", "-c:v", "libx264", "-c:a", "aac", str(sample),
        ], check=True)
        # Exercise the bundled model without relying on a particular transcription of silence.
        assert isinstance(await transcribe(sample), list)

        def respond(request):
            if request.url.path == "/clips/subtitles":
                return httpx.Response(200, headers={"Content-Type": "text/vtt"},
                                      text="WEBVTT\n\n00:05.000 --> 00:06.000\nHello\n")
            return httpx.Response(200, headers={"Content-Type": "video/mp4"}, content=sample.read_bytes())

        async with httpx.AsyncClient(base_url="http://127.0.0.1:8080/", transport=httpx.MockTransport(respond)) as client:
            clips = Clips(Source(), client, directory)
            for kind in ("video", "silent", "audio", "gif"):
                visual = kind != "audio"
                settings = Settings(start=5, end=6, format=kind, crop="square" if visual else "original",
                                    caption_source="subtitles" if visual else "none")
                clip_id = (await clips.create(owner, "fixture", settings))["clip_id"]
                await clips.entries[clip_id].task
                status = clips.status(owner, clip_id)
                assert status["status"] == "ready", status
                assert bool(status["captions"]) == visual
                result = subprocess.check_output([
                    "ffprobe", "-loglevel", "error", "-show_streams", "-of", "json", str(clips.entries[clip_id].path),
                ])
                streams = json.loads(result)["streams"]
                assert any(s["codec_type"] == "audio" for s in streams) == (kind in ("video", "audio"))
                if visual:
                    preview = await clips.preview(owner, clip_id, 0.5)
                    assert preview.startswith(b"\xff\xd8")
                    video = next(s for s in streams if s["codec_type"] == "video")
                    assert video["width"] == video["height"]
                await clips.delete(owner, clip_id)
                print(f"Verified {kind}")


if __name__ == "__main__":
    asyncio.run(main())
