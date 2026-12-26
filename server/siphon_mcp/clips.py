"""Single-process clip work queue. Outputs stay private to the submitting principal."""

import asyncio
import base64
import logging
import secrets
import time
from dataclasses import dataclass, field
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Literal

import httpx
from pydantic import BaseModel, ConfigDict, Field, model_validator

from . import captions as caption_tools
from .auth import Caller
from .jobs import JobError, Jobs
from .render import RenderError, _run_ffmpeg, render

MAX_BYTES = 160 << 20
CACHE_BYTES = 400 << 20
LIFETIME = 1800
TYPES = {
    "video": ("mp4", "video/mp4"), "silent": ("mp4", "video/mp4"),
    "gif": ("gif", "image/gif"), "audio": ("m4a", "audio/mp4"),
}
Format = Literal["video", "silent", "gif", "audio"]
Crop = Literal["original", "square", "portrait", "landscape"]
Position = Literal["top", "center", "bottom"]
CaptionSource = Literal["none", "subtitles", "speech"]


class Cue(BaseModel):
    model_config = ConfigDict(extra="forbid", allow_inf_nan=False, strict=True)
    text: str = Field(min_length=1, max_length=500)
    start: float = Field(ge=0)
    end: float = Field(gt=0)

    @model_validator(mode="after")
    def valid(self):
        if not self.text.strip() or self.start >= self.end or "\x00" in self.text:
            raise ValueError("Invalid caption")
        return self


class Settings(BaseModel):
    model_config = ConfigDict(extra="forbid", allow_inf_nan=False, strict=True)
    start: float = Field(ge=0)
    end: float = Field(gt=0, le=604800)
    format: Format = "video"
    crop: Crop = "original"
    captions: list[Cue] = Field(default_factory=list, max_length=200)
    caption_source: CaptionSource = "none"
    position: Position = "bottom"
    size: float = Field(default=0.06, ge=0.03, le=0.12)
    yellow: bool = False

    @model_validator(mode="after")
    def valid(self):
        if not 0 < self.end - self.start <= (30 if self.format == "gif" else 300):
            raise ValueError("Choose up to 30 seconds for GIF or 300 seconds otherwise.")
        if self.format == "audio" and (self.captions or self.caption_source != "none" or self.crop != "original"):
            raise ValueError("Audio exports do not support captions or cropping.")
        if any(c.start >= self.end or c.end <= self.start for c in self.captions):
            raise ValueError("Captions must overlap the selected range.")
        return self


@dataclass
class Export:
    owner: Caller
    path: Path
    mime: str
    status: str = "rendering"
    task: asyncio.Task | None = None
    expiry: asyncio.TimerHandle | None = None
    expires_at: int = 0
    cues: list[dict] = field(default_factory=list)
    error: str = ""


class Clips:
    def __init__(self, jobs: Jobs, client: httpx.AsyncClient, directory: Path):
        self.jobs = jobs
        self.client = client
        self.directory = directory
        self.entries: dict[str, Export] = {}
        self.preview_lock = asyncio.Lock()

    def _owned(self, caller: Caller, clip_id: str) -> Export:
        entry = self.entries.get(clip_id)
        if not entry or entry.owner != caller:
            raise JobError("Clip unavailable or expired.")
        return entry

    async def create(self, caller: Caller, job_id: str, settings: Settings) -> dict:
        filename = await self.jobs.clip_filename(caller.issuer, caller.subject, job_id)
        # No await between checking capacity and reserving the only worker.
        if any(e.status == "rendering" for e in self.entries.values()):
            raise JobError("Clip renderer busy. Retry shortly.")
        used = sum(e.path.stat().st_size for e in self.entries.values() if e.status == "ready")
        if len(self.entries) >= 32 or used + MAX_BYTES > CACHE_BYTES:
            raise JobError("Clip storage full. Delete old clips or wait for expiry.")
        clip_id = secrets.token_urlsafe(24)
        extension, mime = TYPES[settings.format]
        entry = Export(caller, self.directory / f"{clip_id}.{extension}", mime)
        self.entries[clip_id] = entry
        entry.task = asyncio.create_task(self._run(clip_id, entry, filename, settings))
        return {"clip_id": clip_id, "status": entry.status}

    async def _fetch(self, filename: str, settings: Settings, path: Path, *, vtt=False):
        request = (
            self.client.stream("GET", "clips/subtitles", params={"filename": filename}, follow_redirects=False)
            if vtt else self.client.stream("POST", "clips", json={
                "filename": filename, "start": settings.start, "end": settings.end,
            }, follow_redirects=False)
        )
        async with request as response:
            expected = "text/vtt" if vtt else "video/mp4"
            if response.status_code != 200 or response.headers.get("content-type", "").split(";")[0] != expected:
                if vtt:
                    raise JobError("No WebVTT available. Try speech or manual captions.")
                raise JobError("Could not trim this video. Check the range or retry later.")
            with path.open("xb") as file:
                async for data in response.aiter_bytes(65536):
                    if file.tell() + len(data) > (4 << 20 if vtt else MAX_BYTES):
                        raise JobError("Media too large. Try a shorter clip.")
                    file.write(data)
                if not file.tell():
                    raise JobError("Empty media response.")

    async def _cues(self, filename: str, settings: Settings, source: Path) -> list[dict]:
        cues = list(settings.captions)
        imported = []
        if settings.caption_source == "subtitles":
            vtt = source.with_suffix(".vtt")
            await self._fetch(filename, settings, vtt, vtt=True)
            imported = await asyncio.to_thread(caption_tools.subtitles, vtt.read_text(encoding="utf-8-sig"))
        elif settings.caption_source == "speech":
            imported = await caption_tools.transcribe(source)
            for item in imported:
                item["start"] += settings.start
                item["end"] += settings.start
        for item in imported:
            if item["end"] > settings.start and item["start"] < settings.end:
                cues.append(Cue.model_validate(item))
        if settings.caption_source != "none" and len(cues) == len(settings.captions):
            raise JobError("No captions found in the selection.")
        if len(cues) > 200 or sum(len(c.text) for c in cues) > 12000:
            raise JobError("Too many captions. Try a shorter clip.")
        return [c.model_dump() for c in sorted(cues, key=lambda c: c.start)]

    async def _run(self, clip_id: str, entry: Export, filename: str, settings: Settings):
        try:
            async with asyncio.timeout(600):
                with TemporaryDirectory(dir=self.directory) as folder:
                    source = Path(folder) / "source.mp4"
                    await self._fetch(filename, settings, source)
                    cues = await self._cues(filename, settings, source)
                    if settings.format == "video" and settings.crop == "original" and not cues:
                        source.replace(entry.path)
                    else:
                        await render(source, entry.path, settings.model_dump(), cues)
                    if not 0 < entry.path.stat().st_size <= MAX_BYTES:
                        raise JobError("Export too large or empty. Try a shorter clip.")
                    entry.cues = cues
                    entry.status = "ready"
        except JobError as exc:
            entry.error = str(exc)
        except Exception as exc:
            # Never include filenames, subtitles, model output or HTTP bodies in errors.
            logging.warning("Clip production failed (%s)", type(exc).__name__)
            entry.error = "Export failed. Try a shorter range or different settings."
        finally:
            if entry.status != "ready":
                entry.path.unlink(missing_ok=True)
                entry.status = "failed"
            if clip_id in self.entries:
                entry.expires_at = int(time.time()) + LIFETIME
                entry.expiry = asyncio.get_running_loop().call_later(LIFETIME, self._expire, clip_id)

    def status(self, caller: Caller, clip_id: str) -> dict:
        entry = self._owned(caller, clip_id)
        result = {"clip_id": clip_id, "status": entry.status}
        if entry.status == "ready":
            result.update(mime_type=entry.mime, bytes=entry.path.stat().st_size,
                          captions=entry.cues, expires_at=entry.expires_at)
        if entry.error:
            result["error"] = entry.error
        return result

    async def preview(self, caller: Caller, clip_id: str, at: float) -> bytes:
        entry = self._owned(caller, clip_id)
        if entry.status != "ready" or entry.mime == "audio/mp4" or not 0 <= at < 300:
            raise JobError("Choose a time within a ready video or GIF.")
        if self.preview_lock.locked():
            raise JobError("Preview busy. Retry shortly.")
        async with self.preview_lock:
            with TemporaryDirectory(dir=self.directory) as folder:
                work = Path(folder)
                seek = ["-ss", f"{at:.6f}"]
                # GIFs are short and lack a reliable seek index.
                gif = entry.mime == "image/gif"
                args = ["-loglevel", "error", "-nostdin", "-protocol_whitelist", "file",
                        "-threads", "2", *([] if gif else seek), "-i", str(entry.path),
                        *(seek if gif else []), "-frames:v", "1", "-an", "-threads", "1",
                        "-vf", "scale=640:640:force_original_aspect_ratio=decrease",
                        "-f", "image2", "preview.jpg"]
                try:
                    async with asyncio.timeout(20):
                        await _run_ffmpeg(args, work)
                    self._owned(caller, clip_id)
                    return (work / "preview.jpg").read_bytes()
                except (OSError, RenderError, TimeoutError):
                    raise JobError("Frame unavailable. Choose a time inside the clip.") from None

    def open_download(self, caller: Caller, clip_id: str):
        entry = self._owned(caller, clip_id)
        if entry.status != "ready":
            raise JobError("Clip is not ready.")
        return entry.path.open("rb"), entry.mime, entry.path.stat().st_size

    def read(self, caller: Caller, clip_id: str, offset: int, length: int) -> dict:
        entry = self._owned(caller, clip_id)
        if entry.status != "ready":
            raise JobError("Clip is not ready.")
        size = entry.path.stat().st_size
        if not 0 <= offset < size or not 1 <= length <= 49152:
            raise JobError("Invalid offset or length.")
        with entry.path.open("rb") as file:
            file.seek(offset)
            data = file.read(length)
        end = offset + len(data)
        return {"data": base64.b64encode(data).decode(), "mime_type": entry.mime,
                "next_offset": end if end < size else None}

    def _expire(self, clip_id: str):
        entry = self.entries.pop(clip_id, None)
        if entry:
            if entry.expiry:
                entry.expiry.cancel()
            entry.path.unlink(missing_ok=True)

    async def delete(self, caller: Caller, clip_id: str):
        entry = self._owned(caller, clip_id)
        if entry.task and not entry.task.done():
            entry.task.cancel()
            await asyncio.gather(entry.task, return_exceptions=True)
        self._expire(clip_id)
        return {"status": "deleted"}

    async def close(self):
        for clip_id, entry in list(self.entries.items()):
            await self.delete(entry.owner, clip_id)
