#!/usr/bin/env python3
"""
Embed the chunked iMessage corpus locally and store it in a sqlite-vec index.

  input :  data/chunks.sqlite        (table `chunks`, 77,993 rows)
  output:  data/search_index.sqlite  (vec0 vector table + full metadata mirror)

Embeddings are computed ENTIRELY LOCALLY with sentence-transformers
(all-MiniLM-L6-v2, 384-dim). No network calls are made except a one-time
model download from HuggingFace on first run. Message content never leaves
this machine.

Vectors are L2-normalized and the vec0 table declares `distance_metric=cosine`,
so the `distance` column returned by a KNN query is cosine distance
(0 = identical, 1 = orthogonal, 2 = opposite); similarity = 1 - distance.

The script is idempotent and resumable: an `embed_state` table records every
chunk_id that has been processed, and metadata + vector + state row are written
in a single transaction per batch. Re-running picks up exactly where a crash
left off; nothing is embedded twice.

Usage:
    ./venv/bin/python build_index.py            # build / resume
    ./venv/bin/python build_index.py --rebuild  # delete the index and start over
"""

from __future__ import annotations

import argparse
import os
import sqlite3
import struct
import sys
import time
from pathlib import Path

import sqlite_vec

ROOT = Path(__file__).resolve().parent
SRC_DB = ROOT / "data" / "chunks.sqlite"
OUT_DB = ROOT / "data" / "search_index.sqlite"

MODEL_NAME = "all-MiniLM-L6-v2"
EMBED_DIM = 384
DISTANCE_METRIC = "cosine"

# Chunks pulled from sqlite per round-trip, and encoded as one model call.
READ_BATCH = 2048
# Sentences per forward pass inside sentence-transformers.
ENCODE_BATCH = 128

# Columns of `chunks`, mirrored verbatim into the index so hybrid filtering
# (by chat, sender, date) works with a plain SQL join.
CHUNK_COLUMNS = [
    "chunk_id",
    "conversation_key",
    "chat_kind",
    "chat_label",
    "chat_ids",
    "participants",
    "start_ts",
    "end_ts",
    "start_local",
    "end_local",
    "n_messages",
    "n_chars",
    "n_from_me",
    "split_reason",
    "message_rowids",
    "text",
]


def connect_index(path: Path) -> sqlite3.Connection:
    """Open the index DB with the sqlite-vec extension loaded."""
    db = sqlite3.connect(path)
    db.enable_load_extension(True)
    sqlite_vec.load(db)
    db.enable_load_extension(False)
    db.execute("PRAGMA journal_mode = WAL")
    db.execute("PRAGMA synchronous = NORMAL")
    return db


def init_schema(db: sqlite3.Connection) -> None:
    db.executescript(
        f"""
        -- Full metadata mirror. Deliberately a *regular* table (not crammed
        -- into the vec table) so hybrid filters can use ordinary SQL + indexes.
        CREATE TABLE IF NOT EXISTS chunks (
            chunk_id         INTEGER PRIMARY KEY,
            conversation_key TEXT    NOT NULL,
            chat_kind        TEXT    NOT NULL,
            chat_label       TEXT    NOT NULL,
            chat_ids         TEXT    NOT NULL,
            participants     TEXT    NOT NULL,
            start_ts         REAL    NOT NULL,
            end_ts           REAL    NOT NULL,
            start_local      TEXT    NOT NULL,
            end_local        TEXT    NOT NULL,
            n_messages       INTEGER NOT NULL,
            n_chars          INTEGER NOT NULL,
            n_from_me        INTEGER NOT NULL,
            split_reason     TEXT    NOT NULL,
            message_rowids   TEXT    NOT NULL,
            text             TEXT    NOT NULL
        );

        CREATE INDEX IF NOT EXISTS chunks_conv  ON chunks (conversation_key, start_ts);
        CREATE INDEX IF NOT EXISTS chunks_time  ON chunks (start_ts);
        CREATE INDEX IF NOT EXISTS chunks_kind  ON chunks (chat_kind);
        CREATE INDEX IF NOT EXISTS chunks_label ON chunks (chat_label);

        -- 384-dim normalized embedding, keyed by chunk_id (== rowid) so it
        -- joins straight onto chunks.chunk_id.
        CREATE VIRTUAL TABLE IF NOT EXISTS vec_chunks USING vec0(
            chunk_id  INTEGER PRIMARY KEY,
            embedding float[{EMBED_DIM}] distance_metric={DISTANCE_METRIC}
        );

        -- Resume bookkeeping: one row per chunk that has been dealt with.
        -- ok=1 -> a vector exists in vec_chunks. ok=0 -> deliberately skipped.
        CREATE TABLE IF NOT EXISTS embed_state (
            chunk_id INTEGER PRIMARY KEY,
            ok       INTEGER NOT NULL,
            reason   TEXT
        );

        CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT);
        """
    )
    db.commit()


def set_meta(db: sqlite3.Connection, **kv) -> None:
    db.executemany(
        "INSERT INTO meta(key, value) VALUES (?, ?) "
        "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        [(k, str(v)) for k, v in kv.items()],
    )


def serialize(vec) -> bytes:
    """Pack a float32 vector into the raw little-endian blob vec0 expects."""
    return struct.pack(f"<{len(vec)}f", *vec)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--rebuild", action="store_true",
                    help="delete any existing index and rebuild from scratch")
    ap.add_argument("--limit", type=int, default=None,
                    help="only process N chunks (smoke test)")
    args = ap.parse_args()

    if not SRC_DB.exists():
        print(f"ERROR: missing source corpus {SRC_DB}", file=sys.stderr)
        return 1

    if args.rebuild:
        for suffix in ("", "-wal", "-shm"):
            p = Path(str(OUT_DB) + suffix)
            if p.exists():
                p.unlink()
                print(f"removed {p.name}")

    src = sqlite3.connect(f"file:{SRC_DB}?mode=ro", uri=True)
    src.row_factory = sqlite3.Row
    total = src.execute("SELECT COUNT(*) FROM chunks").fetchone()[0]

    db = connect_index(OUT_DB)
    init_schema(db)

    done = {r[0] for r in db.execute("SELECT chunk_id FROM embed_state")}
    if done:
        print(f"resuming: {len(done):,} of {total:,} chunks already processed")

    todo = total - len(done)
    if todo <= 0:
        print(f"index already complete ({total:,} chunks). Nothing to do.")
        _summarize(db, total)
        return 0

    print(f"loading {MODEL_NAME} (local, no API) ...")
    from sentence_transformers import SentenceTransformer

    t_model = time.time()
    model = SentenceTransformer(MODEL_NAME)
    # Prefer Apple Silicon GPU when present; falls back to CPU silently.
    try:
        import torch

        if torch.backends.mps.is_available():
            model = model.to("mps")
            device = "mps"
        else:
            device = "cpu"
    except Exception:
        device = "cpu"
    # Renamed in sentence-transformers 5.x; support both.
    get_dim = getattr(model, "get_embedding_dimension", None) or \
        model.get_sentence_embedding_dimension
    dim = get_dim()
    if dim != EMBED_DIM:
        print(f"ERROR: model dim {dim} != expected {EMBED_DIM}", file=sys.stderr)
        return 1
    print(f"model ready on {device} in {time.time() - t_model:.1f}s "
          f"(dim={dim}, max_seq_len={model.max_seq_length} tokens)")

    set_meta(
        db,
        model=MODEL_NAME,
        embedding_dim=EMBED_DIM,
        distance_metric=DISTANCE_METRIC,
        normalized="true",
        max_seq_length=model.max_seq_length,
        source_corpus=str(SRC_DB),
        source_chunks=total,
        embeddings_local="true",
    )
    db.commit()

    cols = ", ".join(CHUNK_COLUMNS)
    placeholders = ", ".join("?" * len(CHUNK_COLUMNS))
    insert_meta_sql = f"INSERT OR REPLACE INTO chunks({cols}) VALUES ({placeholders})"

    n_embedded = n_skipped = 0
    t0 = time.time()
    cur = src.execute(f"SELECT {cols} FROM chunks ORDER BY chunk_id")

    pending: list[sqlite3.Row] = []

    def flush(rows: list[sqlite3.Row]) -> None:
        nonlocal n_embedded, n_skipped
        if not rows:
            return

        good, skipped = [], []
        for r in rows:
            t = (r["text"] or "").strip()
            if t:
                good.append((r, t))
            else:
                skipped.append(r)

        vectors = []
        if good:
            vectors = model.encode(
                [t for _, t in good],
                batch_size=ENCODE_BATCH,
                normalize_embeddings=True,  # unit vectors -> cosine == dot
                convert_to_numpy=True,
                show_progress_bar=False,
            )

        # One transaction per batch: metadata, vector and state row land
        # together, so a crash can never leave a half-written chunk.
        with db:
            db.executemany(
                insert_meta_sql,
                [tuple(r[c] for c in CHUNK_COLUMNS) for r in rows],
            )
            ids = [r["chunk_id"] for r, _ in good]
            if ids:
                # vec0 rejects INSERT OR REPLACE, so clear then insert.
                db.executemany("DELETE FROM vec_chunks WHERE chunk_id = ?",
                               [(i,) for i in ids])
                db.executemany(
                    "INSERT INTO vec_chunks(chunk_id, embedding) VALUES (?, ?)",
                    [(i, serialize(v.astype("float32")))
                     for i, v in zip(ids, vectors)],
                )
            db.executemany(
                "INSERT OR REPLACE INTO embed_state(chunk_id, ok, reason) VALUES (?, ?, ?)",
                [(i, 1, None) for i in ids]
                + [(r["chunk_id"], 0, "empty_text") for r in skipped],
            )

        n_embedded += len(good)
        n_skipped += len(skipped)
        processed = n_embedded + n_skipped
        rate = processed / max(time.time() - t0, 1e-9)
        eta = (todo - processed) / rate if rate else 0
        print(f"  {processed:,}/{todo:,} chunks  "
              f"{rate:.0f}/s  eta {eta / 60:.1f}m", flush=True)

    for row in cur:
        if row["chunk_id"] in done:
            continue
        pending.append(row)
        if args.limit and n_embedded + n_skipped + len(pending) >= args.limit:
            flush(pending)
            pending = []
            break
        if len(pending) >= READ_BATCH:
            flush(pending)
            pending = []
    flush(pending)

    elapsed = time.time() - t0
    set_meta(
        db,
        built_at=time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        embed_elapsed_seconds=round(elapsed, 1),
        embed_device=device,
    )
    db.commit()

    print(f"\nembedded {n_embedded:,} chunks in {elapsed / 60:.1f} min "
          f"({n_embedded / max(elapsed, 1e-9):.0f}/s), skipped {n_skipped:,}")
    _summarize(db, total)
    db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    db.close()
    return 0


def _summarize(db: sqlite3.Connection, total: int) -> None:
    n_meta = db.execute("SELECT COUNT(*) FROM chunks").fetchone()[0]
    n_vec = db.execute("SELECT COUNT(*) FROM vec_chunks").fetchone()[0]
    n_skip = db.execute("SELECT COUNT(*) FROM embed_state WHERE ok = 0").fetchone()[0]
    print(f"index: {n_meta:,} metadata rows, {n_vec:,} vectors, "
          f"{n_skip:,} skipped (source had {total:,})")
    size = OUT_DB.stat().st_size if OUT_DB.exists() else 0
    print(f"file:  {OUT_DB} — {size / 1e6:.1f} MB")


if __name__ == "__main__":
    raise SystemExit(main())
