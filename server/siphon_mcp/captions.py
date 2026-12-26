"""Plain-text captions from WebVTT sidecars or local whisper.cpp."""

import asyncio
import json
import math
import os
import re
import wave
from contextlib import suppress
from html import unescape
from pathlib import Path
from tempfile import TemporaryDirectory

_VTT_TIMESTAMP = r"(?:[0-9]{2,}:)?[0-5][0-9]:[0-5][0-9]\.[0-9]{3}"
_VTT_TIMING = re.compile(
    rf"[ \t]*({_VTT_TIMESTAMP})[ \t]+-->[ \t]+({_VTT_TIMESTAMP})(?:[ \t]+.*)?"
)
_VTT_TAG = re.compile(
    rf"</?(?:b|i|u|c|v|lang|ruby|rt)(?=[.\s>])[^>]*>|<{_VTT_TIMESTAMP}>"
)
_VTT_RUBY = re.compile(r"<rt>[^<]*</rt>")
_VTT_ESCAPE = re.compile(r"&(amp|lt|gt|nbsp|lrm|rlm);")
_AUDIO_TIMEOUT = 30
_SPEECH_TIMEOUT = 240
_MAX_SECONDS = 300
_MODEL = "/usr/local/share/whisper/ggml-tiny.bin"


def _seconds(timestamp: str) -> float:
    *hours, minutes, seconds = timestamp.split(":")
    return float(hours[0] if hours else "0") * 3600 + int(minutes) * 60 + float(seconds)


def subtitles(text: str) -> list[dict]:
    """Read editable cues whose timestamps are in seconds on the source timeline."""
    normalized = text.removeprefix("\ufeff").replace("\r\n", "\n").replace("\r", "\n")
    header, *blocks = re.split(r"\n(?:[ \t]*\n)+", normalized)
    if not re.fullmatch(r"WEBVTT(?:[ \t].*)?", header.partition("\n")[0]):
        return []

    cues = []
    for block in blocks:
        first, _, rest = block.partition("\n")
        if re.fullmatch(r"NOTE(?:[ \t].*)?|STYLE[ \t]*|REGION[ \t]*", first):
            continue
        timing, _, payload = rest.partition("\n") if "-->" not in first else (first, "", rest)
        match = _VTT_TIMING.fullmatch(timing)
        if match is None:
            continue
        start, end = map(_seconds, match.groups())
        if not (start < end and math.isfinite(end)):
            continue
        plain = _VTT_TAG.sub("", _VTT_RUBY.sub("", payload))
        plain = _VTT_ESCAPE.sub(lambda escape: unescape(escape[0]), plain).strip()
        if plain:
            cues.append({"text": plain, "start": start, "end": end})
    return cues


async def _stop(spawn: asyncio.Task[asyncio.subprocess.Process]) -> None:
    try:
        process = await spawn
    except OSError:
        return
    if process.returncode is None:
        with suppress(ProcessLookupError):
            process.kill()
        await process.wait()


async def _run(*command: str, stage: str, timeout: float) -> None:
    # Keep the spawn task alive through cancellation so we can reap its child.
    spawn = asyncio.create_task(asyncio.create_subprocess_exec(
        *command,
        stdin=asyncio.subprocess.DEVNULL,
        stdout=asyncio.subprocess.DEVNULL,
        stderr=asyncio.subprocess.DEVNULL,
    ))
    try:
        async with asyncio.timeout(timeout):
            process = await asyncio.shield(spawn)
            code = await process.wait()
    except (TimeoutError, asyncio.CancelledError) as error:
        cleanup = asyncio.create_task(_stop(spawn))
        cancellation = error if isinstance(error, asyncio.CancelledError) else None
        while not cleanup.done():
            try:
                await asyncio.shield(cleanup)
            except asyncio.CancelledError as interrupted:
                cancellation = interrupted
        cleanup.result()
        if cancellation is not None:
            raise cancellation
        raise TimeoutError(f"{stage} timed out") from None
    except OSError as error:
        raise RuntimeError(f"Could not start {stage}") from error
    if code != 0:
        raise RuntimeError(f"{stage} failed (exit {code})")


def _speech_cues(output: Path, duration: float) -> list[dict]:
    try:
        segments = json.loads(output.read_text(encoding="utf-8"))["transcription"]
        if not isinstance(segments, list):
            raise ValueError("expected a transcription list")
        cues = []
        for segment in segments:
            offsets = segment["offsets"]
            start, end = offsets["from"], offsets["to"]
            if type(start) is not int or type(end) is not int:
                raise ValueError("expected integer millisecond offsets")
            text = segment["text"].strip()
            start_seconds = start / 1000
            end_seconds = min(end / 1000, duration)
            if text and 0 <= start_seconds < end_seconds:
                cues.append({"text": text, "start": start_seconds, "end": end_seconds})
        return cues
    except (OSError, ValueError, KeyError, TypeError, AttributeError, OverflowError) as error:
        raise RuntimeError("Whisper produced invalid transcription output") from error


async def transcribe(source: Path) -> list[dict]:
    """Transcribe the first audio track in a trimmed MP4, using clip-relative seconds."""
    with TemporaryDirectory(prefix="siphon-speech-") as directory:
        wav = str(Path(directory) / "audio.wav")
        output = Path(directory) / "transcription"
        await _run(
            "ffmpeg", "-nostdin", "-loglevel", "error", "-threads", "2", "-filter_threads", "1",
            "-protocol_whitelist", "file", "-f", "mov", "-i", str(source.resolve()),
            "-map", "0:a:0", "-af", "aresample=async=1:first_pts=0",
            "-t", str(_MAX_SECONDS), "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", wav,
            stage="Audio extraction", timeout=_AUDIO_TIMEOUT,
        )
        try:
            with wave.open(wav, "rb") as audio:
                duration = audio.getnframes() / audio.getframerate()
        except (OSError, EOFError, wave.Error) as error:
            raise RuntimeError("Audio extraction produced invalid WAV output") from error
        if duration == 0:
            return []
        await _run(
            "whisper-cli", "--no-gpu", "--threads", "2", "--language", "auto",
            "--model", os.environ.get("SIPHON_WHISPER_MODEL", _MODEL),
            "--file", wav, "--output-json", "--output-file", str(output),
            stage="Speech transcription", timeout=_SPEECH_TIMEOUT,
        )
        return _speech_cues(output.with_suffix(".json"), duration)
