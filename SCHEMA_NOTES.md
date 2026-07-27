# iMessage `chat.db` Schema Notes

Observed empirically on **2026-07-26**, macOS (Darwin 23.4.0), SQLite 3.43.2.
All findings below come from an actual read of this machine's database — nothing is
assumed from documentation.

- **Source (never written to):** `~/Library/Messages/chat.db` — 1,815,998,464 bytes (~1.73 GB), `journal_mode=wal`
- **Working copy:** `./data/chat_copy.db` (+ `-wal`, `-shm` copied, then `wal_checkpoint(TRUNCATE)` applied → copy is self-contained). `PRAGMA integrity_check` = `ok`.
- `data/` is gitignored. This is unredacted personal PII; it must never be committed.

## Scale

| Thing | Count |
|---|---|
| `message` rows | 1,588,801 |
| `chat` rows | 1,385 (606 group, 779 one-to-one) |
| `handle` rows | 1,345 (1,168 distinct identifiers) |
| `attachment` rows | 76,014 |
| `chat_message_join` rows | 1,460,831 |
| `chat_handle_join` rows | 3,662 |
| Date span | 2018-06-01 → 2026-07-26 |

**Indexable corpus funnel:**

| Filter | Remaining |
|---|---|
| all messages | 1,588,801 |
| `item_type = 0` (drop join/leave/rename events) | 1,582,363 |
| `AND associated_message_type = 0` (drop tapbacks/edits) | 1,552,726 |
| `AND` has a text source (`text` or `attributedBody`) | 1,552,002 |
| `AND` reachable via `chat_message_join` | **1,428,732** |

Plan for ~1.43 M embeddable messages.

## Timestamp conversion — CONFIRMED nanoseconds

`message.date` (and `date_read`, `date_delivered`, `date_played`, `date_edited`,
`date_retracted`, plus `chat_message_join.message_date`) are **nanoseconds since the
Apple/Core Data epoch 2001-01-01 00:00:00 UTC**.

```
unix_seconds = date / 1000000000 + 978307200
```

SQL:

```sql
datetime(date/1000000000 + 978307200, 'unixepoch', 'localtime')
```

Python:

```python
from datetime import datetime, timezone
dt = datetime.fromtimestamp(date / 1e9 + 978307200, timezone.utc)
```

Verified: raw `MAX(date) = 806804302410559360` → `2026-07-26 17:18:22` local, which
matched wall-clock time at inspection (17:35). `MIN(date) = 549556898971800064` →
`2018-06-01 07:41:38`.

**No mixed scales on this database.** All 1,588,801 rows are nanosecond-scale
(`>= 1e11`); zero rows are legacy second-scale, and zero `date_read` values are
second-scale. Still, a defensive reader should branch on magnitude
(`if date < 1e11: seconds else: nanoseconds`) because older macOS versions did store
seconds and a restored-from-backup database could contain both.

Two gotchas hit during inspection:

- `date = 0` is used as "unset" for `date_read` / `date_delivered`; filter `> 0` before converting.
- Comparing a raw `date` integer against `strftime('%s', ...)` **silently returns no
  rows** — SQLite sorts INTEGER before TEXT, so `int > text` is always false. Either
  `CAST(strftime(...) AS INTEGER)` or convert the other direction.

## `text` vs `attributedBody` — much worse than "sometimes"

This is the single most important finding. **`text` is NULL for 87% of all messages.**

| | Count | Share |
|---|---|---|
| `text` populated and non-blank | 200,701 | 12.6% |
| `text` NULL | 1,388,067 | 87.4% |
| `attributedBody` present | 1,581,639 | 99.6% |
| **`text` blank/NULL, `attributedBody` the only source** | **1,380,938** | **86.9%** |
| neither source | 7,162 | 0.5% |

By year, `text` is a minority in *every* year — this is not a "modern macOS only"
problem:

| Year | total | `text` ok | `attributedBody` only |
|---|---|---|---|
| 2021 | 29,526 | 6,812 | 22,629 |
| 2022 | 290,565 | 56,130 | 233,364 |
| 2023 | 471,828 | 57,075 | 414,091 |
| 2024 | 307,317 | 34,895 | 271,801 |
| 2025 | 309,025 | 16,278 | 292,023 |
| 2026 | 176,894 | 29,511 | 146,636 |

Strongest correlate is CloudKit sync state, not age:

| `ck_sync_state` | total | `text` NULL |
|---|---|---|
| 1 (synced) | 1,557,901 | 1,382,517 (89%) |
| 0 (local, not yet synced) | 30,900 | 5,550 (18%) |

Practical reading: Messages writes `text` when a message is first inserted locally,
and CloudKit sync/dedup rewrites the row keeping only `attributedBody`. Even the last
30 days is 22% `attributedBody`-only. **Decoding `attributedBody` is mandatory, not an
edge case.** A `text`-only pipeline would silently lose ~87% of the corpus.

### Encoding: typedstream, NOT a binary plist

`attributedBody` is an `NSAttributedString` serialized with the **legacy NSArchiver
`typedstream`** format. Magic bytes are `04 0B` + `streamtyped`
(`040B73747265616D7479706564`), present on **100% of 1,581,639 non-null blobs** — zero
exceptions.

This means **`plistlib` / `biplist` will not work.** Those parse `bplist00` binary
property lists; this is a different, older format. Options:

1. `pip install pytypedstream` (module `typedstream`) — a real parser, also gives access
   to attribute runs (link ranges, mentions). Not currently installed.
2. `typedstream` extraction as vendored in `imessage-exporter` / `imessage_reader`.
3. A ~25-line targeted extractor (what was used to validate here): confirm the
   `streamtyped` magic, find the `NSString` class token, skip to the `+` marker, then
   read a typedstream varint length (single byte; `0x81` → uint16-LE, `0x82` →
   uint24-LE) and UTF-8 decode that many bytes.

**Validated:** option 3 was checked against the 20,000 most recent rows where *both*
`text` and `attributedBody` exist (ground truth) → **20,000/20,000 exact string match,
0 mismatches, 0 failures.** On the 20,000 most recent `attributedBody`-only rows it
recovered non-empty text for 19,998 (99.99%); recovered lengths min 1 / p50 20 / p95 66
/ max 1340 chars.

Recommendation: use `pytypedstream` for correctness and attribute-run access; keep the
minimal extractor as a fast path / fallback. Read text as
`COALESCE(NULLIF(TRIM(text),''), decode(attributedBody))`.

## Tables that matter

Of the 17 tables present, only 7 are relevant:

```
message  handle  chat  chat_message_join  chat_handle_join  attachment  message_attachment_join
```

Ignore: `_SqliteDatabaseProperties`, `kvtable`, `deleted_messages`,
`sync_deleted_*`, `message_processing_task`, `recoverable_message_part`,
`unsynced_removed_recoverable_messages`. `chat_recoverable_message_join` (14,405 rows)
holds recently-deleted messages still in the 30-day recovery window — probably skip.

### `message` — columns that matter

| Column | Notes |
|---|---|
| `ROWID` | PK, stable — use as the embedding key |
| `guid` | unique, stable across devices; better for cross-device dedup |
| `text` | **NULL 87% of the time** — see above |
| `attributedBody` | BLOB, typedstream; primary text source |
| `date` | ns since 2001-01-01 |
| `date_read`, `date_delivered`, `date_edited`, `date_retracted` | same epoch; `0` = unset. 3,179 rows have `date_edited > 0`; 0 retracted |
| `is_from_me` | 731,310 sent / 857,491 received |
| `handle_id` | FK → `handle.ROWID`. **`0` for 491,170 of 731,310 outgoing messages** — do NOT rely on it to identify the counterparty; resolve via the chat instead |
| `cache_has_attachments` | maintained by trigger on `message_attachment_join` |
| `item_type` | `0` = real message (1,582,363). `1` = participant added (5,325), `2` = rename (442), `3`–`6` = other system events |
| `associated_message_type` | `0` = normal (1,559,164). `2000`–`2005` = tapbacks added (16,838 are `2000` "loved"), `3000`+ = tapbacks removed, `2`/`3` = edit/unsend markers. Filter these out of the corpus but they're useful signal |
| `associated_message_guid` | → the `guid` of the message being reacted to |
| `reply_to_guid`, `thread_originator_guid`, `thread_originator_part` | inline reply threading |
| `balloon_bundle_id` | NULL for 1,576,474 plain messages. `com.apple.messages.URLBalloonProvider` (8,454) = link previews whose real content lives in `payload_data`, not text |
| `payload_data`, `message_summary_info` | BLOBs (app payloads, edit history) — plists here, unlike `attributedBody` |
| `service` | `iMessage` 1,584,854 / `SMS` 3,947 |
| `subject` | rarely used but concatenate it ahead of body when present |
| `is_system_message`, `is_empty`, `is_spam` | extra filters |

Newer-macOS columns present on this DB (absent on older versions — guard with
`PRAGMA table_info` if the code must be portable): `is_stewie`, `is_sos`,
`is_critical`, `bia_reference_id`, `is_kt_verified`, `fallback_hash`, `part_count`,
`date_retracted`, `date_edited`, `syndication_ranges`.

### `handle`

```sql
CREATE TABLE handle (ROWID INTEGER PRIMARY KEY AUTOINCREMENT UNIQUE, id TEXT NOT NULL,
  country TEXT, service TEXT NOT NULL, uncanonicalized_id TEXT,
  person_centric_id TEXT, UNIQUE (id, service));
```

`id` is an E.164 phone number (1,146 rows), an email (107), or a shortcode/alias (92).
**`UNIQUE(id, service)` means one person yields several `handle` rows** — 153
identifiers have 2 handle rows and 12 have 3 (same number across `iMessage` / `SMS` /
`RCS`; note `RCS` appears as a service on this DB). Deduplicate on `handle.id`, not
`handle.ROWID`, when grouping by person. `country` casing is inconsistent (`US` and
`us` both occur). `person_centric_id` is mostly empty here, so it can't be relied on
for identity merging.

### `chat`, and distinguishing group vs 1:1

```sql
CREATE TABLE chat (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, guid TEXT UNIQUE NOT NULL,
  style INTEGER, state INTEGER, chat_identifier TEXT, service_name TEXT, room_name TEXT,
  display_name TEXT, group_id TEXT, is_archived INTEGER DEFAULT 0, ...);
```

**`chat.style` is the reliable discriminator:**

- `style = 45` → one-to-one (779 chats)
- `style = 43` → group (606 chats)

Cross-checked against participant counts from `chat_handle_join`:

| `style` | participants | chats |
|---|---|---|
| 43 (group) | 2+ | 606 |
| 45 (1:1) | 1 | 773 |
| 45 (1:1) | 2+ | 6 |

So `style` and participant count agree except for 6 stale/merged 1:1 rows. All 606
groups have ≥2 participants; group sizes run up to 28. 8 chats have zero participants
(empty `chat_handle_join`) — likely emptied groups. `display_name` is set only for named
groups. Prefer `style` and treat participant count as a secondary check.

Also: **the same conversation is often split across multiple `chat` rows** (99
`chat_identifier`s map to 2 chats, 5 map to 3) — typically an iMessage chat plus an SMS
chat with the same person. Group by `chat_identifier` (or `room_name` for groups) if you
want one logical thread per person.

### Join topology

```
handle ──< chat_handle_join >── chat ──< chat_message_join >── message
                                                                  │
                                                    message_attachment_join
                                                                  │
                                                             attachment
```

- `chat_handle_join(chat_id, handle_id)` — participants of a chat. `UNIQUE(chat_id, handle_id)`.
- `chat_message_join(chat_id, message_id, message_date)` — PK `(chat_id, message_id)`.
  `message_date` is a denormalized copy of `message.date`, kept in sync by a trigger, and
  there is a covering index `(chat_id, message_date, message_id)` — use it for
  time-ordered per-chat paging instead of joining back to `message` for the sort.

Caveats found:

- **127,981 messages (8%) are not in `chat_message_join` at all.** 14,405 are in
  `chat_recoverable_message_join` (recently deleted); the remainder are orphans with no
  chat. They cannot be attributed to a conversation. Use an inner join and accept the
  loss, or index them chat-less.
- 10 messages appear in more than one chat (9 in two, 1 in three) — an inner join will
  duplicate them. Deduplicate on `message.ROWID` when building the corpus.

### Canonical query (verified to run)

```sql
SELECT m.ROWID,
       m.guid,
       datetime(m.date/1000000000 + 978307200, 'unixepoch', 'localtime') AS sent_at,
       CASE c.style WHEN 43 THEN 'group' WHEN 45 THEN '1:1' END AS chat_kind,
       c.ROWID          AS chat_id,
       c.chat_identifier,
       c.display_name   AS group_name,
       m.is_from_me,
       h.id             AS sender_handle,   -- NULL when is_from_me = 1
       m.text,
       m.attributedBody,
       m.cache_has_attachments
FROM message m
JOIN chat_message_join j ON j.message_id = m.ROWID
JOIN chat c              ON c.ROWID = j.chat_id
LEFT JOIN handle h       ON h.ROWID = m.handle_id
WHERE m.item_type = 0
  AND m.associated_message_type = 0
  AND (m.text IS NOT NULL AND TRIM(m.text) <> '' OR m.attributedBody IS NOT NULL)
ORDER BY m.date DESC;
```

Resolve sender as: `is_from_me = 1` → "me"; otherwise `h.id`, falling back to the
chat's single participant for 1:1 chats when `handle_id = 0`.

### `attachment`

76,014 rows. `filename` is a path under `~/Library/Messages/Attachments/`; `mime_type`
is NULL for 11,852 rows so sniff by `uti`/extension. Top types: `image/jpeg` 25,777,
`image/heic` 17,679, `image/png` 14,537, `video/quicktime` 4,803, `application/pdf` 431.
`created_date` / `start_date` use the same ns-since-2001 epoch. Out of scope for
text search, but `transfer_name` is a usable weak text signal.

## Access requirements

Reading `~/Library/Messages/chat.db` requires **Full Disk Access** (TCC) for the process
doing the reading. On this machine it was already granted to the invoking terminal, so
`test -r` and `sqlite3 .tables` both succeeded with no error. If a different terminal or
a packaged app runs this later, it will fail with `unable to open database file` /
`Operation not permitted` and must be added under
System Settings → Privacy & Security → Full Disk Access. This cannot be scripted around
(`sudo` and `chmod` do not help).

## Implications for the indexer (step 2+)

1. Always work off a copy; open the original read-only at most (`file:...?mode=ro`, or immutable) and never write to it.
2. `attributedBody` decoding is on the critical path for ~87% of rows — build and test it first.
3. Filter `item_type = 0 AND associated_message_type = 0`; consider folding tapbacks in as metadata on their target message via `associated_message_guid`.
4. Deduplicate on `message.ROWID`; group people by `handle.id` and threads by `chat_identifier`.
5. `chat_message_join.message_date` + its covering index is the cheap way to walk a chat chronologically for context windows / chunking.
6. Expect ~1.43 M embeddable messages, median ~20 characters — most messages are far too short to embed alone. Chunking will need to group consecutive messages within a chat into conversational windows.

## Disk space warning

The volume is at 99% capacity with **~2.8 GB free** after the 1.73 GB copy was made.
Embeddings for 1.43 M chunks will not fit at full dimensionality (e.g. 1536-dim float32
≈ 8.8 GB). Either free space, store on an external volume, use a smaller/quantized
model, or chunk aggressively so the vector count is far below the message count.
