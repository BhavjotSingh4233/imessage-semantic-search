import AppKit
import Foundation

/// Opens Messages.app on the message a search result came from — scrolled to *that
/// message*, not the bottom of the thread — falling back to thread-level when the
/// message can't be addressed.
///
/// **Exactly one URL is opened per click.** Which one depends on whether the result
/// carries a usable `anchor_guid`:
///
/// | have `anchor_guid` | URL | lands on |
/// |---|---|---|
/// | yes | `sms://open?message-guid=<message.guid>` | that message, centred in its thread |
/// | no  | `imessage://<handle>` / `sms://open?groupid=<chat_identifier>` | bottom of the thread (the old behaviour) |
///
/// The message-level URL carries *no* thread identifier — Messages resolves the owning
/// conversation from the GUID itself, for both group and 1:1 — which is what makes one
/// open sufficient. See "Why not both" below for why this is not a two-step.
///
/// ## `sms://open?message-guid=`
///
/// Undocumented, found the same way as `groupid`: as the literal format strings
/// `sms://open?message-guid=%@` and `&message-guid=%@` in the macOS 14.4 dyld shared
/// cache. Notably the *callers* include `SharedWithYou` —
/// `+[SLHighlightPillView openMessagesForMessageGUID:]` builds this exact URL — which is
/// the mechanism behind the user-facing "Shared with You" pills in Safari/News/Music that
/// jump to the message someone sent you a link in. So this is not Messages-internal
/// notification plumbing (which is what tapping a Notification Center banner uses, and
/// which has no third-party entry point); it is an ordinary cross-process URL open, which
/// is why a third-party app can use it at all. On the Messages side it lands in
/// `+[CKUserActivityHandler loadConversationWithMessageGUID:withInlineReplyOverlay:navigationProvider:]`
/// → `-[CKChatController scrollToMessageGUID:partIndex:highlight:]`.
///
/// Verified by hand on 14.4 against real threads: group and 1:1, iMessage and SMS
/// service, targets from 2022 through last week, from a cold Messages launch as well as a
/// warm one, and via the app's own click path — all centred the target message.
///
/// ## Failure mode, and why it's acceptable
///
/// A `message-guid` Messages can't resolve is a **silent no-op**: no dialog, no
/// navigation, the window keeps showing whatever it had. Verified with a fabricated GUID.
///
/// That is the one hole in this design: if the message was deleted from Messages *after*
/// `data/chat_copy.db` was snapshotted, the click does nothing instead of falling back to
/// the thread. It is narrow — the server only ever hands over a GUID it found in that
/// snapshot, and a snapshot stale enough to have lost the message is a stale index whose
/// snippet is wrong too, which is a re-run-the-pipeline problem. It is accepted knowingly,
/// because the alternative measured worse:
///
/// ## Why not both (tried, rejected)
///
/// The obvious belt-and-braces version — open the thread URL, then the message URL a
/// moment later, so a dead GUID leaves you on the right thread — **was implemented and
/// then removed.** Two opens of Messages in quick succession race: in ~16 trials via the
/// app's click path, 2 left Messages showing an empty "1 Conversation Selected" pane
/// instead of the conversation. Each URL alone was verified correct for those very same
/// results, so it is the pairing, not either URL. Varying the gap (0–1500 ms) and the
/// `activates` flag did not make it reproducible *or* make it go away. A ~12% chance of a
/// visibly broken pane is worse than a rare no-op, so: one open, never two.
///
/// Merging them into one URL doesn't work either. `message-guid` *does* compose with a
/// thread address — both `sms://open?groupid=<id>&message-guid=<guid>` and
/// `imessage://<handle>?message-guid=<guid>` navigate and scroll correctly — but with an
/// *unknown* GUID both forms no-op **as a whole**: neither degrades to the `groupid` or
/// handle it was given. So a merged URL buys no fallback, only a longer URL.
///
/// ## `sms://open?groupid=`
///
/// `sms://open?groupid=` is **not** in Apple's published URL-scheme documentation. It was
/// found as a literal format string (`sms://open?groupid=%@`) inside
/// `/System/Applications/Messages.app/Contents/MacOS/Messages` on macOS 14.4 and then
/// verified by hand against real group threads — both the common `chat<19 digits>` shape
/// and the bare-hex `chat_identifier` shape land on the correct existing thread with its
/// full history. Being undocumented, it could change in a future macOS; `openFailed`
/// below is the graceful landing.
///
/// Everything else that was tried does **not** work (all verified on 14.4):
///   * `imessage://<chat_identifier>`  → empty "New Message" draft
///   * `imessage://<chat.guid>` (`iMessage;+;chat…`, raw or percent-encoded) → ignored
///   * `imessage://<handle>,<handle>,…` → opens a 1:1 with the first handle only
///   * `sms://open?address=<handle>` → ignored (only `sms:/open?address=` exists, and the
///     `imessage://` form already works, so 1:1 uses that)
///   * AppleScript: `Messages.sdef` exposes only `send`, `login`, `logout` plus read-only
///     `chat`/`participant` properties. There is no "open"/"select"/"reveal" command, so
///     scripting cannot bring a thread to the front. **No Automation ("… wants to control
///     Messages") consent prompt is therefore introduced by this feature.**
///   * Accessibility/UI scripting: Messages' AX tree is effectively opaque here — its
///     window is frequently reported as absent and `entire contents` comes back empty —
///     so clicking a sidebar row was ruled out. No Accessibility grant is needed either.
enum Deeplink {

    // MARK: - Errors

    enum Failure: LocalizedError, Equatable {
        /// The index has no usable `chat_identifier` for this conversation.
        case noIdentifier(chunkID: Int)
        /// Identifier survived validation but produced something `URL` rejects.
        case badURL(String)
        /// Nothing on this Mac claims the scheme — Messages missing or disabled.
        case noHandler(URL)
        /// LaunchServices refused the open.
        case openFailed(URL, String)

        var errorDescription: String? {
            switch self {
            case .noIdentifier(let id):
                return "This result (chunk \(id)) has no conversation identifier in the "
                     + "index, so there's nothing to open. Rebuilding the index may fix it."
            case .badURL(let s):
                return "Couldn't build a Messages URL from “\(s)”."
            case .noHandler(let url):
                return "Nothing on this Mac handles \(url.scheme ?? "that") URLs — "
                     + "is Messages.app installed?"
            case .openFailed(let url, let why):
                return "Messages wouldn't open \(url.absoluteString): \(why)"
            }
        }
    }

    // MARK: - URL construction (pure — unit-testable, no side effects)

    /// Characters left un-escaped in a group's `groupid` **query value**. Deliberately
    /// strict: real identifiers are `chat` + digits, or bare hex, so nothing is touched —
    /// but anything exotic gets escaped rather than silently ending the query string.
    /// `+` is *not* allowed here: in a query it would decode back to a space.
    private static let groupIDAllowed: CharacterSet = {
        var s = CharacterSet.alphanumerics
        s.insert(charactersIn: "-._~")
        return s
    }()

    /// Characters left un-escaped in a 1:1 handle. `+` and `@` must pass through
    /// literally: `imessage://+13175550123` is the form Messages accepts, and
    /// percent-encoding the `+` breaks it.
    private static let handleAllowed: CharacterSet = {
        var s = CharacterSet.alphanumerics
        s.insert(charactersIn: "-._~+@")
        return s
    }()

    /// The conversation identifier to address.
    ///
    /// `conversation_key` (README_SERVER.md §3) is `chat.chat_identifier`, already merged
    /// across the several `chat` rows one conversation can span (an SMS row plus an
    /// iMessage row for the same person — see SCHEMA_NOTES.md). For `1:1` that value *is*
    /// the handle; for `group` it is the room name. That makes it exactly the right input
    /// for both schemes, and it is already in the search index — which is why this needs
    /// no extra endpoint and no sqlite access from Swift.
    ///
    /// `chat_ids` (bare `chat.ROWID` ints) are useless for addressing Messages and are
    /// kept only for logging. `participants.first` is a fallback for 1:1 in case a future
    /// index has a blank key.
    static func identifier(for result: SearchResult) -> String {
        let key = result.conversation_key.trimmingCharacters(in: .whitespacesAndNewlines)
        // extract.py falls back to "__chat_<rowid>" when chat_identifier is NULL. No such
        // rows exist in the current index, but such a key can't address anything.
        if !key.isEmpty, !key.hasPrefix("__chat_") { return key }
        if !result.isGroup, let first = result.participants.first { return first }
        return ""
    }

    /// The **thread-level** URL: the conversation, opened at its most recent message.
    ///
    /// Kept as the fallback for results with no usable `anchor_guid`, and unchanged from
    /// when it was the only behaviour — `messageURL(for:)` never affects what this returns.
    static func url(for result: SearchResult) -> Result<URL, Failure> {
        let raw = identifier(for: result)
        guard !raw.isEmpty else { return .failure(.noIdentifier(chunkID: result.chunk_id)) }

        let string: String
        if result.isGroup {
            let escaped = raw.addingPercentEncoding(withAllowedCharacters: groupIDAllowed) ?? raw
            string = "sms://open?groupid=\(escaped)"
        } else {
            let escaped = raw.addingPercentEncoding(withAllowedCharacters: handleAllowed) ?? raw
            string = "imessage://\(escaped)"
        }
        guard let url = URL(string: string) else { return .failure(.badURL(string)) }
        return .success(url)
    }

    /// `message.guid` values Messages will accept, and the only shape the chat DB
    /// produces: 36-char canonical uppercase UUID. Anything else is rejected outright
    /// rather than escaped and sent — a `message-guid` Messages can't resolve makes the
    /// whole URL a silent no-op, so a malformed one is worse than none at all.
    private static func isValidMessageGUID(_ s: String) -> Bool {
        guard s.count == 36, UUID(uuidString: s) != nil else { return false }
        // UUID(uuidString:) accepts lowercase; Messages' own GUIDs are uppercase and
        // the lookup is case-sensitive, so don't invent a spelling the DB never had.
        return s == s.uppercased()
    }

    /// The **message-level** URL, or `nil` when this result has no usable anchor.
    ///
    /// `nil` is a normal, expected outcome, not an error: an older server that doesn't
    /// send `anchor_guid`, no `data/chat_copy.db` for the server to resolve against, or a
    /// chunk whose leading messages have been deleted. Callers fall back to `url(for:)`.
    ///
    /// This URL carries *no* thread identifier — Messages resolves the owning conversation
    /// from the GUID itself, group or 1:1 — which is why it can replace the thread URL
    /// outright instead of supplementing it.
    static func messageURL(for result: SearchResult) -> URL? {
        guard let guid = result.anchor_guid?.trimmingCharacters(in: .whitespacesAndNewlines),
              isValidMessageGUID(guid) else { return nil }
        return URL(string: "sms://open?message-guid=\(guid)")
    }

    /// The single URL a click should open, and whether it's message- or thread-level.
    ///
    /// Message-level wins when available. A `noIdentifier` result is *not* fatal here if
    /// we have a GUID: an index row with a blank `chat_identifier` can't be addressed
    /// thread-level, but its `message-guid` still resolves, so the GUID is checked first.
    static func resolve(_ result: SearchResult)
        -> (result: Result<URL, Failure>, isMessageLevel: Bool)
    {
        if let m = messageURL(for: result) { return (.success(m), true) }
        return (url(for: result), false)
    }

    // MARK: - Opening

    /// Fires the deep link. `completion` gets `nil` on success.
    ///
    /// Exactly one `NSWorkspace.open`, message-level when possible and thread-level
    /// otherwise — see the type doc for why this deliberately isn't two opens.
    ///
    /// Async because `NSWorkspace.open(_:configuration:completionHandler:)` is the only
    /// variant that reports *why* an open failed; the completion hands back to the main
    /// actor so callers can touch UI directly.
    @MainActor
    static func open(_ result: SearchResult, completion: @escaping (Failure?) -> Void) {
        let (resolved, isMessageLevel) = resolve(result)
        switch resolved {
        case .failure(let f):
            NSLog("[MessageSearch/deeplink] REFUSED chunk_id=%d: %@",
                  result.chunk_id, f.errorDescription ?? "?")
            completion(f)

        case .success(let url):
            // Checked up front so "Messages.app isn't there" is a clean message rather
            // than a silent no-op (open() reports success for an unhandled scheme on
            // some releases).
            guard NSWorkspace.shared.urlForApplication(toOpen: url) != nil else {
                NSLog("[MessageSearch/deeplink] NO HANDLER for %@", url.absoluteString)
                completion(.noHandler(url))
                return
            }

            let config = NSWorkspace.OpenConfiguration()
            config.activates = true            // bring Messages to the front
            config.addsToRecentItems = false

            NSLog("[MessageSearch/deeplink] opening %@ (%@ chunk_id=%d kind=%@ chat_ids=%@)",
                  url.absoluteString, isMessageLevel ? "message-level" : "thread-level",
                  result.chunk_id, result.chat_kind,
                  result.chat_ids.map(String.init).joined(separator: ","))

            NSWorkspace.shared.open(url, configuration: config) { _, error in
                DispatchQueue.main.async {
                    if let error {
                        NSLog("[MessageSearch/deeplink] FAILED %@: %@",
                              url.absoluteString, error.localizedDescription)
                        completion(.openFailed(url, error.localizedDescription))
                    } else {
                        completion(nil)
                    }
                }
            }
        }
    }
}
