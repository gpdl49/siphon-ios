"""Render a pretrimmed MP4 into a Siphon clip using local FFmpeg."""

from __future__ import annotations

import asyncio
import math
import textwrap
from collections import defaultdict
from contextlib import suppress
from pathlib import Path
from tempfile import TemporaryDirectory

_RENDER_TIMEOUT = 360
_MAX_OUTPUT_BYTES = 160 * 1024 * 1024
_THREADS = "2"
_FONT = "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"
_CROPS = {"original": None, "square": (1, 1), "portrait": (9, 16), "landscape": (16, 9)}
_POSITIONS = {
    "top": "min(w,h)*0.05",
    "center": "(h-text_h)/2",
    "bottom": "h-text_h-min(w,h)*0.05",
}


class RenderError(RuntimeError):
    """A rendering failure with a message safe to show the caller."""


def _caption_filters(
    work: Path, settings: dict, captions: list[dict], start: float, end: float
) -> list[str]:
    size = float(settings.get("size", 0.06))
    position = settings.get("position", "bottom")
    if not 0.03 <= size <= 0.12 or position not in _POSITIONS:
        raise RenderError("Invalid caption size or position.")
    color = "yellow" if settings.get("yellow", False) else "white"
    events: dict[float, list[tuple[int, str | None]]] = defaultdict(list)
    for index, cue in enumerate(captions):
        cue_start, cue_end = float(cue["start"]), float(cue["end"])
        text = cue["text"].replace("\x00", "\ufffd").strip()
        if text and math.isfinite(cue_start) and math.isfinite(cue_end):
            local_start = max(start, cue_start) - start
            local_end = min(end, cue_end) - start
            if local_start < local_end:
                events[local_start].append((index, text))
                events[local_end].append((index, None))

    active: dict[int, str] = {}
    previous = 0.0
    filters = []
    for boundary, changes in sorted(events.items()):
        if active:
            name = f"caption-{len(filters)}.txt"
            # Wrap before layout. Shrink a dense or overlapping block so it fits vertically.
            width = max(10, int(1.25 / size))
            lines = [part for i in sorted(active) for line in active[i].splitlines()
                     for part in textwrap.wrap(line, width=width, break_on_hyphens=False)]
            block_size = min(size, 0.30 / max(1, len(lines)))
            (work / name).write_text("\n".join(lines), encoding="utf-8")
            # The filter graph contains generated filenames and fixed options only.
            filters.append(
                f"drawtext=fontfile={_FONT}:textfile={name}:expansion=none:"
                f"fontsize='max(1,min(w,h)*{block_size:.9f})':fontcolor={color}:"
                f"x=(w-text_w)/2:y='{_POSITIONS[position]}':"
                f"box=1:boxcolor=black:boxborderw=4:fix_bounds=1:"
                f"enable='gte(t,{previous:.9f})*lt(t,{boundary:.9f})'"
            )
        for index, text in changes:
            if text is None:
                del active[index]
            else:
                active[index] = text
        previous = boundary
    return filters


def _video_filters(crop: str, gif: bool) -> list[str]:
    limit = 480 if gif else 1920
    # Fit square pixels to the source display aspect and cap the longest side.
    filters = [
        f"scale=w='max(2,2*trunc(min(min({limit},iw*sar),{limit}*dar)/2))':"
        f"h='max(2,2*trunc(min(min({limit},ih),{limit}/dar)/2))'",
        "setsar=1",
    ]
    ratio = _CROPS[crop]
    if ratio is not None:
        width, height = ratio
        factor = f"trunc(min(iw/{width},ih/{height})/2)"
        filters.append(
            f"crop=w='if(gte({factor},1),2*{width}*{factor},max(2,2*trunc(min(iw,ih*{width}/{height})/2)))':"
            f"h='if(gte({factor},1),2*{height}*{factor},max(2,2*trunc(min(ih,iw*{height}/{width})/2)))':exact=1"
        )
    if gif:
        filters.append("fps=15")
    return filters


async def _run_ffmpeg(args: list[str], work: Path) -> None:
    launch = asyncio.create_task(asyncio.create_subprocess_exec(
        "ffmpeg", *args, cwd=work, stdin=asyncio.subprocess.DEVNULL,
        stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL,
    ))
    try:
        process = await asyncio.shield(launch)
    except asyncio.CancelledError:
        # The process may already exist even though the spawn is still in flight.
        with suppress(OSError):
            process = await launch
            await _stop(process)
        raise
    except OSError:
        raise RenderError("FFmpeg is unavailable.") from None
    try:
        async with asyncio.timeout(_RENDER_TIMEOUT):
            if await process.wait() != 0:
                raise RenderError("FFmpeg could not render this clip.")
    except TimeoutError:
        raise RenderError("Clip rendering timed out.") from None
    finally:
        await _stop(process)


async def _stop(process: asyncio.subprocess.Process) -> None:
    if process.returncode is None:
        with suppress(ProcessLookupError):
            process.kill()
        await process.wait()


async def render(source: Path, output: Path, settings: dict, captions: list[dict]) -> None:
    """Render from local time zero, with caption cues on the full-source clock."""
    format_ = settings.get("format", "video")
    crop = settings.get("crop", "original")
    if format_ not in ("video", "silent", "gif", "audio") or crop not in _CROPS:
        raise RenderError("Invalid clip format or crop.")
    start, end = float(settings["start"]), float(settings["end"])
    duration = end - start
    if not math.isfinite(start) or start < 0 or not 0 < duration <= (30 if format_ == "gif" else 300):
        raise RenderError("Invalid clip duration.")

    source, output = source.absolute(), output.absolute()
    if source.resolve() == output.resolve():
        raise RenderError("Clip output must be separate from its source.")

    # Keep FFmpeg's partial file and temporary caption data private until success.
    with TemporaryDirectory(prefix=".render-", dir=output.parent) as directory:
        work = Path(directory)
        result = work / f"clip{output.suffix}"
        args = [
            "-hide_banner", "-nostdin", "-loglevel", "error", "-xerror",
            "-max_alloc", "134217728", "-filter_complex_threads", _THREADS,
            "-protocol_whitelist", "file", "-f", "mov", "-threads", _THREADS,
            "-max_pixels", "17700000", "-i", str(source),
            "-t", f"{duration:.6f}", "-map_metadata", "-1", "-map_chapters", "-1",
            "-abort_on", "empty_output_stream",
        ]
        if format_ == "audio":
            args += ["-map", "0:a:0", "-vn", "-f", "ipod"]
        else:
            filters = _video_filters(crop, format_ == "gif")
            filters.extend(_caption_filters(work, settings, captions, start, end))
            graph = "[0:V:0]" + ",".join(filters)
            if format_ == "gif":
                # Generate each frame's palette in step with encoding. A global
                # palette would buffer the full clip while sampling its frames.
                graph += (
                    ",split[frames][sample];[sample]palettegen=stats_mode=single[palette];"
                    "[frames][palette]paletteuse=new=1"
                )
            (work / "filters").write_text(graph + "[video]", encoding="utf-8")
            args += ["-/filter_complex", "filters", "-map", "[video]"]
            if format_ == "gif":
                args += ["-an", "-c:v", "gif", "-loop", "0", "-f", "gif"]
            else:
                args += [
                    "-c:v", "libx264", "-threads:v", _THREADS, "-preset", "veryfast",
                    "-crf", "22", "-maxrate", "8M", "-bufsize", "16M", "-pix_fmt", "yuv420p",
                    "-fpsmax", "60", "-f", "mp4",
                ]
                args += ["-map", "0:a:0?"] if format_ == "video" else ["-an"]
        if format_ in ("video", "audio"):
            args += ["-c:a", "aac", "-threads:a", _THREADS, "-ac", "2", "-b:a", "160k"]
        if format_ != "gif":
            args += ["-movflags", "+faststart"]
        await _run_ffmpeg([*args, "-fs", str(_MAX_OUTPUT_BYTES), result.name], work)
        if not result.is_file() or result.stat().st_size == 0:
            raise RenderError("FFmpeg did not produce a clip.")
        if result.stat().st_size >= _MAX_OUTPUT_BYTES:
            raise RenderError("The clip exceeded the output size limit.")
        result.replace(output)
