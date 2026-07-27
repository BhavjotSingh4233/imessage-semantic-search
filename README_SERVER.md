# `search_server.py` — local search API (Swift ↔ Python contract)

Localhost-only HTTP server that owns the embedding model and the sqlite-vec
index. The SwiftUI menu bar app is a pure client: it never opens
`data/search_index.sqlite` itself.

**This document is the contract.** Field names, types and semantics below are
what the Swift client should be written against.

---

## 1. Running it

```sh
# canonical
./venv/bin/python search_server.py

# non-default port
SEARCH_SERVER_PORT=9000 ./venv/bin/python search_server.py

# equivalent, via uvicorn CLI (host/port must be given explicitly)
./venv/bin/uvicorn search_server:app --host 127.0.0.1 --port 8756
```

| env var             | default                     | meaning                          |
| ------------------- | --------------------------- | -------------------------------- |
| `SEARCH_SERVER_PORT`| `8756`                      | TCP port                         |
| `SEARCH_INDEX_DB`   | `./data/search_index.sqlite`| index file                       |

### Localhost-only

The bind address is **hardcoded to `127.0.0.1`** and is deliberately *not*
configurable — not by env var, not by flag. This server exposes an entire
private iMessage history with no authentication; it must never be reachable
from the network. If you invoke uvicorn directly, always pass
`--host 127.0.0.1`. Never `0.0.0.0`, never `::`.

There is no auth, no CORS allowance, and no TLS. Security rests entirely on the
loopback bind.

### Startup behaviour (matters for the Swift launch strategy)

The HTTP port is listening **before** the model is loaded. The index opens
synchronously in ~0.06 s; the `all-MiniLM-L6-v2` model then loads on a
background thread and takes **~7–8 s** (MPS, model already in the HuggingFace
cache), including a warm-up encode.

So:

* `/health` answers immediately and reports `"status": "loading"` until ready.
* `/search` returns **503** while loading, with
  `{"detail": "model still loading; poll /health until status=ready"}`.

Recommended client behaviour: launch the server eagerly (at login or when the
menu bar app starts), poll `/health` every ~500 ms, and enable the search field
when `status == "ready"`. Launching lazily on first hotkey press would put a
~8 s stall in front of the user's first query.

Warm query latency once ready: ~60–100 ms typical (unfiltered or filtered),
rising to ~450 ms in the worst case where a very selective filter forces the
exact-scan fallback (see §4).

Shut down with `SIGINT`/`SIGTERM` (uvicorn closes the sqlite connection in its
lifespan teardown).

---

## 2. `GET /health`

No parameters. Returns `200` normally, `503` if the model failed to load
(`status == "error"`, `error` holds the message).

```jsonc
{
  "status": "ready",              // "loading" | "ready" | "error"
  "model": "all-MiniLM-L6-v2",
  "model_loaded": true,
  "device": "mps",                // "mps" | "cpu"
  "embedding_dim": 384,
  "index_path": "/Users/…/data/search_index.sqlite",
  "index_chunks": 77993,          // rows in `chunks`
  "index_vectors": 77993,         // rows in `vec_chunks`
  "index_built_at": "2026-07-26T18:36:49-0700",
  "message_anchors": true,        // false => every anchor_guid is null (§3)
  "uptime_seconds": 12.47,
  "model_load_seconds": 6.92,     // null until loaded
  "port": 8756,
  "error": null                   // string when status == "error"
}
```

`status` is the only field a client must branch on. `model_load_seconds` is
`null` while `status == "loading"`.

---

## 3. `GET /search`

### Query parameters

| param       | type   | required | default | notes                                            |
| ----------- | ------ | -------- | ------- | ------------------------------------------------ |
| `q`         | string | yes      | —       | search text, min length 1, must not be blank     |
| `k`         | int    | no       | `10`    | max results, `1 ≤ k ≤ 100`                       |
| `chat_kind` | string | no       | —       | exactly `"group"` or `"1:1"` (note the colon)    |
| `since`     | string | no       | —       | lower bound, inclusive, on `start_ts`            |
| `until`     | string | no       | —       | upper bound, inclusive, on `start_ts`            |

#### `since` / `until` format

Both accept **either** unix epoch seconds **or** ISO 8601:

| example                       | interpreted as                              |
| ----------------------------- | ------------------------------------------- |
| `1735689600` / `1735689600.5` | unix epoch seconds (UTC-based, as always)   |
| `2025-01-01`                  | date only, local midnight (see widening)    |
| `2025-01-01T14:30:00`         | local time (machine's timezone)             |
| `2025-01-01 14:30:00`         | same; a space instead of `T` is accepted    |
| `2025-01-01T14:30:00-08:00`   | explicit offset, honoured as given          |
| `2025-01-01T22:30:00Z`        | `Z` accepted, treated as `+00:00`           |

A value **without** an explicit offset is interpreted in the machine's local
timezone — the same wall clock as the `start_local`/`end_local` response
fields.

**Date-only widening:** a bare `YYYY-MM-DD` is 00:00:00 local for `since`, but
for `until` it is widened to 23:59:59.999999 of that day. So
`since=2025-03-01&until=2025-03-31` covers all of March inclusive, which is
what a date-range picker in the UI will want.

Both bounds filter on `start_ts` (the chunk's first message). A chunk that
starts just before `until` and ends after it is still included.

### Response — `200`

A **JSON array** (not an envelope object), ordered by descending `similarity`,
length `0 … k`:

```json
[
  {
    "chunk_id": 75830,
    "similarity": 0.657102,
    "chat_label": "Group: +19257911746, someone@icloud.com",
    "chat_kind": "group",
    "chat_ids": [15],
    "conversation_key": "chat904519596956091353",
    "participants": ["+19257911746", "someone@icloud.com"],
    "start_local": "2024-06-02 16:31:05",
    "end_local": "2024-06-02 16:31:41",
    "n_messages": 2,
    "text": "Alice: are we doing dinner tonight\nMe: yeah 7pm works",
    "anchor_guid": "61DE3D4E-57F7-409A-A77B-2A4E55DA7A17"
  }
]
```

| field         | type            | notes                                                                                                        |
| ------------- | --------------- | ------------------------------------------------------------------------------------------------------------ |
| `chunk_id`    | int             | primary key in `chunks`; stable across queries, not across index rebuilds                                    |
| `similarity`  | float           | `1 − cosine_distance`, rounded to 6 dp. Higher is better. Practically ~0.2 (weak) to ~0.8 (strong)            |
| `chat_label`  | string          | display name for the conversation; a handle for 1:1, `"Group: …"` for groups. Not unique                      |
| `chat_kind`   | string          | `"group"` or `"1:1"`                                                                                          |
| `chat_ids`    | array of int    | **parsed JSON array** of underlying `chat.ROWID`s from `chat.db` — usually one element, more when a conversation spans several chat rows. Diagnostic only: a bare ROWID cannot address Messages.app |
| `conversation_key` | string     | `chat.chat_identifier`, already merged across those chat rows. **This is the deep-link key** — the handle (`"+15551234567"`, `"a@icloud.com"`) for `1:1`, the room name (`"chat904…"`, or bare hex) for `group`. Never empty in the current index |
| `participants`| array of string | phone numbers / emails, excluding the account owner                                                            |
| `start_local` | string          | `"YYYY-MM-DD HH:MM:SS"`, local time, **no timezone suffix, no `T`** — first message in chunk                   |
| `end_local`   | string          | same format — last message in chunk                                                                           |
| `n_messages`  | int             | messages in this chunk                                                                                        |
| `text`        | string          | the chunk body: `"Sender: message"` lines joined by `\n`. Multi-line. This is the searched text                |
| `anchor_guid` | string or null  | `message.guid` of the chunk's **first** message — the **message-level** deep-link key, used as `sms://open?message-guid=<guid>`. `null` whenever it couldn't be resolved (no chat DB, or the message is gone), in which case the client falls back to `conversation_key` |

### Deep-linking note (why there is no `/chat/{rowid}` endpoint)

The Swift client opens Messages.app straight from these two fields — `anchor_guid`
when present (`sms://open?message-guid=<guid>`, which scrolls to that message),
otherwise `conversation_key` (`imessage://<handle>` for `1:1`,
`sms://open?groupid=<identifier>` for `group`, which land at the bottom of the
thread). See `app/Sources/MessageSearch/Deeplink.swift`, which documents both
undocumented schemes and what was tried and rejected.

The thread-level schemes want `chat_identifier`, **not** `chat.guid` and not
`chat.ROWID`, and `chunks.conversation_key` already *is* that value — `extract.py`
merges chat rows on it. So the field was added to `/search` rather than adding an
endpoint that would cost a second round trip per click. The invariant holds: Swift
still never opens sqlite itself.

`anchor_guid` is the one thing the index cannot supply directly: `chunks` stores
`message_rowids`, not GUIDs, and adding a column would mean re-embedding all 77,993
chunks (`build_index.py` skips rows already in `embed_state`). So the server keeps a
second **read-only** connection on `data/chat_copy.db` (`SEARCH_CHAT_DB` to
override) and does the translation per query, in one batched
`SELECT ROWID, guid FROM message WHERE ROWID IN (…)` covering the whole result page.
Up to `ANCHOR_CANDIDATES = 3` leading ROWIDs per chunk are tried, so a chunk whose
first message was deleted still anchors on its second. That connection is
**optional**: if `data/chat_copy.db` is absent, unreadable, or not a chat DB, the
server logs it once, `/health` reports `"message_anchors": false`, every
`anchor_guid` comes back `null`, and search is otherwise unaffected.

Edge case the client guards: `extract.py` writes `"__chat_<rowid>"` when
`chat_identifier` is NULL. No such rows exist in the current index; if one ever
appears the client refuses to open it thread-level rather than launching a bogus
URL — though it *is* still openable if it has an `anchor_guid`, since the
message-level URL needs no `chat_identifier`.

Note `chat_ids` and `participants` are stored in sqlite as JSON-encoded TEXT
but are returned as **real JSON arrays** — the client does not need to parse
strings. `similarity` is derived (`1 − distance`); no `distance` field is
exposed.

`start_ts` / `end_ts` (the epoch floats behind the filters) are intentionally
not in the response; `start_local`/`end_local` are what the UI displays. Say so
now if Swift needs the epoch values.

### Errors

| status | when                                                                              | body                                        |
| ------ | --------------------------------------------------------------------------------- | ------------------------------------------- |
| `422`  | missing `q`, `k` out of `1…100`, non-integer `k` (FastAPI validation)             | FastAPI's validation-error object           |
| `400`  | blank `q`, bad `chat_kind`, unparseable `since`/`until`, `since > until`          | `{"detail": "…human readable…"}`            |
| `503`  | model still loading, or model failed to load                                      | `{"detail": "…"}`                           |

An empty array is a normal `200`: it means nothing matched the filters, not an
error.

---

## 4. Filtering semantics (why the code over-fetches)

`vec0` applies its `k` limit **before** any joined `WHERE`, so
`WHERE embedding MATCH ? AND k = 10 AND chat_kind = 'group'` would take the
global top-10 and *then* drop the non-group rows — usually returning far fewer
than 10, sometimes zero, even when excellent matches exist.

The server therefore, when any filter is present:

1. runs KNN with `k = 200` candidates and applies the filter in SQL, then
   truncates to the requested `k`;
2. if that yields fewer than `k` rows, retries with `k = 4096` (sqlite-vec
   rejects `k > 4096` outright — it is a hard library limit);
3. if it *still* yields fewer than `k`, falls back to an exact
   `vec_distance_cosine` scan over just the filtered subset. This only triggers
   for very selective filters, so the subset is small and the scan is cheap.

vec0's KNN is itself an exact linear scan, so ranking is exact on every path —
the fallback changes cost, never result order. Measured: ~60–100 ms when step 1
suffices (the common case), ~180–300 ms when step 2 runs, ~450 ms when step 3
runs.

Consequence for the client: a filtered query returning fewer than `k` rows
means the corpus genuinely has that few matches in range, not that the search
gave up.

---

## 5. Verified examples

```sh
curl -s 'http://127.0.0.1:8756/health'
curl -s 'http://127.0.0.1:8756/search?q=dinner%20plans&k=10'
curl -s 'http://127.0.0.1:8756/search?q=dinner%20plans&k=10&chat_kind=group'
curl -s 'http://127.0.0.1:8756/search?q=flight%20information&k=10&since=2025-01-01'
curl -s 'http://127.0.0.1:8756/search?q=flight%20information&k=10&since=2021-06-01&until=2021-08-31&chat_kind=group'
```

`chat_kind=1:1` must be URL-encoded as `chat_kind=1%3A1`.

## 6. Concurrency

One sqlite connection and one model, guarded by a single mutex, so searches
serialize. That is intentional: one interactive user, one query at a time.
Swift should cancel/ignore superseded in-flight requests when the user keeps
typing rather than expecting server-side parallelism.
