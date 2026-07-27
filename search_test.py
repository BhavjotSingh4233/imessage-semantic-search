#!/usr/bin/env python3
"""
Standalone sanity check for data/search_index.sqlite.

Embeds a few hardcoded generic queries with the same local model used to build
the index, runs a cosine-similarity KNN search against the vec0 table, joins to
the metadata table, and prints only non-sensitive fields (chat_label, timestamp,
n_chars, similarity). It deliberately never prints matched message text.

Usage:
    ./venv/bin/python search_test.py
    ./venv/bin/python search_test.py "some other query"
"""

from __future__ import annotations

import sqlite3
import struct
import sys
from pathlib import Path

import sqlite_vec

ROOT = Path(__file__).resolve().parent
INDEX_DB = ROOT / "data" / "search_index.sqlite"

MODEL_NAME = "all-MiniLM-L6-v2"
TOP_K = 5

DEFAULT_QUERIES = [
    "dinner plans",
    "flight information",
    "happy birthday wishes",
]


def open_index(path: Path) -> sqlite3.Connection:
    db = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    db.enable_load_extension(True)
    sqlite_vec.load(db)
    db.enable_load_extension(False)
    return db


def search(db, model, query: str, k: int = TOP_K):
    vec = model.encode([query], normalize_embeddings=True,
                       convert_to_numpy=True)[0].astype("float32")
    blob = struct.pack(f"<{len(vec)}f", *vec)
    # vec0 was created with distance_metric=cosine and vectors are unit-norm,
    # so `distance` is cosine distance and similarity = 1 - distance.
    return db.execute(
        """
        SELECT c.chat_label,
               c.chat_kind,
               c.start_local,
               c.n_chars,
               c.n_messages,
               v.distance,
               c.text
        FROM vec_chunks v
        JOIN chunks c ON c.chunk_id = v.chunk_id
        WHERE v.embedding MATCH ? AND k = ?
        ORDER BY v.distance
        """,
        (blob, k),
    ).fetchall()


def main() -> int:
    if not INDEX_DB.exists():
        print(f"ERROR: {INDEX_DB} not found — run build_index.py first",
              file=sys.stderr)
        return 1

    db = open_index(INDEX_DB)
    meta = dict(db.execute("SELECT key, value FROM meta"))
    n_vec = db.execute("SELECT COUNT(*) FROM vec_chunks").fetchone()[0]
    print(f"index: {n_vec:,} vectors, model={meta.get('model')}, "
          f"dim={meta.get('embedding_dim')}, metric={meta.get('distance_metric')}\n")

    from sentence_transformers import SentenceTransformer

    model = SentenceTransformer(MODEL_NAME)
    try:
        import torch

        if torch.backends.mps.is_available():
            model = model.to("mps")
    except Exception:
        pass

    queries = sys.argv[1:] or DEFAULT_QUERIES
    for q in queries:
        print(f'query: "{q}"')
        rows = search(db, model, q)
        if not rows:
            print("  (no results)")
        for i, (label, kind, start_local, n_chars, n_msgs, dist, text) in enumerate(rows, 1):
            print(f"  {i}. sim={1 - dist:.3f}  {start_local}  "
                  f"[{kind}] {label}  n_chars={n_chars}  n_messages={n_msgs}")
            indented = "\n".join("       " + line for line in text.splitlines())
            print(indented)
        print()

    db.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
