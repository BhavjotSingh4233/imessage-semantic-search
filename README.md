# iMessage Semantic Search

Search your iMessage history by *meaning*, not exact keywords — from a global-hotkey popup, with results deep-linking back into Messages.app at the exact matched message.

Everything runs locally. No message content is ever sent to a third-party API.

## What it does

Press `⌘⇧Space` anywhere on macOS → a Spotlight-style popup appears → type something like `"made plans to get food"` → get back the actual conversation where you arranged dinner, even if neither of you used the word "food" → click it → Messages.app opens scrolled to that exact message.

## How it works

```
~/Library/Messages/chat.db                  (read-only copy made first)
        │  extract.py + typedstream_decode.py
        │  — decodes attributedBody, since text is NULL on ~87% of rows
        ▼
data/chunks.sqlite                          (conversational chunks, by 45-min gap bursts)
        │  build_index.py
        │  — local embeddings (all-MiniLM-L6-v2), no data leaves the device
        ▼
data/search_index.sqlite                    (sqlite-vec vector index + metadata)
        │  search_server.py
        │  — localhost-only HTTP API (127.0.0.1:8756)
        ▼
app/  (SwiftUI menu bar app, ⌘⇧Space hotkey)
        │  click a result
        ▼
Messages.app, opened via sms://open?message-guid=…
        — scrolled to the exact matched message
```

| Stage | Docs |
|---|---|
| `chat.db` schema, timestamps, `attributedBody` decoding | [`SCHEMA_NOTES.md`](./SCHEMA_NOTES.md) |
| Local search HTTP API (contract for the Swift client) | [`README_SERVER.md`](./README_SERVER.md) |
| Menu bar app, hotkey, deep-linking | [`README_APP.md`](./README_APP.md) |

## Why it's not trivial

- `chat.db`'s schema is undocumented and reverse-engineered, not officially supported by Apple, and can drift between macOS versions.
- The message text you'd expect in the `text` column is `NULL` on ~87% of rows — the real content is in `attributedBody`, encoded in a legacy Apple binary format (`typedstream`), which required a custom decoder.
- Individual texts are too short to embed meaningfully on their own, so messages are grouped into conversational chunks by time-gap bursts before embedding.
- There's no public API to open Messages.app to a specific message — that mechanism (`sms://open?message-guid=`) was found by inspecting Apple's own system binaries.

## Setup

Requires macOS, **Full Disk Access** granted to your terminal (System Settings → Privacy & Security → Full Disk Access), and Python 3.13+ (needs a Python built with SQLite loadable-extension support — see `README_SERVER.md` if you hit `sqlite_vec.load()` errors).

```sh
python3 -m venv venv
./venv/bin/pip install -r requirements.txt   # sentence-transformers, sqlite-vec, fastapi, uvicorn

# 1. Extract + chunk your message history
./venv/bin/python extract.py

# 2. Build the local embedding index (local model, nothing sent anywhere)
./venv/bin/python build_index.py

# 3. Validate search quality from the CLI
./venv/bin/python search_test.py "something you remember texting about"

# 4. Build and run the menu bar app
cd app && ./package_app.sh
open "build/Message Search.app"
```

Press `⌘⇧Space` to search.

## Privacy

- Embeddings are computed **locally** (`all-MiniLM-L6-v2`) — this is a deliberate choice over a higher-quality API-based model, made explicitly because this is personal message content.
- The search server binds to `127.0.0.1` only — never reachable over a network.
- `data/` (raw `chat.db` copies, the chunk store, the vector index) is gitignored and never committed.

## Status

Working end-to-end: extraction, chunking, local embeddings, sqlite-vec storage, CLI search, menu bar app + global hotkey, and message-level deep linking.

Not yet built: a live-sync watcher for new incoming messages (the index is a static snapshot as of the last `build_index.py` run), filter UI for sender/date in the app (the backend already supports it), and auto-launch at login.
