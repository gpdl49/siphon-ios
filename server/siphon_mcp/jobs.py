"""Siphon jobs: submit single YouTube videos to MeTube and report their status.

Written against MeTube tag 2026.12.14 (commit 209badf54d2837df6ed31775b9e68efca5c57ca6):

* ``POST add`` (app/main.py) answers ``{"status": "ok"}`` without an ID. A URL
  that is already queued or pending answers ``ok`` with ``msg`` "Already in
  queue: <title>" and creates nothing. A failed add answers ``status: error``.
* ``GET history`` (app/main.py) lists ``queue``, ``pending`` and ``done`` as
  ``DownloadInfo.to_public_dict()``. Each entry carries ``url`` (the extracted
  ``webpage_url``, or the submitted URL for a failed add), ``custom_name_prefix``,
  ``status`` and ``timestamp`` (``time.time_ns()`` at construction) (app/ytdl.py).

Upstream does not say which entry a submission created, so every submission
gets a fresh random ``custom_name_prefix`` marker, which upstream persists and
serializes. Right after a plain ``ok`` from ``add``, submit reads ``history``
and binds the job to the single entry whose ``url`` is exactly the canonical
watch URL and whose prefix is exactly the marker, recording that entry's
timestamp. Status only ever reports that exact (url, marker, timestamp) entry.
Duplicate, ambiguous, failed and unbindable submissions are permanently
``unknown`` (or ``failed`` when nothing was queued) and never adopt a later
entry. Duplicates read as ``unknown``. Submission returns an opaque handle, an
allowlisted status, and a start-time hint when the original URL supplies one.
Clip rendering looks up the bound entry again and uses its finished filename.
MeTube also uses the prefix in the downloaded file's name.
"""

from __future__ import annotations

import asyncio
import json
import re
import secrets
import sqlite3
import time
from typing import Any, NamedTuple
from unicodedata import category
from urllib.parse import parse_qs, parse_qsl, urlsplit

import httpx

__all__ = ["JobError", "Jobs", "canonical_watch_url"]

_VIDEO_ID = re.compile(r"[A-Za-z0-9_-]{11}")
_JOB_ID = re.compile(r"[A-Za-z0-9_-]{32}")
_YOUTUBE_TIME = re.compile(
    r"([0-9]+(?:\.[0-9]+)?)|(?:([0-9]+)h)?(?:([0-9]+)m)?(?:([0-9]+(?:\.[0-9]+)?)s)?",
    re.IGNORECASE,
)
_PATH_SCHEME = re.compile(r"[A-Za-z][A-Za-z0-9+.-]*:")
_WATCH_HOSTS = frozenset({"youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com"})
_SHORTS_HOSTS = frozenset({"youtube.com", "www.youtube.com", "m.youtube.com"})
_SHARE_HOSTS = frozenset({"youtu.be"})
_MAX_URL_LENGTH = 2048
_MAX_ADD_RESPONSE = 64 * 1024
_MAX_HISTORY_RESPONSE = 32 * 1024 * 1024

# Upstream DownloadInfo.status -> the only statuses Siphon publishes.
_STATUS_MAP = {
    "pending": "queued",
    "queued": "queued",
    "scheduled": "queued",
    "preparing": "downloading",
    "downloading": "downloading",
    "postprocessing": "downloading",
    "finished": "finished",
    "error": "failed",
}
_TERMINAL = frozenset({"finished", "failed"})
_DUPLICATE_PREFIX = "Already in queue: "

_NOT_FOUND = "Submission not found."
_UNSUPPORTED_URL = "Only links to a single YouTube video are supported."
_UNAVAILABLE = "The download service is unavailable. Try again later."
_REJECTED = "The download service could not accept this video."
_UNAUTHORIZED = "Not authorized."
_CLIP_SOURCE_UNAVAILABLE = "This submission has no verified finished clip source."


class JobError(Exception):
    """A failure whose message is safe to show the caller as is."""


class _Ambiguous(Exception):
    """The request may have reached MeTube; its outcome is unknown."""


class _NotSent(Exception):
    """The request definitely did not reach MeTube, or MeTube refused it."""


class _HistoryEntry(NamedTuple):
    status: str | None
    timestamp: int
    bucket: str
    filename: object


def canonical_watch_url(url: str) -> str:
    """The canonical HTTPS watch URL for one YouTube video, or JobError.

    Accepts watch, Shorts and youtu.be share links. Playlist, timestamp and
    other parameters are dropped, never forwarded.
    """
    if not isinstance(url, str):
        raise JobError(_UNSUPPORTED_URL)
    url = url.strip()
    if not url or len(url) > _MAX_URL_LENGTH or any(ord(c) <= 32 or ord(c) >= 127 for c in url):
        raise JobError(_UNSUPPORTED_URL)
    try:
        parts = urlsplit(url)
        port = parts.port
    except ValueError:
        raise JobError(_UNSUPPORTED_URL) from None
    if (
        parts.scheme.lower() not in ("http", "https")
        or parts.username is not None
        or parts.password is not None
        or port not in (None, 80, 443)
        or not parts.hostname
    ):
        raise JobError(_UNSUPPORTED_URL)
    host = parts.hostname.lower()
    path = parts.path

    video_id = None
    if host in _WATCH_HOSTS and path in ("/watch", "/watch/"):
        try:
            values = parse_qs(parts.query, keep_blank_values=True, strict_parsing=False).get("v", [])
        except ValueError:
            values = []
        if len(values) == 1:
            video_id = values[0]
    elif host in _SHORTS_HOSTS and path.startswith("/shorts/"):
        video_id = path[len("/shorts/"):].removesuffix("/")
    elif host in _SHARE_HOSTS:
        video_id = path[1:].removesuffix("/")
    if video_id is None or not _VIDEO_ID.fullmatch(video_id):
        raise JobError(_UNSUPPORTED_URL)
    return f"https://www.youtube.com/watch?v={video_id}"


def _start_seconds(url: str) -> str | None:
    parts = urlsplit(url.strip())
    for component in (parts.query, parts.fragment):
        for key, value in parse_qsl(component):
            if key.lower() != "t" or not value:
                continue
            match = _YOUTUBE_TIME.fullmatch(value)
            if match is not None:
                plain, hours, minutes, seconds = match.groups()
                whole, _, fraction = (plain or seconds or "0").partition(".")
                total = int(hours or 0) * 3600 + int(minutes or 0) * 60 + int(whole)
                fraction = fraction.rstrip("0")
                return f"{total}.{fraction}" if fraction else str(total)
    return None


class Jobs:
    """Job storage and MeTube dispatch.

    *metube* must be a dedicated client whose ``base_url`` is the MeTube root
    (including any URL prefix), e.g. ``http://127.0.0.1:8081/``. Requests never
    follow redirects, whatever the client's default.
    """

    def __init__(self, metube: httpx.AsyncClient, database: str):
        base = metube.base_url
        if base.scheme not in ("http", "https") or not base.host:
            raise ValueError("MeTube client needs an absolute http(s) base_url")
        self._metube = metube
        # Short synchronous statements on the event loop: nothing can cancel a
        # call half-way, and the busy timeout bounds any wait on another writer.
        self._db = sqlite3.connect(database, timeout=2.0, isolation_level=None)
        self._db.execute("PRAGMA journal_mode=WAL")
        self._db.execute("PRAGMA synchronous=FULL")
        self._db.execute(
            """
            CREATE TABLE IF NOT EXISTS jobs (
                job_id TEXT PRIMARY KEY,
                issuer TEXT NOT NULL,
                subject TEXT NOT NULL,
                url TEXT NOT NULL,
                marker TEXT NOT NULL UNIQUE,
                state TEXT NOT NULL CHECK (state IN
                    ('dispatching', 'bound', 'duplicate', 'unknown', 'failed')),
                upstream_timestamp INTEGER,
                last_status TEXT,
                created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL
            )
            """
        )

    def close(self) -> None:
        self._db.close()

    async def metube_reachable(self) -> bool:
        """Check the private endpoint without reading the shared queue."""
        try:
            async with asyncio.timeout(2):
                version = await self._request("GET", "version", 4096)
        except (_NotSent, _Ambiguous, TimeoutError):
            return False
        return (
            isinstance(version, dict)
            and isinstance(version.get("version"), str)
            and isinstance(version.get("yt-dlp"), str)
        )

    def _sql(self, sql: str, params: tuple[Any, ...]) -> tuple[Any, ...] | None:
        try:
            return self._db.execute(sql, params).fetchone()
        except sqlite3.Error:
            raise JobError("Submission storage is unavailable.") from None

    def _settle(self, job_id: str, state: str, timestamp: int | None = None,
                status: str | None = None) -> None:
        self._sql(
            "UPDATE jobs SET state = ?, upstream_timestamp = ?, last_status = ?, updated_at = ?"
            " WHERE job_id = ? AND state = 'dispatching'",
            (state, timestamp, status, time.time_ns(), job_id),
        )

    async def _request(self, method: str, path: str, limit: int, **kwargs: Any) -> Any:
        """Send one request without redirects; return its JSON body.

        Raises _NotSent when MeTube cannot have acted on it and _Ambiguous
        when it might have.
        """
        try:
            async with self._metube.stream(method, path, follow_redirects=False, **kwargs) as response:
                if response.status_code >= 500:
                    raise _Ambiguous
                if response.status_code != 200:
                    # 3xx (not followed), 4xx: refused before MeTube queued anything.
                    raise _NotSent
                body = bytearray()
                async for chunk in response.aiter_bytes():
                    body += chunk
                    if len(body) > limit:
                        raise _Ambiguous
        except (httpx.ConnectError, httpx.ConnectTimeout, httpx.UnsupportedProtocol):
            raise _NotSent from None
        except httpx.HTTPError:
            raise _Ambiguous from None
        try:
            return json.loads(body)
        except (ValueError, RecursionError):
            raise _Ambiguous from None

    async def submit(self, issuer: str, subject: str, url: str) -> dict[str, str]:
        _check_caller(issuer, subject)
        canonical = canonical_watch_url(url)
        job_id = secrets.token_urlsafe(24)
        submission = {"job_id": job_id, "status": "unknown"}
        start_seconds = _start_seconds(url)
        if start_seconds is not None:
            submission["start_seconds"] = start_seconds
        marker = "siphon-" + secrets.token_hex(16)
        now = time.time_ns()
        # Persisted before dispatch: a crash or cancellation leaves an 'unknown' handle.
        self._sql(
            "INSERT INTO jobs (job_id, issuer, subject, url, marker, state, created_at, updated_at)"
            " VALUES (?, ?, ?, ?, ?, 'dispatching', ?, ?)",
            (job_id, issuer, subject, canonical, marker, now, now),
        )
        payload = {
            "url": canonical,
            "download_type": "video",
            "codec": "auto",
            "format": "any",
            "quality": "best",
            "custom_name_prefix": marker,
            "auto_start": True,
            "playlist_item_limit": 1,
            "split_by_chapters": False,
            "sponsorblock": False,
        }
        # Sent exactly once: a retry could queue the video twice.
        try:
            result = await self._request("POST", "add", _MAX_ADD_RESPONSE, json=payload)
        except _NotSent:
            self._settle(job_id, "failed")
            raise JobError(_UNAVAILABLE) from None
        except _Ambiguous:
            self._settle(job_id, "unknown")
            return submission

        outcome = _classify_add(result)
        if outcome == "failed":
            self._settle(job_id, "failed")
            raise JobError(_REJECTED)
        if outcome != "accepted":
            self._settle(job_id, outcome)
            return submission

        # Bind now, or never: a later sighting of the marker is not adopted.
        try:
            entry = _find_entry(
                await self._request("GET", "history", _MAX_HISTORY_RESPONSE), canonical, marker
            )
        except (_NotSent, _Ambiguous):
            entry = None
        if entry is None:
            self._settle(job_id, "unknown")
            return submission
        published = _STATUS_MAP.get(entry.status, "unknown")
        self._settle(job_id, "bound", entry.timestamp, published)
        submission["status"] = published
        return submission

    def _owned_job(self, issuer: str, subject: str, job_id: str) -> tuple[Any, ...]:
        # Every miss (bad handle, unknown handle, someone else's) reads the same.
        if (
            not isinstance(issuer, str) or not issuer
            or not isinstance(subject, str) or not subject
            or not isinstance(job_id, str) or not _JOB_ID.fullmatch(job_id)
        ):
            raise JobError(_NOT_FOUND)
        row = self._sql(
            "SELECT url, marker, state, upstream_timestamp, last_status FROM jobs"
            " WHERE job_id = ? AND issuer = ? AND subject = ?",
            (job_id, issuer, subject),
        )
        if row is None:
            raise JobError(_NOT_FOUND)
        return row

    async def _current_entry(self, url: str, marker: str) -> _HistoryEntry | None:
        try:
            history = await self._request("GET", "history", _MAX_HISTORY_RESPONSE)
        except (_NotSent, _Ambiguous):
            raise JobError(_UNAVAILABLE) from None
        return _find_entry(history, url, marker)

    async def status(self, issuer: str, subject: str, job_id: str) -> dict[str, str]:
        url, marker, state, bound_timestamp, last_status = self._owned_job(issuer, subject, job_id)

        if state == "failed":
            return {"job_id": job_id, "status": "failed"}
        if state != "bound":
            return {"job_id": job_id, "status": "unknown"}
        if last_status in _TERMINAL:
            return {"job_id": job_id, "status": last_status}

        entry = await self._current_entry(url, marker)
        if entry is None or entry.timestamp != bound_timestamp:
            # Gone (canceled, cleared) or a different generation (e.g. a UI retry).
            return {"job_id": job_id, "status": "unknown"}

        published = _STATUS_MAP.get(entry.status, "unknown")
        # Never move a terminal status back, even if a concurrent call got there first.
        self._sql(
            "UPDATE jobs SET last_status = ?, updated_at = ? WHERE job_id = ?"
            " AND (last_status IS NULL OR last_status NOT IN ('finished', 'failed'))",
            (published, time.time_ns(), job_id),
        )
        stored = self._sql("SELECT last_status FROM jobs WHERE job_id = ?", (job_id,))
        return {"job_id": job_id, "status": stored[0] if stored else "unknown"}

    async def clip_filename(self, issuer: str, subject: str, job_id: str) -> str:
        """Return the literal relative filename from the current finished entry."""
        url, marker, state, bound_timestamp, _ = self._owned_job(issuer, subject, job_id)
        if state != "bound":
            raise JobError(_CLIP_SOURCE_UNAVAILABLE)

        entry = await self._current_entry(url, marker)
        if (
            entry is None or entry.timestamp != bound_timestamp
            or entry.bucket != "done" or entry.status != "finished"
            or not isinstance(entry.filename, str)
            or not _safe_clip_filename(entry.filename)
        ):
            raise JobError(_CLIP_SOURCE_UNAVAILABLE)
        return entry.filename


def _safe_clip_filename(filename: str) -> bool:
    return (
        not _PATH_SCHEME.match(filename)
        and "\\" not in filename
        and all(part not in ("", ".", "..") for part in filename.split("/"))
        and not any(category(char) in ("Cc", "Cs") for char in filename)
        and len(filename.encode("utf-8")) <= 4096
    )


def _check_caller(issuer: Any, subject: Any) -> None:
    if not isinstance(issuer, str) or not issuer or not isinstance(subject, str) or not subject:
        raise JobError(_UNAUTHORIZED)


def _classify_add(result: Any) -> str:
    """The job state for a 200 response from POST add."""
    if not isinstance(result, dict):
        return "unknown"
    status = result.get("status")
    msg = result.get("msg")
    if status == "error":
        return "failed"
    if status != "ok":
        return "unknown"
    if msg is None:
        return "accepted"
    if isinstance(msg, str) and msg.startswith(_DUPLICATE_PREFIX):
        return "duplicate"
    # Any other ok message (e.g. a canceled add) did not clearly create the entry.
    return "unknown"


def _find_entry(history: Any, url: str, marker: str) -> _HistoryEntry | None:
    """The one entry matching url and marker exactly.

    None when there is no match, more than one, or the match is malformed.
    """
    if not isinstance(history, dict):
        return None
    matches = []
    for bucket in ("queue", "pending", "done"):
        entries = history.get(bucket)
        if not isinstance(entries, list):
            continue
        for entry in entries:
            if (
                isinstance(entry, dict)
                and type(entry.get("url")) is str
                and type(entry.get("custom_name_prefix")) is str
                and entry["url"] == url
                and entry["custom_name_prefix"] == marker
            ):
                matches.append((bucket, entry))
    if len(matches) != 1:
        return None
    bucket, entry = matches[0]
    timestamp = entry.get("timestamp")
    if type(timestamp) is not int or not 0 < timestamp < 2**63:
        return None
    status = entry.get("status")
    return _HistoryEntry(status if isinstance(status, str) else None, timestamp, bucket, entry.get("filename"))
