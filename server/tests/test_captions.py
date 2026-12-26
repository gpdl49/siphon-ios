import asyncio
import json
from pathlib import Path
import sys
import wave

import pytest

from siphon_mcp import captions


def test_subtitles_keeps_source_times_and_plain_text():
    source = """WEBVTT Example
Kind: captions

opening
00:04.125 --> 00:06.500 align:start position:20%
<v Speaker><c.green><i>Go</i> &amp; see<00:05.000> &lt;there&gt; &amp;lt;</c></v>
<ruby>漢<rt>かん</rt></ruby>&nbsp;A&lrm;&rlm;

01:02:03.004 --> 01:02:05.000
Later
"""
    assert captions.subtitles("\ufeff" + source.replace("\n", "\r\n")) == [
        {"start": 4.125, "end": 6.5, "text": "Go & see <there> &lt;\n漢\u00a0A\u200e\u200f"},
        {"start": 3723.004, "end": 3725, "text": "Later"},
    ]


def test_subtitles_skips_invalid_and_noncue_blocks():
    source = """WEBVTT

NOTE comment
00:01.000 --> 00:02.000
Hidden

STYLE
::cue { color: yellow; }

REGION
id:example

00:04.000 --> 00:03.000
Reversed

00:04.000 --> 00:04.000
Zero duration

00:60.000 --> 01:01.000
Invalid seconds

00:03.00 --> 00:04.000
Invalid milliseconds

00:05.000 --> 00:06.000
<c></c>

00:07.000 --> 00:08.000
Visible
"""
    assert captions.subtitles(source.replace("\n", "\r")) == [
        {"start": 7.0, "end": 8.0, "text": "Visible"}
    ]
    assert captions.subtitles(source.removeprefix("WEBVTT")) == []


async def test_transcribe_uses_pcm_and_returns_clip_relative_cues(monkeypatch, tmp_path):
    source = tmp_path / "Clip [1].mp4"
    model = str(tmp_path / "ggml-tiny.bin")
    monkeypatch.setenv("SIPHON_WHISPER_MODEL", model)
    commands = []

    async def fake_run(*command, stage, timeout):
        assert timeout > 0
        commands.append(command)
        if command[0] == "ffmpeg":
            assert command[command.index("-i") + 1] == str(source)
            assert command[command.index("-ar") + 1] == "16000"
            assert command[command.index("-ac") + 1] == "1"
            assert command[command.index("-c:a") + 1] == "pcm_s16le"
            with wave.open(command[-1], "wb") as wav:
                wav.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
                wav.writeframes(b"\0\0" * 32000)
        else:
            assert command[0] == "whisper-cli"
            assert command[command.index("--model") + 1] == model
            assert command[command.index("--language") + 1] == "auto"
            assert Path(command[command.index("--file") + 1]).is_file()
            Path(command[-1]).with_suffix(".json").write_text(json.dumps({
                "transcription": [
                    {"offsets": {"from": 230, "to": 1720}, "text": " Bonjour ! "},
                    {"offsets": {"from": 1720, "to": 1800}, "text": " "},
                    {"offsets": {"from": 1900, "to": 1900}, "text": "Noise"},
                    {"offsets": {"from": 1900, "to": 2500}, "text": "Au revoir."},
                    {"offsets": {"from": 2500, "to": 3000}, "text": "Outside clip"},
                ],
            }), encoding="utf-8")

    monkeypatch.setattr(captions, "_run", fake_run)
    assert await captions.transcribe(source) == [
        {"start": 0.23, "end": 1.72, "text": "Bonjour !"},
        {"start": 1.9, "end": 2.0, "text": "Au revoir."},
    ]
    assert len(commands) == 2
    assert not Path(commands[0][-1]).parent.exists()


def test_speech_cues_reports_missing_and_malformed_output(tmp_path):
    output = tmp_path / "output.json"
    with pytest.raises(RuntimeError, match="invalid transcription"):
        captions._speech_cues(output, 2.0)
    output.write_text('{"transcription": {}}', encoding="utf-8")
    with pytest.raises(RuntimeError, match="invalid transcription"):
        captions._speech_cues(output, 2.0)


async def test_timeout_kills_and_reaps_subprocess(monkeypatch):
    spawn = asyncio.create_subprocess_exec
    processes = []

    async def record_process(*command, **kwargs):
        process = await spawn(*command, **kwargs)
        processes.append(process)
        return process

    monkeypatch.setattr(asyncio, "create_subprocess_exec", record_process)
    with pytest.raises(TimeoutError, match="Speech transcription timed out"):
        await captions._run(
            sys.executable, "-c", "import time; time.sleep(60)",
            stage="Speech transcription", timeout=0.1,
        )
    assert len(processes) == 1
    assert processes[0].returncode is not None


async def test_cancellation_during_spawn_kills_and_reaps_subprocess(monkeypatch):
    spawn = asyncio.create_subprocess_exec
    process_started = asyncio.Event()
    allow_spawn_to_return = asyncio.Event()
    processes = []

    async def delay_spawn_result(*command, **kwargs):
        process = await spawn(*command, **kwargs)
        processes.append(process)
        process_started.set()
        await allow_spawn_to_return.wait()
        return process

    monkeypatch.setattr(asyncio, "create_subprocess_exec", delay_spawn_result)
    task = asyncio.create_task(captions._run(
        sys.executable, "-c", "import time; time.sleep(60)",
        stage="Audio extraction", timeout=10,
    ))
    await asyncio.wait_for(process_started.wait(), timeout=5)
    task.cancel()
    await asyncio.sleep(0)
    task.cancel()
    allow_spawn_to_return.set()
    with pytest.raises(asyncio.CancelledError):
        await task
    assert processes[0].returncode is not None
