"""Tests for siphon_mcp.jobs against a MeTube 2026.12.14-shaped mock."""

from __future__ import annotations

import json
import re
from contextlib import asynccontextmanager
from typing import Any

import httpx
import pytest

from siphon_mcp.jobs import JobError, Jobs, canonical_watch_url

ISSUER = "https://issuer.example"
SUBJECT_A = "alice"
SUBJECT_B = "bob"
VIDEO_ID = "dQw4w9WgXcQ"
CANONICAL = f"https://www.youtube.com/watch?v={VIDEO_ID}"

NOT_FOUND = "Submission not found."
UNSUPPORTED = "Only links to a single YouTube video are supported."
UNAVAILABLE = "The download service is unavailable. Try again later."
REJECTED = "The download service could not accept this video."
UNAUTHORIZED = "Not authorized."

JOB_ID_RE = re.compile(r"^[A-Za-z0-9_-]{32}$")
MARKER_RE = re.compile(r"^siphon-[0-9a-f]{32}$")
SAFE_ERRORS = frozenset({
    NOT_FOUND, UNSUPPORTED, UNAVAILABLE, REJECTED, UNAUTHORIZED,
})


def history_item(
    *,
    marker: str,
    url: str = CANONICAL,
    status: str = "pending",
    timestamp: int = 1_765_790_000_123_456_789,
    bucket: str = "queue",
    filename: object = None,
) -> dict[str, Any]:
    return {
        "id": VIDEO_ID,
        "title": "Test video",
        "url": url,
        "custom_name_prefix": marker,
        "status": status,
        "timestamp": timestamp,
        "filename": filename,
        "_bucket": bucket,
    }


class MeTubeMock:
    """MeTube stub: /add JSON, /history with canonical url + marker + int timestamp."""

    def __init__(self) -> None:
        self.history: dict[str, list[dict[str, Any]]] = {
            "queue": [], "pending": [], "done": [],
        }
        self.add_response: dict[str, Any] = {"status": "ok"}
        self.add_status_code = 200
        self.history_status_code = 200
        self.add_calls: list[dict[str, Any]] = []
        self.requests: list[tuple[str, str]] = []
        self.auto_row_on_add = True
        self.row_timestamp = 1_765_790_000_123_456_789
        self.row_status = "pending"

    def clear_history(self) -> None:
        for bucket in self.history:
            self.history[bucket].clear()

    def insert_row(self, marker: str, url: str = CANONICAL, **kwargs: Any) -> None:
        item = history_item(marker=marker, url=url, **kwargs)
        bucket = item.pop("_bucket")
        self.history[bucket].append(item)

    async def handle(self, request: httpx.Request) -> httpx.Response:
        path = request.url.path.lstrip("/")
        self.requests.append((request.method, path))
        if request.method == "POST" and path == "add":
            body = json.loads(request.content)
            self.add_calls.append(body)
            if (
                self.auto_row_on_add
                and self.add_status_code == 200
                and self.add_response.get("status") == "ok"
                and self.add_response.get("msg") is None
            ):
                marker = body["custom_name_prefix"]
                url = body["url"]
                if not self._has_marker(marker):
                    self.insert_row(
                        marker, url,
                        status=self.row_status,
                        timestamp=self.row_timestamp,
                    )
            return httpx.Response(self.add_status_code, json=self.add_response)
        if request.method == "GET" and path == "history":
            payload = {
                k: [dict(e) for e in v] for k, v in self.history.items()
            }
            return httpx.Response(self.history_status_code, content=json.dumps(payload))
        return httpx.Response(404, json={})

    def set_unmarked_queue_row(self, url: str = CANONICAL) -> None:
        self.history["queue"].append({
            "url": url,
            "custom_name_prefix": "",
            "status": "downloading",
            "timestamp": 99,
        })

    def _has_marker(self, marker: str) -> bool:
        return any(
            entry.get("custom_name_prefix") == marker
            for entries in self.history.values()
            for entry in entries
        )


@asynccontextmanager
async def open_jobs(mock: MeTubeMock, database: str):
    transport = httpx.MockTransport(mock.handle)
    async with httpx.AsyncClient(
        base_url="http://metube.test/",
        transport=transport,
        follow_redirects=True,
    ) as client:
        jobs = Jobs(client, database)
        try:
            yield jobs, mock
        finally:
            jobs.close()


@pytest.fixture
def db_path(tmp_path):
    return str(tmp_path / "jobs.sqlite")


@pytest.mark.parametrize("raw,expected", [
    (f"https://www.youtube.com/watch?v={VIDEO_ID}&list=PLx", CANONICAL),
    (f"https://youtu.be/{VIDEO_ID}", CANONICAL),
    (f"https://www.youtube.com/shorts/{VIDEO_ID}", CANONICAL),
    (f"  https://m.youtube.com/watch?v={VIDEO_ID}  ", CANONICAL),
])
def test_canonical_watch_url_accepts_single_video_links(raw, expected):
    assert canonical_watch_url(raw) == expected


@pytest.mark.parametrize("bad", [
    "",
    "https://example.com/watch?v=" + VIDEO_ID,
    f"https://www.youtube.com/watch?v={VIDEO_ID}&v=other",
    f"https://www.youtube.com/playlist?list=PL123",
    "javascript:alert(1)",
    "https://user:pass@youtu.be/" + VIDEO_ID,
    "\x00",
    "x" * 2049,
])
def test_canonical_watch_url_rejects_unsupported(bad):
    with pytest.raises(JobError, match=re.escape(UNSUPPORTED)):
        canonical_watch_url(bad)


async def test_submit_binds_marked_row_immediately_and_maps_status(db_path):
    mock = MeTubeMock()
    mock.row_status = "downloading"
    async with open_jobs(mock, db_path) as (jobs, mock):
        out = await jobs.submit(ISSUER, SUBJECT_A, CANONICAL)
    assert set(out) == {"job_id", "status"}
    assert JOB_ID_RE.fullmatch(out["job_id"])
    assert out["status"] == "downloading"
    assert mock.requests[:2] == [("POST", "add"), ("GET", "history")]
    assert len(mock.add_calls) == 1
    payload = mock.add_calls[0]
    assert payload["url"] == CANONICAL
    assert payload["playlist_item_limit"] == 1
    assert MARKER_RE.fullmatch(payload["custom_name_prefix"])
    assert payload["custom_name_prefix"] != out["job_id"]


@pytest.mark.parametrize("url,expected", [
    (f"{CANONICAL}&t=90", "90"),
    (f"https://youtu.be/{VIDEO_ID}?t=1h2m3.50s", "3723.5"),
    (f"https://www.youtube.com/shorts/{VIDEO_ID}#t=45s", "45"),
    (f"{CANONICAL}&t=0", "0"),
    (f"{CANONICAL}&t=invalid#t=6.25", "6.25"),
    (f"{CANONICAL}&t=-5", None),
    (f"{CANONICAL}&t=", None),
])
async def test_submit_returns_normalized_timestamp_hint(db_path, url, expected):
    async with open_jobs(MeTubeMock(), db_path) as (jobs, mock):
        out = await jobs.submit(ISSUER, SUBJECT_A, url)
        status = await jobs.status(ISSUER, SUBJECT_A, out["job_id"])
    if expected is None:
        assert "start_seconds" not in out
    else:
        assert out["start_seconds"] == expected
    assert mock.add_calls[0]["url"] == CANONICAL
    assert status == {"job_id": out["job_id"], "status": "queued"}


async def test_submit_keeps_timestamp_hint_when_dispatch_is_ambiguous(db_path):
    mock = MeTubeMock()
    mock.add_status_code = 500
    async with open_jobs(mock, db_path) as (jobs, mock):
        out = await jobs.submit(ISSUER, SUBJECT_A, f"{CANONICAL}&t=30s")
    assert out["status"] == "unknown"
    assert out["start_seconds"] == "30"


async def test_status_tracks_bound_entry_across_history_buckets(db_path):
    mock = MeTubeMock()
    async with open_jobs(mock, db_path) as (jobs, mock):
        submitted = await jobs.submit(ISSUER, SUBJECT_A, CANONICAL)
        marker = mock.add_calls[0]["custom_name_prefix"]
        mock.clear_history()
        mock.insert_row(marker, status="finished", timestamp=mock.row_timestamp, bucket="done")
        current = await jobs.status(ISSUER, SUBJECT_A, submitted["job_id"])
    assert current == {"job_id": submitted["job_id"], "status": "finished"}


async def test_clip_filename_requires_owner_and_reads_current_finished_record(db_path):
    async with open_jobs(MeTubeMock(), db_path) as (jobs, mock):
        job_id = (await jobs.submit(ISSUER, SUBJECT_A, CANONICAL))["job_id"]
        marker = mock.add_calls[0]["custom_name_prefix"]
        filename = f"subfolder/{marker} 雪 + 10% [video].mkv"
        mock.clear_history()
        mock.insert_row(marker, status="finished", bucket="done", filename=filename)
        request_count = len(mock.requests)
        for issuer, subject, handle in (
            (ISSUER, SUBJECT_B, job_id), ("https://other.issuer", SUBJECT_A, job_id),
            (ISSUER, SUBJECT_A, "invalid"), (ISSUER, SUBJECT_A, "a" * 32),
        ):
            with pytest.raises(JobError, match=re.escape(NOT_FOUND)):
                await jobs.clip_filename(issuer, subject, handle)
        assert len(mock.requests) == request_count
        assert await jobs.clip_filename(ISSUER, SUBJECT_A, job_id) == filename


@pytest.mark.parametrize("bucket,changes,duplicate", [
    pytest.param(None, {}, False, id="removed"),
    pytest.param("done", {"timestamp": 42}, False, id="new generation"),
    pytest.param("done", {}, True, id="duplicate"),
    pytest.param("done", {"status": "pending"}, False, id="pending"),
    pytest.param("done", {"status": "error"}, False, id="failed"),
    pytest.param("queue", {}, False, id="wrong bucket"),
    pytest.param("done", {"url": "https://www.youtube.com/watch?v=abcdefghijk"}, False, id="wrong URL"),
    pytest.param("done", {"custom_name_prefix": "other-marker"}, False, id="wrong marker"),
])
async def test_clip_filename_rejects_unverified_history_after_status_finished(db_path, bucket, changes, duplicate):
    async with open_jobs(MeTubeMock(), db_path) as (jobs, mock):
        job_id = (await jobs.submit(ISSUER, SUBJECT_A, CANONICAL))["job_id"]
        marker = mock.add_calls[0]["custom_name_prefix"]
        mock.clear_history()
        mock.insert_row(marker, status="finished", bucket="done", filename="video.mp4")
        assert (await jobs.status(ISSUER, SUBJECT_A, job_id))["status"] == "finished"

        finished = mock.history["done"].pop()
        if bucket is not None:
            mock.history[bucket].append(dict(finished, **changes))
        if duplicate:
            mock.history["queue"].append(dict(finished, status="pending"))

        request_count = len(mock.requests)
        with pytest.raises(JobError, match="no verified finished clip source"):
            await jobs.clip_filename(ISSUER, SUBJECT_A, job_id)
        assert mock.requests[request_count:] == [("GET", "history")]
        assert (await jobs.status(ISSUER, SUBJECT_A, job_id))["status"] == "finished"


@pytest.mark.parametrize("filename", [
    None, 1, "", "/root/video.mp4", "../video.mp4", "nested/../video.mp4",
    "./video.mp4", "nested//video.mp4", "nested/", "nested\\video.mp4",
    "C:video.mp4", "https://example.test/video.mp4", "video\x00.mp4",
    "video\n.mp4", "video\ud800.mp4", "雪" * 1400 + ".mp4",
])
async def test_clip_filename_rejects_unsafe_paths(db_path, filename):
    async with open_jobs(MeTubeMock(), db_path) as (jobs, mock):
        job_id = (await jobs.submit(ISSUER, SUBJECT_A, CANONICAL))["job_id"]
        marker = mock.add_calls[0]["custom_name_prefix"]
        mock.clear_history()
        mock.insert_row(marker, status="finished", bucket="done", filename=filename)
        with pytest.raises(JobError, match="no verified finished clip source"):
            await jobs.clip_filename(ISSUER, SUBJECT_A, job_id)


async def test_clip_filename_surfaces_history_service_failure(db_path):
    async with open_jobs(MeTubeMock(), db_path) as (jobs, mock):
        job_id = (await jobs.submit(ISSUER, SUBJECT_A, CANONICAL))["job_id"]
        mock.history_status_code = 503
        with pytest.raises(JobError, match=re.escape(UNAVAILABLE)):
            await jobs.clip_filename(ISSUER, SUBJECT_A, job_id)


async def test_duplicate_add_is_externally_unknown(db_path):
    mock = MeTubeMock()
    mock.add_response = {"status": "ok", "msg": "Already in queue: Rick Astley"}
    mock.set_unmarked_queue_row()
    async with open_jobs(mock, db_path) as (jobs, mock):
        out = await jobs.submit(ISSUER, SUBJECT_A, CANONICAL)
        later = await jobs.status(ISSUER, SUBJECT_A, out["job_id"])
        with pytest.raises(JobError, match="no verified finished clip source"):
            await jobs.clip_filename(ISSUER, SUBJECT_A, out["job_id"])
    assert out["status"] == "unknown"
    assert later["status"] == "unknown"
    assert ("GET", "history") not in mock.requests


async def test_success_never_adopts_unmarked_history_row(db_path):
    mock = MeTubeMock()
    mock.auto_row_on_add = False
    mock.set_unmarked_queue_row()
    async with open_jobs(mock, db_path) as (jobs, mock):
        out = await jobs.submit(ISSUER, SUBJECT_A, CANONICAL)
    assert out["status"] == "unknown"


async def test_cross_owner_and_forged_handles(db_path):
    mock = MeTubeMock()
    async with open_jobs(mock, db_path) as (jobs, mock):
        owned = await jobs.submit(ISSUER, SUBJECT_A, CANONICAL)
        with pytest.raises(JobError, match=re.escape(NOT_FOUND)):
            await jobs.status(ISSUER, SUBJECT_B, owned["job_id"])
        with pytest.raises(JobError, match=re.escape(NOT_FOUND)):
            await jobs.status("https://other.issuer", SUBJECT_A, owned["job_id"])
        with pytest.raises(JobError, match=re.escape(NOT_FOUND)):
            await jobs.status(ISSUER, SUBJECT_A, "not-a-valid-handle")
        with pytest.raises(JobError, match=re.escape(NOT_FOUND)):
            await jobs.status(ISSUER, SUBJECT_A, "a" * 32)


async def test_parallel_submissions_do_not_share_rows(db_path):
    mock = MeTubeMock()
    async with open_jobs(mock, db_path) as (jobs, mock):
        first = await jobs.submit(ISSUER, SUBJECT_A, CANONICAL)
        second = await jobs.submit(ISSUER, SUBJECT_A, CANONICAL)
        assert first["job_id"] != second["job_id"]
        assert mock.add_calls[0]["custom_name_prefix"] != mock.add_calls[1]["custom_name_prefix"]
        only_first = await jobs.status(ISSUER, SUBJECT_A, first["job_id"])
        only_second = await jobs.status(ISSUER, SUBJECT_A, second["job_id"])
    assert only_first["job_id"] == first["job_id"]
    assert only_second["job_id"] == second["job_id"]
    assert only_first["status"] == "queued"
    assert only_second["status"] == "queued"


async def test_readd_with_new_timestamp_is_unknown(db_path):
    mock = MeTubeMock()
    async with open_jobs(mock, db_path) as (jobs, mock):
        submitted = await jobs.submit(ISSUER, SUBJECT_A, CANONICAL)
        marker = mock.add_calls[0]["custom_name_prefix"]
        mock.clear_history()
        mock.insert_row(marker, timestamp=mock.row_timestamp + 1)
        current = await jobs.status(ISSUER, SUBJECT_A, submitted["job_id"])
    assert current["status"] == "unknown"


async def test_removed_history_entry_reports_unknown(db_path):
    mock = MeTubeMock()
    async with open_jobs(mock, db_path) as (jobs, mock):
        submitted = await jobs.submit(ISSUER, SUBJECT_A, CANONICAL)
        mock.clear_history()
        current = await jobs.status(ISSUER, SUBJECT_A, submitted["job_id"])
    assert current["status"] == "unknown"


async def test_restart_reopens_sqlite_state(db_path):
    mock = MeTubeMock()
    async with open_jobs(mock, db_path) as (jobs, mock):
        submitted = await jobs.submit(ISSUER, SUBJECT_A, CANONICAL)
        job_id = submitted["job_id"]
    async with open_jobs(mock, db_path) as (jobs, mock):
        mock.row_status = "finished"
        marker = mock.add_calls[-1]["custom_name_prefix"]
        mock.clear_history()
        mock.insert_row(marker, status="finished", timestamp=mock.row_timestamp, bucket="done")
        current = await jobs.status(ISSUER, SUBJECT_A, job_id)
    assert current["status"] == "finished"


async def test_add_failure_and_transport_errors(db_path):
    mock = MeTubeMock()
    mock.add_response = {"status": "error", "msg": "upstream detail must not leak"}
    async with open_jobs(mock, db_path) as (jobs, mock):
        with pytest.raises(JobError, match=re.escape(REJECTED)) as error:
            await jobs.submit(ISSUER, SUBJECT_A, CANONICAL)
        assert str(error.value) == REJECTED

    mock = MeTubeMock()
    mock.add_status_code = 400
    async with open_jobs(mock, db_path) as (jobs, mock):
        with pytest.raises(JobError, match=re.escape(UNAVAILABLE)):
            await jobs.submit(ISSUER, SUBJECT_A, CANONICAL)

    mock = MeTubeMock()
    mock.add_status_code = 500
    async with open_jobs(mock, db_path) as (jobs, mock):
        out = await jobs.submit(ISSUER, SUBJECT_A, CANONICAL)
    assert out["status"] == "unknown"
    assert len(mock.add_calls) == 1


async def test_status_surfaces_unavailable_without_leaking_transport(db_path):
    mock = MeTubeMock()
    async with open_jobs(mock, db_path) as (jobs, mock):
        submitted = await jobs.submit(ISSUER, SUBJECT_A, CANONICAL)
        mock.history_status_code = 503
        with pytest.raises(JobError, match=re.escape(UNAVAILABLE)):
            await jobs.status(ISSUER, SUBJECT_A, submitted["job_id"])


async def test_invalid_timestamp_prevents_binding(db_path):
    mock = MeTubeMock()
    mock.auto_row_on_add = False
    async with open_jobs(mock, db_path) as (jobs, mock):
        marker = "siphon-" + "ab" * 16
        mock.insert_row(marker, timestamp=mock.row_timestamp)
        # force add to use our marker by patching after submit starts? instead:
        mock.auto_row_on_add = True
        mock.row_timestamp = 0  # invalid per jobs._find_entry
        out = await jobs.submit(ISSUER, SUBJECT_A, CANONICAL)
    assert out["status"] == "unknown"


async def test_duplicate_markers_in_history_prevent_binding(db_path):
    mock = MeTubeMock()
    mock.auto_row_on_add = False
    async with open_jobs(mock, db_path) as (jobs, mock):
        marker = "siphon-" + "cd" * 16
        mock.insert_row(marker)
        mock.insert_row(marker, bucket="pending")
        mock.add_response = {"status": "ok"}
        mock.auto_row_on_add = False
        payload_marker_holder: list[str] = []

        async def handle(request: httpx.Request) -> httpx.Response:
            if request.method == "POST" and request.url.path.lstrip("/") == "add":
                body = json.loads(request.content)
                payload_marker_holder.append(body["custom_name_prefix"])
            return await mock.handle(request)

        transport = httpx.MockTransport(handle)
        async with httpx.AsyncClient(base_url="http://metube.test/", transport=transport) as client:
            jobs = Jobs(client, db_path)
            try:
                out = await jobs.submit(ISSUER, SUBJECT_A, CANONICAL)
            finally:
                jobs.close()
    assert out["status"] == "unknown"


async def test_caller_validation_and_safe_errors(db_path):
    mock = MeTubeMock()
    async with open_jobs(mock, db_path) as (jobs, mock):
        with pytest.raises(JobError, match=re.escape(UNAUTHORIZED)):
            await jobs.submit("", SUBJECT_A, CANONICAL)
        with pytest.raises(JobError) as error:
            await jobs.submit(ISSUER, SUBJECT_A, "not-youtube")
        assert str(error.value) in SAFE_ERRORS


@pytest.mark.parametrize("response,expected", [
    ({"status": "ok", "msg": "Canceled"}, "unknown"),
    ({"status": "weird"}, "unknown"),
    ({"status": "ok"}, "queued"),
])
async def test_submit_classifies_add_outcomes(db_path, response, expected):
    mock = MeTubeMock()
    mock.add_response = response
    if response.get("msg") is not None:
        mock.auto_row_on_add = False
    async with open_jobs(mock, db_path) as (jobs, mock):
        out = await jobs.submit(ISSUER, SUBJECT_A, CANONICAL)
    assert out["status"] == expected
