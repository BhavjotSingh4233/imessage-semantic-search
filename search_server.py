#!/usr/bin/env python3
"""
Localhost-only semantic search server over data/search_index.sqlite.

This is the backend for the SwiftUI menu bar app. It exists because the
embedding model (sentence-transformers / all-MiniLM-L6-v2) is Python-only,
while the UI is native Swift. Swift talks to this process over HTTP on
127.0.0.1 and never touches the sqlite index directly.

Design notes:
  * The model is loaded ONCE, in a background thread at startup, so the HTTP
    port comes up immediately and /health can report status="loading" while
    the model warms up. /search returns 503 until status=="ready".
  * The sqlite index is opened once, read-only, with sqlite_vec loaded.
    One connection guarded by a lock (FastAPI runs sync handlers in a
    threadpool, and neither sqlite3 nor the model call is thread-safe here).
  * sqlite-vec's vec0 KNN applies `k` BEFORE any joined WHERE filter, so when
    chat_kind/date filters are active we over-fetch candidates and escalate
    until we have enough post-filter rows (see _search).
  * A second, optional read-only connection is held on data/chat_copy.db, used
    only to turn a chunk's `message_rowids` into the `message.guid` the app needs
    for message-level deep links (`anchor_guid` in each result). The index itself
    stores ROWIDs, not GUIDs, and rebuilding it would mean re-embedding every
    chunk — so the translation happens here, per query, in one batched lookup.
    Missing snapshot => anchor_guid is null and the app deep-links to the thread.

Bind address is hardcoded to 127.0.0.1. This serves private message history
and must never be reachable off-machine.

Usage:
    ./venv/bin/python search_server.py
    SEARCH_SERVER_PORT=9000 ./venv/bin/python search_server.py
    ./venv/bin/uvicorn search_server:app --host 127.0.0.1 --port 8756
"""

from __future__ import annotations

import json
import os
import sqlite3
import struct
import threading
import time
from contextlib import asynccontextmanager
from datetime import datetime, timedelta
from pathlib import Path
from typing import Any, Optional

import sqlite_vec
from fastapi import FastAPI, HTTPException, Query
from fastapi.responses import JSONResponse

ROOT = Path(__file__).resolve().parent

# --- configuration ---------------------------------------------------------
# Loopback only, deliberately not configurable.
HOST = "127.0.0.1"
PORT = int(os.environ.get("SEARCH_SERVER_PORT", "8756"))
INDEX_DB = Path(os.environ.get("SEARCH_INDEX_DB", str(ROOT / "data" / "search_index.sqlite")))
# The chat.db snapshot extract.py chunked from. Opened read-only and used for one
# thing only: turning a chunk's `message_rowids` into `message.guid`, which is what
# Messages.app's `sms://open?message-guid=` deep link needs (see Deeplink.swift).
# Optional — if it's absent the server still serves search, results just carry
# anchor_guid=null and the app falls back to thread-level deep links.
CHAT_DB = Path(os.environ.get("SEARCH_CHAT_DB", str(ROOT / "data" / "chat_copy.db")))

# How many of a chunk's leading message ROWIDs to try when resolving its anchor GUID.
# The first message is the anchor (it's the one `start_local` names); the next few are
# only tried if it has been deleted from the chat DB since the index was built. Capped
# so the batched lookup stays a single small IN (...) even at k=MAX_K.
ANCHOR_CANDIDATES = 3

MODEL_NAME = "all-MiniLM-L6-v2"
EMBED_DIM = 384

# Requested-result ceiling for a single /search call.
MAX_K = 100
# Candidate floor when any filter is active (prior worker's note: vec0 applies
# k before the join filter, so an unfiltered k would starve filtered queries).
MIN_CANDIDATES = 200
# Hard ceiling on candidate escalation. sqlite-vec rejects k > 4096
# ("k value in knn query too large"), so this is a library limit, not a taste
# call. If a filter is so selective that 4096 ANN candidates still don't yield
# k survivors, _search falls back to an exact scan of the filtered subset.
MAX_CANDIDATES = 4096

VALID_CHAT_KINDS = ("group", "1:1")


# --- process state ---------------------------------------------------------
class State:
    def __init__(self) -> None:
        self.started_at = time.time()
        self.db: Optional[sqlite3.Connection] = None
        # Read-only handle on the chat.db snapshot, for ROWID -> message.guid only.
        # None when data/chat_copy.db is missing; every read of it is guarded.
        self.chat_db: Optional[sqlite3.Connection] = None
        self.model: Any = None
        self.device = "cpu"
        self.model_load_seconds: Optional[float] = None
        self.load_error: Optional[str] = None
        self.n_chunks = 0
        self.n_vectors = 0
        self.index_meta: dict[str, str] = {}
        self.lock = threading.Lock()

    @property
    def status(self) -> str:
        if self.load_error:
            return "error"
        return "ready" if self.model is not None else "loading"


state = State()


def open_index(path: Path) -> sqlite3.Connection:
    """Open the index read-only with the sqlite-vec extension loaded."""
    db = sqlite3.connect(f"file:{path}?mode=ro", uri=True, check_same_thread=False)
    db.enable_load_extension(True)
    sqlite_vec.load(db)
    db.enable_load_extension(False)
    return db


def open_chat_db(path: Path) -> Optional[sqlite3.Connection]:
    """
    Open the chat.db snapshot read-only, or return None if it isn't usable.

    Never raises: a missing/unreadable/foreign snapshot must not stop the server from
    serving search. `immutable=1` is deliberately NOT used — the snapshot ships with
    -wal/-shm siblings, and mode=ro reads those, where immutable would ignore them and
    could miss the newest messages.
    """
    if not path.exists():
        return None
    try:
        db = sqlite3.connect(f"file:{path}?mode=ro", uri=True, check_same_thread=False)
        db.execute("SELECT ROWID, guid FROM message LIMIT 1").fetchone()
        return db
    except Exception as exc:
        print(f"[search_server] chat DB {path} unusable ({type(exc).__name__}: {exc})",
              flush=True)
        return None


def load_model() -> None:
    """Load the embedding model once. Runs in a background thread."""
    t0 = time.time()
    try:
        from sentence_transformers import SentenceTransformer

        model = SentenceTransformer(MODEL_NAME)
        device = "cpu"
        try:
            import torch

            if torch.backends.mps.is_available():
                model = model.to("mps")
                device = "mps"
        except Exception:
            pass

        get_dim = getattr(model, "get_embedding_dimension", None) or \
            model.get_sentence_embedding_dimension
        dim = get_dim()
        if dim != EMBED_DIM:
            raise RuntimeError(f"model dim {dim} != index dim {EMBED_DIM}")

        # Warm up so the first real query doesn't pay lazy-init cost.
        model.encode(["warmup"], normalize_embeddings=True, convert_to_numpy=True)

        state.device = device
        state.model = model
        state.model_load_seconds = round(time.time() - t0, 2)
        print(f"[search_server] model ready on {device} in {state.model_load_seconds}s",
              flush=True)
    except Exception as exc:  # pragma: no cover - startup failure path
        state.load_error = f"{type(exc).__name__}: {exc}"
        print(f"[search_server] MODEL LOAD FAILED: {state.load_error}", flush=True)


@asynccontextmanager
async def lifespan(app: FastAPI):
    if not INDEX_DB.exists():
        raise RuntimeError(f"index not found: {INDEX_DB} (run build_index.py first)")
    t0 = time.time()
    state.db = open_index(INDEX_DB)
    state.n_chunks = state.db.execute("SELECT COUNT(*) FROM chunks").fetchone()[0]
    state.n_vectors = state.db.execute("SELECT COUNT(*) FROM vec_chunks").fetchone()[0]
    state.index_meta = dict(state.db.execute("SELECT key, value FROM meta"))
    print(f"[search_server] index open: {state.n_chunks:,} chunks, "
          f"{state.n_vectors:,} vectors in {time.time() - t0:.2f}s", flush=True)

    # Best-effort: message-level deep links need it, search does not.
    state.chat_db = open_chat_db(CHAT_DB)
    if state.chat_db is None:
        print(f"[search_server] no chat DB at {CHAT_DB} — results will carry "
              f"anchor_guid=null (thread-level deep links only)", flush=True)
    print(f"[search_server] listening on http://{HOST}:{PORT} (loopback only)", flush=True)

    t = threading.Thread(target=load_model, name="model-loader", daemon=True)
    t.start()
    try:
        yield
    finally:
        if state.db is not None:
            state.db.close()
            state.db = None
        if state.chat_db is not None:
            state.chat_db.close()
            state.chat_db = None
        print("[search_server] shut down", flush=True)


app = FastAPI(title="iMessage semantic search", version="1.0", lifespan=lifespan)


# --- helpers ---------------------------------------------------------------
def parse_time(value: str, field: str, end_of_day: bool = False) -> float:
    """
    Parse a `since`/`until` param into a unix epoch float.

    Accepted:
      * unix epoch seconds, int or float ("1767559572", "1767559572.5")
      * ISO8601 date          "2026-01-04"
      * ISO8601 date+time     "2026-01-04T12:46:12" / "2026-01-04 12:46:12"
      * ISO8601 with offset   "2026-01-04T12:46:12-08:00" / "...Z"

    Values without an explicit offset are interpreted in the machine's LOCAL
    timezone, which is the same clock as the `start_local` column.
    A date-only value is 00:00:00 local, except for `until`, which is widened
    to 23:59:59.999999 so an until=<date> query includes that whole day.
    """
    v = value.strip()
    if not v:
        raise HTTPException(400, f"{field}: empty value")
    try:
        return float(v)
    except ValueError:
        pass
    iso = v.replace(" ", "T", 1) if " " in v and "T" not in v else v
    if iso.endswith(("Z", "z")):
        iso = iso[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(iso)
    except ValueError:
        raise HTTPException(
            400,
            f"{field}: could not parse {value!r}; expected unix seconds or ISO8601 "
            f"(e.g. 2026-01-04 or 2026-01-04T12:46:12 or 2026-01-04T12:46:12-08:00)",
        )
    if end_of_day and len(v) == 10:  # bare YYYY-MM-DD
        dt = dt + timedelta(days=1, microseconds=-1)
    if dt.tzinfo is None:
        dt = dt.astimezone()  # naive -> local timezone
    return dt.timestamp()


def _json_list(raw: str) -> list:
    """chat_ids / participants are stored as JSON arrays in TEXT columns."""
    try:
        parsed = json.loads(raw)
        return parsed if isinstance(parsed, list) else [parsed]
    except Exception:
        return [p.strip() for p in (raw or "").split(",") if p.strip()]


def _anchor_guids(rowid_lists: list[list]) -> list[Optional[str]]:
    """
    Map each chunk's `message_rowids` to the GUID of its first still-present message.

    One batched query for the whole result page. Returns a list parallel to the input;
    an entry is None when the chunk has no rowids, the chat DB is absent, or none of the
    leading ANCHOR_CANDIDATES rowids resolve (message deleted since the index was built).

    Why `message.guid` and not the ROWID: `sms://open?message-guid=` is the only
    message-addressing input Messages.app accepts, and GUIDs are stable identifiers
    that survive the chat DB being re-copied, where ROWIDs are only meaningful
    against one snapshot.
    """
    chat_db = state.chat_db
    if chat_db is None:
        return [None] * len(rowid_lists)

    # Per chunk, the leading rowids we're willing to anchor on, in preference order.
    candidates: list[list[int]] = []
    for rowids in rowid_lists:
        picked: list[int] = []
        for rid in rowids[:ANCHOR_CANDIDATES]:
            if isinstance(rid, int):
                picked.append(rid)
            elif isinstance(rid, str) and rid.strip().lstrip("-").isdigit():
                picked.append(int(rid))
        candidates.append(picked)

    wanted = {rid for picked in candidates for rid in picked}
    if not wanted:
        return [None] * len(rowid_lists)

    try:
        ids = sorted(wanted)
        placeholders = ",".join("?" * len(ids))
        found = {
            rid: guid
            for rid, guid in chat_db.execute(
                f"SELECT ROWID, guid FROM message WHERE ROWID IN ({placeholders})", ids
            )
            if guid  # a NULL/empty guid can't address anything
        }
    except Exception as exc:
        print(f"[search_server] anchor GUID lookup failed "
              f"({type(exc).__name__}: {exc}) — falling back to thread-level links",
              flush=True)
        return [None] * len(rowid_lists)

    return [next((found[rid] for rid in picked if rid in found), None)
            for picked in candidates]


def _search(query: str, k: int, chat_kind: Optional[str],
            since: Optional[float], until: Optional[float]) -> list[dict]:
    model, db = state.model, state.db
    assert model is not None and db is not None

    where = ["1=1"]
    params: list[Any] = []
    if chat_kind:
        where.append("c.chat_kind = ?")
        params.append(chat_kind)
    if since is not None:
        where.append("c.start_ts >= ?")
        params.append(since)
    if until is not None:
        where.append("c.start_ts <= ?")
        params.append(until)
    filtered = len(where) > 1

    cols = ("c.chunk_id, c.chat_label, c.chat_kind, c.chat_ids, c.participants, "
            "c.start_local, c.end_local, c.n_messages, c.text, c.conversation_key, "
            "c.message_rowids")

    with state.lock:
        vec = model.encode([query], normalize_embeddings=True,
                           convert_to_numpy=True)[0].astype("float32")
        blob = struct.pack(f"<{len(vec)}f", *vec)

        # vec0 applies `k` before the joined WHERE, so with filters we
        # over-fetch candidates and escalate until we have k survivors
        # (or we've hit sqlite-vec's k ceiling).
        candidates = k if not filtered else max(MIN_CANDIDATES, k)
        rows: list[Any] = []
        while True:
            rows = db.execute(
                f"""
                SELECT {cols}, v.distance
                FROM vec_chunks v
                JOIN chunks c ON c.chunk_id = v.chunk_id
                WHERE v.embedding MATCH ? AND k = ? AND {' AND '.join(where)}
                ORDER BY v.distance
                LIMIT ?
                """,
                (blob, candidates, *params, k),
            ).fetchall()
            if len(rows) >= k or not filtered or candidates >= MAX_CANDIDATES:
                break
            # vec0 KNN is an exact linear scan, so its cost is ~flat in k
            # (~50ms at k=200, ~100ms at k=4096). Jump straight to the ceiling
            # rather than escalating gradually and paying per round.
            candidates = MAX_CANDIDATES

        # Filter selective enough that even 4096 ANN candidates were starved:
        # do an exact cosine scan of the filtered subset instead. Selective by
        # definition, so this is cheap (tens of ms) and gives exact ordering.
        if filtered and len(rows) < k:
            rows = db.execute(
                f"""
                SELECT {cols}, vec_distance_cosine(v.embedding, ?) AS distance
                FROM chunks c
                JOIN vec_chunks v ON v.chunk_id = c.chunk_id
                WHERE {' AND '.join(where)}
                ORDER BY distance
                LIMIT ?
                """,
                (blob, *params, k),
            ).fetchall()

    # NOTE: `cols` ends conversation_key, message_rowids -> r[9], r[10]; the joined
    # distance is appended after them, so it is r[11].
    guids = _anchor_guids([_json_list(r[10]) for r in rows])
    return [
        {
            "chunk_id": r[0],
            "similarity": round(1.0 - r[11], 6),
            "chat_label": r[1],
            "chat_kind": r[2],
            "chat_ids": _json_list(r[3]),
            "conversation_key": r[9],
            "participants": _json_list(r[4]),
            "start_local": r[5],
            "end_local": r[6],
            "n_messages": r[7],
            "text": r[8],
            # message.guid of the chunk's first message, or null. The app turns this
            # into `sms://open?message-guid=` so Messages scrolls to that message
            # instead of the bottom of the thread; null means thread-level only.
            "anchor_guid": guid,
        }
        for r, guid in zip(rows, guids)
    ]


# --- endpoints -------------------------------------------------------------
@app.get("/health")
def health() -> JSONResponse:
    body = {
        "status": state.status,
        "model": MODEL_NAME,
        "model_loaded": state.model is not None,
        "device": state.device,
        "embedding_dim": EMBED_DIM,
        "index_path": str(INDEX_DB),
        "index_chunks": state.n_chunks,
        "index_vectors": state.n_vectors,
        "index_built_at": state.index_meta.get("built_at"),
        # False => every result carries anchor_guid=null and the app can only deep-link
        # to the thread, not the matched message.
        "message_anchors": state.chat_db is not None,
        "uptime_seconds": round(time.time() - state.started_at, 2),
        "model_load_seconds": state.model_load_seconds,
        "port": PORT,
        "error": state.load_error,
    }
    return JSONResponse(body, status_code=200 if state.status != "error" else 503)


@app.get("/search")
def search(
    q: str = Query(..., min_length=1, description="search text"),
    k: int = Query(10, ge=1, le=MAX_K, description="max results to return"),
    chat_kind: Optional[str] = Query(None, description='"group" or "1:1"'),
    since: Optional[str] = Query(None, description="unix seconds or ISO8601; start_ts >= since"),
    until: Optional[str] = Query(None, description="unix seconds or ISO8601; start_ts <= until"),
):
    if state.load_error:
        raise HTTPException(503, f"model failed to load: {state.load_error}")
    if state.model is None:
        raise HTTPException(503, "model still loading; poll /health until status=ready")
    if chat_kind is not None and chat_kind not in VALID_CHAT_KINDS:
        raise HTTPException(400, f"chat_kind must be one of {list(VALID_CHAT_KINDS)}")
    if not q.strip():
        raise HTTPException(400, "q: empty query")

    ts_since = parse_time(since, "since") if since else None
    ts_until = parse_time(until, "until", end_of_day=True) if until else None
    if ts_since is not None and ts_until is not None and ts_since > ts_until:
        raise HTTPException(400, "since must be <= until")

    return _search(q.strip(), k, chat_kind, ts_since, ts_until)


def main() -> int:
    import uvicorn

    uvicorn.run(app, host=HOST, port=PORT, log_level="info", access_log=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
