"""Render and inspect small, deterministic media fixtures with FFmpeg."""

from __future__ import annotations

import asyncio
import json
import subprocess
from pathlib import Path

import pytest

from siphon_mcp import render as renderer

pytestmark = pytest.mark.asyncio


def _ffmpeg(*args: str) -> bytes:
    return subprocess.run(
        ["ffmpeg", "-nostdin", "-loglevel", "error", *args],
        check=True, capture_output=True, timeout=20,
    ).stdout


@pytest.fixture(scope="module")
def source(tmp_path_factory: pytest.TempPathFactory) -> Path:
    source = tmp_path_factory.mktemp("source") / "source '[0]; %: ü.mp4"
    _ffmpeg(
        "-f", "lavfi", "-i", "color=blue:size=320x240:rate=20:duration=2",
        "-f", "lavfi", "-i", "sine=frequency=1000:duration=2",
        "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", str(source),
    )
    return source


def _probe(path: Path) -> dict:
    proc = subprocess.run(
        ["ffprobe", "-v", "error", "-show_streams", "-show_format", "-of", "json", str(path)],
        check=True, capture_output=True, timeout=20,
    )
    return json.loads(proc.stdout)


@pytest.mark.parametrize(
    ("format_", "suffix", "crop", "streams", "dimensions"),
    [
        ("video", ".mp4", "original", ["h264", "aac"], (320, 240)),
        ("silent", ".mp4", "square", ["h264"], (240, 240)),
        ("silent", ".mp4", "portrait", ["h264"], (126, 224)),
        ("gif", ".gif", "landscape", ["gif"], (320, 180)),
        ("audio", ".m4a", "original", ["aac"], None),
    ],
)
async def test_formats(
    source: Path, tmp_path: Path, format_: str, suffix: str, crop: str,
    streams: list[str], dimensions: tuple[int, int] | None,
) -> None:
    output = tmp_path / f"output '[0]; %: ü{suffix}"
    await renderer.render(source, output, {"start": 70, "end": 71.5, "format": format_, "crop": crop}, [])
    info = _probe(output)
    assert [stream["codec_name"] for stream in info["streams"]] == streams
    if dimensions:
        video = info["streams"][0]
        assert (video["width"], video["height"]) == dimensions
    assert float(info["format"]["duration"]) == pytest.approx(1.5, abs=0.08)
    assert list(tmp_path.iterdir()) == [output]


def _caption_rows(path: Path, timestamp: float, yellow: bool) -> list[int]:
    frame = _ffmpeg(
        "-ss", str(timestamp), "-i", str(path), "-frames:v", "1", "-pix_fmt", "rgb24",
        "-f", "rawvideo", "-threads:v", "1", "pipe:1",
    )
    assert len(frame) == 320 * 240 * 3
    return [
        index // (320 * 3)
        for index in range(0, len(frame), 3)
        if frame[index] > 150 and frame[index + 1] > 150
        and (frame[index + 2] < 100 if yellow else frame[index + 2] > 150)
    ]


@pytest.mark.parametrize(
    ("position", "yellow", "size", "region"),
    [("top", True, 0.12, (0, 100)), ("center", False, 0.06, (85, 155)),
     ("bottom", False, 0.03, (175, 240))],
)
async def test_captions_use_absolute_times_and_render_literal_text(
    source: Path, tmp_path: Path, position: str, yellow: bool, size: float,
    region: tuple[int, int],
) -> None:
    output = tmp_path / "captions.mp4"
    await renderer.render(
        source, output,
        {"start": 70, "end": 72, "position": position, "size": size, "yellow": yellow},
        [
            {"text": "%{eif:bad} ';[]\\ é", "start": 69.5, "end": 70.75},
            {"text": "Overlapping cue", "start": 70.3, "end": 70.75},
            {"text": "Right boundary", "start": 71.5, "end": 72.5},
            {"text": "Outside the clip", "start": 72, "end": 73},
        ],
    )
    first = _caption_rows(output, 0, yellow)
    both = _caption_rows(output, 0.5, yellow)
    assert region[0] <= min(first) <= max(first) < region[1]
    assert region[0] <= min(both) <= max(both) < region[1]
    assert max(both) - min(both) > max(first) - min(first)
    assert not _caption_rows(output, 0.75, yellow)
    assert _caption_rows(output, 1.75, yellow)


@pytest.mark.parametrize(("format_", "end"), [("gif", 31), ("video", 301), ("audio", 0), ("silent", float("nan"))])
async def test_invalid_durations(source: Path, tmp_path: Path, format_: str, end: float) -> None:
    with pytest.raises(renderer.RenderError, match="duration"):
        await renderer.render(source, tmp_path / "clip.mp4", {"start": 0, "end": end, "format": format_}, [])
    assert not list(tmp_path.iterdir())


async def test_failed_render_cleans_work_directory(tmp_path: Path) -> None:
    source = tmp_path / "invalid.mp4"
    source.write_bytes(b"invalid video")
    output = tmp_path / "clip.mp4"
    with pytest.raises(renderer.RenderError, match="could not render"):
        await renderer.render(source, output, {"start": 0, "end": 2}, [])
    assert list(tmp_path.iterdir()) == [source]


async def test_size_limited_output_is_rejected(
    source: Path, tmp_path: Path, monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(renderer, "_MAX_OUTPUT_BYTES", 1024)
    with pytest.raises(renderer.RenderError, match="output size limit"):
        await renderer.render(source, tmp_path / "clip.mp4", {"start": 0, "end": 2}, [])
    assert not list(tmp_path.iterdir())


@pytest.mark.parametrize("stop", ["cancel", "cancel_during_spawn", "timeout"])
async def test_interrupted_render_kills_ffmpeg_and_cleans_work_directory(
    source: Path, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, stop: str,
) -> None:
    spawned = asyncio.Event()
    allow_return = asyncio.Event()
    spawn = asyncio.create_subprocess_exec
    process = None

    async def slow_ffmpeg(*args, **kwargs):
        nonlocal process
        args = list(args)
        args.insert(args.index("-i"), "-re")
        process = await spawn(*args, **kwargs)
        spawned.set()
        if stop == "cancel_during_spawn":
            await allow_return.wait()
        return process

    monkeypatch.setattr(asyncio, "create_subprocess_exec", slow_ffmpeg)
    if stop == "timeout":
        monkeypatch.setattr(renderer, "_RENDER_TIMEOUT", 0.05)
    task = asyncio.create_task(renderer.render(source, tmp_path / "clip.mp4", {"start": 0, "end": 2}, []))
    await asyncio.wait_for(spawned.wait(), timeout=10)
    assert process.returncode is None
    if stop == "timeout":
        with pytest.raises(renderer.RenderError, match="timed out"):
            await asyncio.wait_for(task, timeout=10)
    else:
        if stop == "cancel":
            await asyncio.sleep(0.1)
        task.cancel()
        allow_return.set()
        with pytest.raises(asyncio.CancelledError):
            await asyncio.wait_for(task, timeout=10)
    assert process.returncode == -9
    assert not list(tmp_path.iterdir())
