# Message Search — SwiftUI menu bar app

Spotlight-style semantic search over your iMessage history. A menu bar icon, a
global hotkey, a floating search popup. It is a pure client of `search_server.py`
(see `README_SERVER.md`, which is the API contract) and it also owns that server's
lifecycle as a child process.

Source lives in `app/`. There is no `.xcodeproj` — only the Xcode **Command Line
Tools** are installed on this machine, so `xcodebuild` is unavailable. The build is
SwiftPM plus a hand-assembled `.app` bundle. This turned out not to block anything:
no entitlements are needed, and the ad-hoc signature `codesign --sign -` provides
requires no certificate and no Xcode signing UI.

---

## 1. Build and run

```sh
cd app

# 1. build + wrap in a .app bundle (release by default)
./package_app.sh                 # -> app/build/Message Search.app
./package_app.sh debug           # debug build instead

# 2. launch it
open "build/Message Search.app"

# or run it in the foreground to watch the logs (server output included):
"build/Message Search.app/Contents/MacOS/MessageSearch"
```

Plain `swift build` / `swift run` also work and behave identically — the app calls
`NSApp.setActivationPolicy(.accessory)` itself rather than relying only on
`LSUIElement`, so even the bare SwiftPM binary is menu-bar-only. `swift run` does not
get an `Info.plist` though, so it falls back to the project path compiled into
`Config.compiledDefaultProjectDir`.

Quit from the menu bar icon → **Quit Message Search**. Quitting terminates the
Python server; there is no orphan left behind.

### Using it

| | |
| --- | --- |
| `⌘⇧Space` | show / hide the popup (also in the menu bar menu) |
| type | search runs 250 ms after you stop typing |
| `↑` / `↓` | move the selection |
| `Return` or click | open that conversation in Messages.app (see §4) |
| `Esc`, `⌘W`, `⌘.` | dismiss |
| click another app | dismiss |

Each row shows `chat_label`, a `GROUP`/`1:1` badge and person icon, `start_local`
reformatted as `Mar 3, 2024 · 4:31 PM`, and a one-line snippet — the first 100
characters of `text` with newlines collapsed to ` / `.

---

## 2. Hotkey mechanism: Carbon `RegisterEventHotKey` — **no extra permission needed**

This was the one real decision. The app uses Carbon's `RegisterEventHotKey`
(`app/Sources/MessageSearch/HotKey.swift`), **not**
`NSEvent.addGlobalMonitorForEvents`.

**You do not need to grant anything in System Settings → Privacy & Security →
Accessibility.** The hotkey works the moment the app launches.

Why:

* `RegisterEventHotKey` asks the window server to *reserve one specific chord* and
  deliver it to this process. That is a narrow enough capability that macOS does not
  gate it behind TCC at all.
* `NSEvent.addGlobalMonitorForEvents(matching: .keyDown)` is a passive tap on *every*
  keystroke system-wide, so it **does** require an Accessibility grant. Worse for a
  locally-built app: the TCC entry is keyed to code identity, so an unsigned/ad-hoc
  bundle tends to need re-granting after rebuilds, and until then the hotkey silently
  does nothing.
* Carbon also fails *loudly* if the chord is already taken — `RegisterEventHotKey`
  returns `eventHotKeyExistsErr` (-9878) and the app shows an alert telling you to
  pick a different one, instead of being mysteriously dead.

The in-popup keys (Escape, arrows, Return) use
`NSEvent.addLocalMonitorForEvents`, which is in-process and also permission-free.
The only reason a local monitor is needed at all is that a single-line SwiftUI
`TextField` would otherwise swallow ↑/↓ to move the insertion point.

### Changing the hotkey

Edit two constants in `app/Sources/MessageSearch/Config.swift` and re-run
`./package_app.sh`:

```swift
static let hotKeyCode: UInt32      = UInt32(kVK_Space)
static let hotKeyModifiers: UInt32 = UInt32(cmdKey | shiftKey)
static let hotKeyDisplay           = "⌘⇧Space"      // cosmetic only
```

`keyCode` is a `Carbon.HIToolbox` virtual key code (`kVK_ANSI_K`, `kVK_F5`, …) —
physical keys, layout-independent. `modifiers` is an OR of `cmdKey`, `shiftKey`,
`optionKey`, `controlKey`.

---

## 3. Backend lifecycle

On launch the app polls `GET /health`. If a server is already answering on
`127.0.0.1:8756` it **adopts** it (and will not kill it on quit). Otherwise it spawns

```
<project>/venv/bin/python3 <project>/search_server.py
```

with `currentDirectoryURL` set to the project root, so the server's relative
`SEARCH_INDEX_DB` default (`./data/search_index.sqlite`) resolves. `/health` is then
polled every 500 ms until `status == "ready"` (~8 s: the port listens immediately but
the model loads on a background thread). The popup shows a spinner and
"Loading the embedding model…" until then, and the menu bar menu shows the same state.

You can type during that window — the request is *held* rather than sent, and runs by
itself the instant the model is ready. (Firing it early would just earn a 503 per
`README_SERVER.md` §3.)

**Paths.** A packaged app's working directory is `/`, so all paths are absolute.
Resolution order: `MSEARCH_PROJECT_DIR` env var → `MSProjectDirectory` in the
bundle's `Info.plist` (written by `package_app.sh` from its own location, so it
follows the project if you move it) → the compiled-in default. If the venv or script
is missing, the popup says so instead of failing silently.

**Shutdown.** `SIGTERM` (uvicorn shuts down gracefully), escalating to `SIGKILL`
after 5 s. Wired to `applicationWillTerminate` and to explicit `SIGINT`/`SIGTERM`
handlers, so Quit, `kill <pid>`, and Ctrl-C during `swift run` all clean up.
`SIGKILL`-ing the app is the one case that can orphan the server, since `SIGKILL`
cannot be caught — `pkill -f search_server.py` if that happens.

---

## 4. Deep linking into Messages.app

Clicking a row (or pressing `Return`) calls `SearchViewModel.activate(_:)` →
`Deeplink.open(_:)`, which brings Messages.app to the front **scrolled to the
matched message**, falling back to the conversation's most recent message when
that message can't be addressed. The popup dismisses itself once Messages has
come up.

### What it opens, and how

**Exactly one URL is opened per click.** `Deeplink.resolve(_:)` picks it:

| result has | URL fired via `NSWorkspace.open` | lands on |
| --- | --- | --- |
| an `anchor_guid` | `sms://open?message-guid=<message.guid>` — e.g. `sms://open?message-guid=61DE3D4E-57F7-409A-A77B-2A4E55DA7A17` | **that message, centred in its thread** |
| no `anchor_guid`, `1:1` | `imessage://<handle>` — e.g. `imessage://+15551234567`, `imessage://a@icloud.com` | bottom of that person's thread |
| no `anchor_guid`, `group` | `sms://open?groupid=<chat_identifier>` — e.g. `sms://open?groupid=chat904519596956091353` | bottom of that group thread |

The message-level URL carries **no thread identifier** — Messages resolves the
owning conversation from the GUID itself, group or `1:1` — which is why one open
suffices and no thread URL needs to accompany it.

The thread-level rows are the original behaviour, kept verbatim as the fallback.
Their addressing key is `conversation_key` from `/search` (README_SERVER.md §3) —
`chat.chat_identifier`, merged across the several `chat` rows one conversation can
span. Two different schemes are needed there because `imessage://` has no way to
name an existing *group* thread.

#### Where `anchor_guid` comes from

The search index stores `message_rowids` (a JSON array of `message.ROWID`), not
GUIDs, and rebuilding it to add a column would mean re-embedding all 77,993
chunks. So `search_server.py` holds a second **read-only** connection on
`data/chat_copy.db` and translates, per query, in one batched lookup: the chunk's
first message ROWID → `message.guid`, exposed as `anchor_guid` on each result
(`/health` reports `message_anchors: true` when that connection is live). If the
first ROWID is gone it tries the next two, then gives up and sends `null`. No
chat DB, no `anchor_guid`, thread-level links — search itself is unaffected.

`anchor_guid` is the chunk's **first** message, which is the one `start_local`
already names in the result row, so the rest of the matched excerpt reads downward
from where you land.

#### `sms://open?message-guid=` — where it came from

Undocumented, like `groupid`. Found as the literal format strings
`sms://open?message-guid=%@` and `&message-guid=%@` in the macOS 14.4 dyld shared
cache (the frameworks aren't on disk as separate binaries any more, so
`strings` on `/System/Volumes/Preboot/Cryptexes/OS/System/Library/dyld/dyld_shared_cache_arm64e*`
is how you find them).

The reassuring part is *who calls it*: `SharedWithYou`, via
`+[SLHighlightPillView openMessagesForMessageGUID:]`. That is the mechanism behind
the user-facing "Shared with You" pills in Safari/News/Music that jump to the
message someone sent you a link in — a shipping, cross-process URL open, not
Messages-internal plumbing. (Tapping a Notification Center banner is the
*internal* path — `UNNotificationContent.userInfo` handled inside Messages — and
has no third-party entry point. `message-guid` is the externally reachable
equivalent.) On the Messages side it lands in
`+[CKUserActivityHandler loadConversationWithMessageGUID:withInlineReplyOverlay:navigationProvider:]`
→ `-[CKChatController scrollToMessageGUID:partIndex:highlight:]`.

Both undocumented schemes are the parts most likely to break on a future macOS. If
`message-guid` breaks, clicks stop scrolling; if `groupid` breaks, the group
fallback degrades to the orange "Couldn't open Messages" row described below.

### Things that do *not* work (all tried and rejected on macOS 14.4)

- `imessage://<chat_identifier>` and `imessage://<chat.guid>` (`iMessage;+;chat…`,
  raw or percent-encoded) → an **empty "New Message" draft**, not the thread.
- `imessage://<handle>,<handle>,…` → opens a `1:1` with the *first* handle only;
  it does not resolve a participant set to an existing group.
- `sms://open?address=<handle>` → ignored. (`imessage://<handle>` already works.)
- **AppleScript.** `Messages.sdef` on this machine exposes only `send`, `login`,
  `logout`, plus read-only `chat`/`participant` properties (`chat`'s `id` *is*
  `chat.guid`, so a thread can be *identified* — just not opened). There is no
  `open` / `select` / `reveal` command, and nothing message-level either.
- **Accessibility / UI scripting** the sidebar or a message bubble. Messages' AX
  tree is effectively opaque here: its window is frequently reported as absent to
  `System Events` and `entire contents` comes back empty. It would also have cost a
  new Accessibility grant and broken on any Messages redesign. Moot now that
  `message-guid` works.
- **Opening the thread URL *and then* the message URL**, so that a dead GUID would
  leave you on the right thread. Implemented, measured, removed. Two opens of
  Messages in quick succession race: in ~16 trials through the app's click path, 2
  left Messages showing an empty **"1 Conversation Selected"** pane instead of the
  conversation. Each URL alone was verified correct for those same results, so it is
  the pairing, not either URL; varying the gap (0–1500 ms) and the `activates` flag
  made it neither reproducible nor absent. A ~12% chance of a visibly broken pane is
  worse than the rare no-op described under *Known limitations*, so the code opens
  one URL and never two.
- **Merging them into one URL.** `message-guid` *does* compose with a thread
  address — both `sms://open?groupid=<id>&message-guid=<guid>` and
  `imessage://<handle>?message-guid=<guid>` navigate and scroll correctly — but with
  an *unknown* GUID both forms no-op **as a whole**: neither degrades to the
  `groupid` or handle it was handed. So merging buys no fallback, only a longer URL.

### Permissions — **nothing new is required**

Because both mechanisms are plain URL opens, the app does **not** trigger a
*"MessageSearch wants to control Messages"* Automation prompt, and does **not**
need an Accessibility grant. There is nothing for you to click through. (This is
the main reason the AppleScript and UI-scripting routes were dropped even as
fallbacks.) Full Disk Access is still only needed by `extract.py`, not by the app.

### Known limitations

- **A GUID Messages can't resolve is a silent no-op.** Verified with a fabricated
  GUID: no dialog, no navigation, the Messages window keeps showing whatever it had.
  This is the one hole in the design — if a message was deleted from Messages *after*
  `data/chat_copy.db` was snapshotted, the click does nothing rather than falling back
  to the thread. It is narrow (the server only ever hands over a GUID it found in that
  snapshot, and a snapshot stale enough to have lost the message is a stale index
  whose *snippet* is wrong too — a re-run-the-pipeline problem), and it is accepted
  knowingly: see the two-step entry above for the alternative that measured worse.
- **Thread-level fallback still lands at the bottom.** Results with `anchor_guid:
  null` behave exactly as the app always did. `start_local` is shown in the row so
  you know what to scroll to; Messages' own ⌘F within the thread gets you there.
- **A conversation split across chat rows resolves to one thread.** Where a
  person has both an SMS and an iMessage `chat` row, `conversation_key` is the
  single shared `chat_identifier`, so Messages picks the conversation for that
  handle — which is what the sidebar shows anyway.
- **Two handles for one contact stay two threads.** If someone texts from both a
  phone number and an email, those are separate conversations in `chat.db` *and*
  in Messages; the deep link opens whichever one the matched chunk came from.
  Verified: `imessage://<email>` and `imessage://<phone>` for the same contact
  land on visibly different threads, each the right one.
- If the index ever contains a conversation with a NULL `chat_identifier`
  (`extract.py` writes `"__chat_<rowid>"`), the *thread-level* link is refused
  rather than fired. Such a row is still openable if it has an `anchor_guid`, since
  the message-level URL doesn't need `chat_identifier` at all. No such row exists
  today.

### Failure handling

`Deeplink.Failure` covers: no usable identifier, an identifier that won't form a
URL, no application registered for the scheme (Messages missing/disabled), and
LaunchServices refusing the open. Every one of them is caught, `NSLog`ged with a
`[MessageSearch/deeplink]` prefix, and rendered as an orange **"Couldn't open
Messages"** row *above* the results — the results stay on screen so you can try
another row. Nothing throws and nothing crashes. Group identifiers are
percent-escaped before going into the query string, so a hostile
`chat_identifier` can't inject extra query parameters.

`anchor_guid` is validated in Swift before it is used — canonical 36-character
uppercase UUID only, checked against `UUID(uuidString:)` — and anything else is
dropped in favour of the thread-level URL rather than escaped and sent, precisely
because a GUID Messages can't resolve is a silent no-op. All 1,588,801 `message.guid`
values in the chat DB match that shape, so the strict check rejects nothing real.

---

## 5. What was actually verified

`MessageSearch --self-test "<query>"` drives the whole app headlessly and exits
non-zero on failure. It exists because synthesising a physical keystroke needs an
Accessibility grant that isn't in place, so instead it injects the real Carbon
`kEventHotKeyPressed` event carrying the registered `EventHotKeyID` into the
application event target — the same event the window server sends — and asserts the
popup appears. It also renders the live SwiftUI hierarchy to PNGs in `$TMPDIR`.

`MessageSearch --deeplink-open <group|1:1|any> "<query>"` is the companion one-shot
mode: it boots headlessly, runs one filtered search, and fires
`SearchViewModel.activate` on the top hit — byte for byte the code path a mouse
click runs — then prints the chosen URL, whether it is message- or thread-level, the
thread-level fallback it would otherwise have used, and the `anchor_guid`, then
exits. It really does bring Messages to the front, so it is deliberately *not* part
of `--self-test`; `--self-test` checks URL *construction* only (all three shapes,
e-mail handles, the participants fallback, the refused `__chat_` key,
query-injection escaping, `resolve(_:)`'s message-over-thread preference, and five
malformed-GUID rejections) without opening anything.

**Verified end-to-end against the real index (77,993 chunks, MPS, model load 7.1 s),
all checks passing** on queries `dinner plans`, `flight information`,
`birthday party`, `dinner reservation`, `concert tickets`, `wedding`:

- server spawned from the venv, `/health` polled to `status == "ready"`
- adopting an already-running server instead of spawning a duplicate
- hotkey registered with `OSStatus == noErr`; injected hotkey event → popup visible,
  key window, text field holding first responder
- loading spinner visible pre-ready; query typed during loading held, then run
  automatically on ready
- real results returned and correctly decoded — `chat_ids` as a real JSON array
  (including the multi-`chat_id` case), snippet single-line and ≤100 chars,
  `start_local` reformatted
- popup grows 58 px → 570 px as results arrive, top edge staying put
- ↑/↓ selection
- Escape (`cancelOperation`) dismisses; losing key focus dismisses
- `LSUIElement` confirmed effective — `lsappinfo` reports `type="UIElement"`,
  i.e. no Dock icon
- quit / `SIGTERM` terminates the child; `pgrep -f search_server.py` finds nothing

**Deep links — four real activations, each cross-checked against the index. All
four landed on the correct thread:**

| # | kind | how the landing was confirmed | verdict |
| --- | --- | --- | --- |
| 1 | group | opened thread displayed a message that the index attributes to exactly the target `conversation_key` / `chat_ids` | correct |
| 2 | group | Messages' thread header text equalled the target's `chat_label` verbatim | correct |
| 3 | `1:1` | Messages' `Conversation ▸ Call …` menu item showed the target handle digit for digit | correct |
| 4 | `1:1` | same check, different conversation | correct |

Two extra shapes were spot-checked by hand and also landed correctly: an
**e-mail-addressed** `1:1` (`imessage://a@icloud.com` — confirmed to be a
*different* thread from the same contact's phone-addressed one, i.e. it is not
silently collapsing to the contact card), and an **SMS-only** `1:1`, where
`imessage://<handle>` still opens the existing green-bubble thread rather than a
blank iMessage draft.

Group deep-linking is therefore **solid, not best-effort**, on macOS 14.4 — with
the honest caveat that it rides an undocumented URL parameter, so it is the piece
most exposed to a future OS change. Both group identifier shapes present in this
index were exercised: `chat<19 digits>` and the bare-hex form.

**Message-level landing — verified by screenshot, not by inference.** Each trial
fired the real click path, then the Messages transcript was captured with
`screencapture -l <windowID>` and the visible bubbles / date separator compared
against what `chat_copy.db` says sits at that GUID:

| dimension | covered |
| --- | --- |
| thread kind | group and `1:1` |
| service | iMessage and SMS (green-bubble) |
| target age | 2022-01 · 2023-06 · 2023-12 · 2024-08 · 2025-06 · 2026-01 — up to ~2.5 years of scrollback above the thread's newest message |
| Messages state | warm (window already open) and **cold** (app quit first — it launches, activates, and still lands on the message) |
| thread shape | dense multi-year group, and a single-message SMS thread |

`22 / 22` single-URL activations landed on the intended message, including 10
consecutive repeats of the two results that had exposed the two-step race. The
`0 / 22` failure count is the reason the two-step was deleted rather than tuned.

**Not verified:**

- **Physically clicking a result row with the mouse.** `--deeplink-open` calls the
  identical `activate(_:)` entry point that `onTapGesture`/`Return` call, but
  synthesising the click itself would need the Accessibility grant this project
  avoids.
- **Either undocumented scheme on any macOS other than 14.4** —
  `sms://open?groupid=` and `sms://open?message-guid=` are both unpublished.
- **The stale-GUID no-op in the wild.** It was reproduced with a *fabricated* GUID
  (confirmed silent no-op), but not by actually deleting an indexed message from
  Messages and then clicking its result.
- **A physically pressed `⌘⇧Space`.** Registration succeeds and the handler chain is
  exercised by event injection, but the window server's key→event translation — the
  last link — could not be tested without an Accessibility grant, which I did not
  make on your behalf. Press it and confirm.
- **The "No matches" empty-results row.** Unreachable in practice: vector KNN always
  returns the *k* nearest neighbours, so an unfiltered `/search` never comes back
  empty. The branch is implemented and would show if `chat_kind`/`since`/`until`
  filters were exposed in the UI.
- The `503`-while-loading error path, for the same reason — the client now holds
  requests until ready, so it only fires in the race where the model dies mid-flight.
- Multi-monitor placement, and behaviour over a full-screen app. The panel sets
  `.canJoinAllSpaces` / `.fullScreenAuxiliary` and positions on the screen containing
  the mouse, but only one display was available.
- Launch-at-login, and any `since`/`until`/`chat_kind` filter UI — neither was in
  scope. `SearchClient.search` already takes those parameters (and percent-encodes
  `chat_kind=1:1` as `1%3A1` per the contract); nothing calls them yet.

---

## 6. Layout

```
app/
  Package.swift                  executable target, macOS 13+
  package_app.sh                 swift build -> .app bundle -> ad-hoc codesign
  Sources/MessageSearch/
    main.swift                   NSApplication bootstrap (not SwiftUI @main — see comment)
    AppDelegate.swift            status item, hotkey wiring, panel show/hide, --self-test
    Config.swift                 all tunables: paths, port, hotkey, geometry, debounce
    HotKey.swift                 Carbon RegisterEventHotKey wrapper + rationale
    ServerManager.swift          child process, adoption, /health poll, teardown
    SearchClient.swift           wire types + async /health and /search
    SearchViewModel.swift        debounce, cancellation, selection, activate()
    Deeplink.swift               sms://open?message-guid= (message-level) with
                                 imessage:// + sms://open?groupid= as the thread-level
                                 fallback; failure cases
    SearchPanel.swift            borderless floating NSPanel, top-anchored resizing
    SearchView.swift             the SwiftUI popup
  build/Message Search.app       build output (gitignored)
```

`.build/` and `build/` are ignored via `app/.gitignore`.
