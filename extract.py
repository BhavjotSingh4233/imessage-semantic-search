#!/usr/bin/env python3
"""Step 2: extract real iMessage text from chat_copy.db and chunk it into conversational units.

Reads   ./data/chat_copy.db  (read-only; never the live ~/Library/Messages/chat.db)
Writes  ./data/chunks.sqlite (plain sqlite, no sqlite-vec — that is a later step)

Run:  ./venv/bin/python extract.py [--stats-only] [--limit-conversations N]

All schema facts used here are from SCHEMA_NOTES.md (verified against the real DB).

---------------------------------------------------------------------------
Design decisions
---------------------------------------------------------------------------
1. Conversation identity: MERGE chat rows that share a `chat_identifier`.
   SCHEMA_NOTES flags that 99 identifiers map to 2 `chat` rows and 5 to 3 —
   almost always the same human thread split into an iMessage chat and an SMS/RCS
   chat. For semantic search over conversations that split is pure noise: it would
   fragment a single back-and-forth into two half-transcripts and break time-gap
   bursting exactly where a message fell back to SMS. Verified safe on this DB:
   no `chat_identifier` is used by both style=43 and style=45, and for all 606
   groups `chat_identifier == room_name`, so `chat_identifier` alone is an
   unambiguous logical-thread key (1385 chat rows -> 1276 conversations).

2. Sender resolution: `is_from_me=1` -> "Me". Else `handle.id`. `handle_id = 0` on
   491k outgoing rows, so for the rare incoming row with no handle we fall back to
   the conversation's single participant (1:1) or "Unknown" (group).

3. Time-gap bursting at 45 minutes. Texting is bursty: a reply inside the hour is
   almost always the same exchange, a longer pause usually a new occasion. Measured
   on the 60 busiest conversations of this corpus, chunk yield vs threshold:

       gap    chunks   median chars   chunks <80 chars
       15m    94,291       146            35%
       30m    77,820       214            29%
       45m    70,153       278            26%
       60m    65,390       341            23%
      120m    55,941       598            18%

   Returns flatten out after 45m (45->60m buys only 7% fewer chunks) while the risk
   of gluing topically unrelated exchanges into one embedding keeps rising, so 45m
   is the knee of the curve. Tunable via --gap-minutes.

4. Chunk caps: 1800 chars / 80 messages. 1800 chars keeps every chunk inside a typical
   512-token embedding window so nothing is silently truncated at embed time, and stops
   one all-night thread becoming a single unsearchable blob. The message cap is only a
   safety guard against pathological bursts of one-character texts: measured on the
   busiest 60 conversations, a 40-message cap was the *binding* constraint for 28% of
   chunks even though those chunks averaged well under the char budget, whereas at 80
   the char cap dominates (7,392 char-splits vs 3,608 message-splits) and total chunk
   count falls 14%. Long bursts are split at message boundaries, never mid-message; a
   single message longer than the cap becomes its own oversized chunk rather than being
   truncated (115 such chunks in this corpus, max 12,832 chars).

5. Transcript format: sender label printed only when the speaker changes, so
   consecutive one-word messages from the same person don't pay the prefix cost
   (a "+15551234567: " prefix is longer than the median message).
"""

from __future__ import annotations

import argparse
import json
import os
import sqlite3
import statistics
import sys
import time
from datetime import datetime, timezone

from typedstream_decode import clean, fast_decode, slow_decode

HERE = os.path.dirname(os.path.abspath(__file__))
SRC_DB = os.path.join(HERE, "data", "chat_copy.db")
OUT_DB = os.path.join(HERE, "data", "chunks.sqlite")

APPLE_EPOCH_OFFSET = 978307200  # 2001-01-01 -> unix

# --- chunking parameters -------------------------------------------------------
GAP_SECONDS = 45 * 60  # new chunk when the pause since the previous message exceeds this
MAX_CHARS = 1800  # soft cap on concatenated transcript length
MAX_MESSAGES = 80  # hard cap on messages per chunk (safety guard, rarely binding)
ME = "Me"


def to_unix(raw: int | None) -> float | None:
    """ns-since-2001 -> unix seconds. Defensive branch on magnitude per SCHEMA_NOTES."""
    if raw is None or raw == 0:
        return None
    return (raw / 1e9 if raw >= 1e11 else float(raw)) + APPLE_EPOCH_OFFSET


def local_str(ts: float | None) -> str | None:
    if ts is None:
        return None
    return datetime.fromtimestamp(ts).strftime("%Y-%m-%d %H:%M:%S")


# ------------------------------------------------------------------------------
# conversations
# ------------------------------------------------------------------------------


def load_conversations(db: sqlite3.Connection) -> list[dict]:
    """One record per logical conversation (chat rows merged on chat_identifier)."""
    convs: dict[str, dict] = {}
    for chat_id, ident, style, display_name, service in db.execute(
        "SELECT ROWID, chat_identifier, style, display_name, service_name FROM chat"
    ):
        key = ident or f"__chat_{chat_id}"
        c = convs.setdefault(
            key,
            {
                "key": key,
                "chat_ids": [],
                "kind": "group" if style == 43 else "1:1",
                "display_names": [],
                "services": set(),
                "participants": set(),
            },
        )
        c["chat_ids"].append(chat_id)
        if style == 43:
            c["kind"] = "group"  # style wins if rows disagree
        if display_name:
            c["display_names"].append(display_name)
        if service:
            c["services"].add(service)

    by_chat_id = {cid: c for c in convs.values() for cid in c["chat_ids"]}
    for chat_id, handle in db.execute(
        "SELECT j.chat_id, h.id FROM chat_handle_join j JOIN handle h ON h.ROWID = j.handle_id"
    ):
        c = by_chat_id.get(chat_id)
        if c:
            c["participants"].add(handle)  # dedup on handle.id, not handle.ROWID

    for c in convs.values():
        c["participants"] = sorted(c["participants"])
        if c["kind"] == "group":
            c["label"] = c["display_names"][0] if c["display_names"] else _group_label(c)
        else:
            c["label"] = c["key"]
    return sorted(convs.values(), key=lambda c: c["key"])


def _group_label(c: dict) -> str:
    parts = c["participants"]
    if not parts:
        return f"Group {c['key']}"
    shown = ", ".join(parts[:4])
    if len(parts) > 4:
        shown += f" +{len(parts) - 4} more"
    return f"Group: {shown}"


MESSAGE_SQL = """
SELECT m.ROWID, m.date, m.is_from_me, h.id, m.text, m.attributedBody,
       m.cache_has_attachments, m.subject
FROM message m
JOIN chat_message_join j ON j.message_id = m.ROWID
JOIN chat c              ON c.ROWID = j.chat_id
LEFT JOIN handle h       ON h.ROWID = m.handle_id
WHERE j.chat_id IN (%s)
  AND m.item_type = 0
  AND m.associated_message_type = 0
  AND ((m.text IS NOT NULL AND TRIM(m.text) <> '') OR m.attributedBody IS NOT NULL)
ORDER BY m.date ASC, m.ROWID ASC
"""


class Stats:
    def __init__(self):
        self.rows = 0
        self.dupe_rowids = 0
        self.no_text = 0
        self.fast_fail_slow_ok = 0
        self.decode_fail = 0
        self.text_col_used = 0
        self.attributed_used = 0
        self.attachment_only = 0
        self.unknown_sender = 0


def extract_messages(db, conv: dict, seen: set[int], st: Stats) -> list[dict]:
    """Decoded, deduped, time-ordered messages for one logical conversation."""
    placeholders = ",".join("?" * len(conv["chat_ids"]))
    out = []
    solo = conv["participants"][0] if len(conv["participants"]) == 1 else None
    for rowid, raw_date, is_from_me, handle, text, ab, has_att, subject in db.execute(
        MESSAGE_SQL % placeholders, conv["chat_ids"]
    ):
        st.rows += 1
        if rowid in seen:  # 10 messages live in >1 chat; first conversation wins
            st.dupe_rowids += 1
            continue
        seen.add(rowid)

        body = clean(text)
        if body:
            st.text_col_used += 1
        elif ab is not None:
            fast = fast_decode(ab)
            if fast is None:
                slow = slow_decode(ab)
                if slow is None:
                    st.decode_fail += 1
                else:
                    st.fast_fail_slow_ok += 1
                    fast = slow
            body = clean(fast)
            if body:
                st.attributed_used += 1
        if subject:
            body = f"{clean(subject)} {body}".strip()  # subject leads the body
        if not body:
            # Attachment-only messages have no indexable text of their own.
            st.attachment_only += 1 if has_att else 0
            st.no_text += 1
            continue

        ts = to_unix(raw_date)
        if ts is None:
            continue
        if is_from_me:
            sender = ME
        elif handle:
            sender = handle
        else:
            sender = solo or "Unknown"
            st.unknown_sender += 1
        out.append(
            {"rowid": rowid, "ts": ts, "sender": sender, "text": body, "is_from_me": bool(is_from_me)}
        )
    out.sort(key=lambda m: (m["ts"], m["rowid"]))
    return out


# ------------------------------------------------------------------------------
# chunking
# ------------------------------------------------------------------------------


def render(msgs: list[dict]) -> str:
    """Mini-transcript; sender label only when the speaker changes."""
    lines, last = [], None
    for m in msgs:
        if m["sender"] != last:
            lines.append(f"{m['sender']}: {m['text']}")
            last = m["sender"]
        else:
            lines.append(m["text"])
    return "\n".join(lines)


def chunk_conversation(msgs, gap_seconds=GAP_SECONDS, max_chars=MAX_CHARS, max_messages=MAX_MESSAGES):
    """Split one conversation's ordered messages into burst-based, size-capped chunks."""
    chunks, cur, cur_chars, prev_ts = [], [], 0, None

    def flush(reason):
        nonlocal cur, cur_chars
        if cur:
            chunks.append({"messages": cur, "split_reason": reason})
            cur, cur_chars = [], 0

    for m in msgs:
        if cur and prev_ts is not None and m["ts"] - prev_ts > gap_seconds:
            flush("gap")
        elif len(cur) >= max_messages:
            flush("max_messages")
        # Cost of appending must be computed AFTER the flushes above: a message that
        # opens a new chunk always pays for its sender prefix.
        cost = len(m["text"]) + 1 + (len(m["sender"]) + 2 if (not cur or cur[-1]["sender"] != m["sender"]) else 0)
        if cur and cur_chars + cost > max_chars:
            flush("max_chars")
            cost = len(m["text"]) + 1 + len(m["sender"]) + 2
        cur.append(m)
        cur_chars += cost
        prev_ts = m["ts"]
    flush("end")
    return chunks


DDL = """
DROP TABLE IF EXISTS chunks;
CREATE TABLE chunks (
    chunk_id         INTEGER PRIMARY KEY,
    conversation_key TEXT    NOT NULL,   -- chat_identifier (merged across chat rows)
    chat_kind        TEXT    NOT NULL,   -- 'group' | '1:1'
    chat_label       TEXT    NOT NULL,   -- human-meaningful thread name
    chat_ids         TEXT    NOT NULL,   -- JSON array of chat.ROWID merged into this conversation
    participants     TEXT    NOT NULL,   -- JSON array of handle.id (excludes me)
    start_ts         REAL    NOT NULL,   -- unix seconds
    end_ts           REAL    NOT NULL,
    start_local      TEXT    NOT NULL,
    end_local        TEXT    NOT NULL,
    n_messages       INTEGER NOT NULL,
    n_chars          INTEGER NOT NULL,
    n_from_me        INTEGER NOT NULL,
    split_reason     TEXT    NOT NULL,   -- why this chunk ended: gap|max_chars|max_messages|end
    message_rowids   TEXT    NOT NULL,   -- JSON array of message.ROWID, for deep-linking to Messages.app
    text             TEXT    NOT NULL    -- the mini-transcript that gets embedded
);
CREATE INDEX chunks_conv ON chunks (conversation_key, start_ts);
CREATE INDEX chunks_time ON chunks (start_ts);
DROP TABLE IF EXISTS meta;
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
"""

INSERT = """INSERT INTO chunks (conversation_key, chat_kind, chat_label, chat_ids, participants,
    start_ts, end_ts, start_local, end_local, n_messages, n_chars, n_from_me, split_reason,
    message_rowids, text) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)"""


def pct(sorted_vals, p):
    if not sorted_vals:
        return 0
    return sorted_vals[min(len(sorted_vals) - 1, int(len(sorted_vals) * p))]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--gap-minutes", type=float, default=GAP_SECONDS / 60)
    ap.add_argument("--max-chars", type=int, default=MAX_CHARS)
    ap.add_argument("--max-messages", type=int, default=MAX_MESSAGES)
    ap.add_argument("--limit-conversations", type=int, default=None)
    ap.add_argument("--out", default=OUT_DB)
    args = ap.parse_args()

    t0 = time.time()
    src = sqlite3.connect(f"file:{SRC_DB}?mode=ro", uri=True)
    src.execute("PRAGMA query_only=1")

    convs = load_conversations(src)
    if args.limit_conversations:
        convs = convs[: args.limit_conversations]
    print(f"{len(convs)} logical conversations "
          f"({sum(1 for c in convs if c['kind']=='group')} group / "
          f"{sum(1 for c in convs if c['kind']=='1:1')} 1:1)", file=sys.stderr)

    if os.path.exists(args.out):
        os.remove(args.out)
    out = sqlite3.connect(args.out)
    out.executescript(DDL)

    st = Stats()
    seen: set[int] = set()
    char_lens, msg_counts, reasons = [], [], {}
    n_chunks = n_group = n_11 = 0
    empty_convs = []

    for i, c in enumerate(convs):
        msgs = extract_messages(src, c, seen, st)
        if not msgs:
            empty_convs.append(c["key"])
            continue
        chunks = chunk_conversation(msgs, args.gap_minutes * 60, args.max_chars, args.max_messages)
        rows = []
        chat_ids = json.dumps(sorted(c["chat_ids"]))
        parts = json.dumps(c["participants"])
        for ch in chunks:
            ms = ch["messages"]
            text = render(ms)
            rows.append((
                c["key"], c["kind"], c["label"], chat_ids, parts,
                ms[0]["ts"], ms[-1]["ts"], local_str(ms[0]["ts"]), local_str(ms[-1]["ts"]),
                len(ms), len(text), sum(1 for m in ms if m["is_from_me"]), ch["split_reason"],
                json.dumps([m["rowid"] for m in ms]), text,
            ))
            char_lens.append(len(text))
            msg_counts.append(len(ms))
            reasons[ch["split_reason"]] = reasons.get(ch["split_reason"], 0) + 1
        out.executemany(INSERT, rows)
        n_chunks += len(rows)
        if c["kind"] == "group":
            n_group += len(rows)
        else:
            n_11 += len(rows)
        if i % 100 == 0:
            out.commit()
            print(f"  [{i}/{len(convs)}] {n_chunks:,} chunks  {time.time()-t0:.0f}s", file=sys.stderr)

    elapsed = time.time() - t0
    char_lens.sort()
    msg_counts.sort()
    meta = {
        "generated_at": datetime.now(timezone.utc).isoformat(),
        "source_db": SRC_DB,
        "gap_seconds": args.gap_minutes * 60,
        "max_chars": args.max_chars,
        "max_messages": args.max_messages,
        "conversation_key": "chat_identifier (chat rows merged)",
        "chunks": n_chunks,
        "messages_chunked": len(seen) - st.no_text - st.dupe_rowids,
        "elapsed_seconds": round(elapsed, 1),
    }
    out.executemany("INSERT OR REPLACE INTO meta VALUES (?,?)", [(k, str(v)) for k, v in meta.items()])
    out.commit()
    out.execute("VACUUM")
    out.close()

    def dist(name, vals):
        print(f"{name:22} min={vals[0]} median={int(statistics.median(vals))} "
              f"p95={pct(vals,0.95)} max={vals[-1]} mean={sum(vals)/len(vals):.1f}")

    print("\n=== chunking run ===")
    print(f"elapsed                {elapsed:.1f}s")
    print(f"candidate rows         {st.rows:,}")
    print(f"  dup ROWID skipped    {st.dupe_rowids}")
    print(f"  no usable text       {st.no_text:,} (of which attachment-only {st.attachment_only:,})")
    print(f"  text column used     {st.text_col_used:,}")
    print(f"  attributedBody used  {st.attributed_used:,}")
    print(f"  fast-fail/slow-ok    {st.fast_fail_slow_ok}")
    print(f"  decode failures      {st.decode_fail}")
    print(f"  sender unresolved    {st.unknown_sender:,}")
    print(f"messages chunked       {sum(msg_counts):,}")
    print(f"chunks                 {n_chunks:,}  (group {n_group:,} / 1:1 {n_11:,})")
    print(f"conversations w/ 0 msg {len(empty_convs)}")
    dist("chunk chars", char_lens)
    dist("messages per chunk", msg_counts)
    print(f"split reasons          {reasons}")
    print(f"output                 {args.out} "
          f"({os.path.getsize(args.out)/1e6:.1f} MB)")


if __name__ == "__main__":
    main()
