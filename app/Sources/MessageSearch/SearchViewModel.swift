import Foundation
import Combine

@MainActor
final class SearchViewModel: ObservableObject {

    @Published var query: String = "" { didSet { if query != oldValue { scheduleSearch() } } }
    @Published private(set) var results: [SearchResult] = []
    @Published private(set) var isSearching = false
    @Published private(set) var errorMessage: String?
    /// True once a query has actually completed, so we can distinguish
    /// "nothing typed yet" from "typed something, zero matches".
    @Published private(set) var hasSearched = false
    @Published var selection: Int = 0
    /// Bumped every time the popup is shown; the view uses it to (re)take focus.
    @Published private(set) var focusToken = 0
    /// Set when a deep link couldn't be opened. Shown above the results, which stay
    /// on screen — a failed jump shouldn't destroy the search you just ran.
    @Published private(set) var deeplinkError: String?

    /// Called after Messages was successfully brought up, so the popup can dismiss.
    /// Wired by AppDelegate; the view model deliberately doesn't know about windows.
    var onDidOpenConversation: (() -> Void)?

    let server: ServerManager
    private let client = SearchClient()
    private var searchTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    init(server: ServerManager) {
        self.server = server
        // If the model becomes ready while the popup is open with text already typed,
        // run the held query automatically.
        //
        // `.receive(on: RunLoop.main)` is load-bearing, not decoration: `@Published`
        // publishes in `willSet`, so a sink attached directly would run while
        // `server.state` still held the *old* value — and `scheduleSearch()` reads
        // `server.state.isReady`, so it would bail out again and the query would never
        // run. Hopping the runloop lets the property settle first.
        server.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                MainActor.assumeIsolated {
                    guard let self, state.isReady, !self.query.isEmpty, self.results.isEmpty
                    else { return }
                    self.scheduleSearch()
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Popup lifecycle

    func popupWillShow() {
        focusToken += 1
    }

    func reset() {
        searchTask?.cancel()
        searchTask = nil
        query = ""
        results = []
        errorMessage = nil
        deeplinkError = nil
        isSearching = false
        hasSearched = false
        selection = 0
    }

    // MARK: - Debounced search
    //
    // README_SERVER.md §6: the server serializes searches behind one mutex, so the
    // client must cancel superseded requests rather than pile them up. Each keystroke
    // cancels the previous Task, which both cancels the debounce sleep and the
    // in-flight URLSession call.

    private func scheduleSearch() {
        searchTask?.cancel()

        deeplinkError = nil

        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            results = []
            errorMessage = nil
            isSearching = false
            hasSearched = false
            selection = 0
            return
        }

        // The backend returns 503 until the model is ready (README_SERVER.md §3). Rather
        // than fire a request we know will fail, hold off: the `server.$state` sink above
        // re-runs this the moment status flips to ready. The 503 branch in SearchClient
        // still matters for the race where the model dies after we've started a request.
        guard server.state.isReady else {
            isSearching = false
            errorMessage = nil
            return
        }

        searchTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: Config.debounce)
            if Task.isCancelled { return }

            self.isSearching = true
            self.errorMessage = nil
            do {
                let hits = try await self.client.search(q: q, k: Config.resultCount)
                if Task.isCancelled { return }
                self.results = hits
                self.selection = hits.isEmpty ? 0 : 0
                self.hasSearched = true
                self.errorMessage = nil
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                self.results = []
                self.hasSearched = true
                self.errorMessage = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
            }
            self.isSearching = false
        }
    }

    // MARK: - Keyboard navigation

    func moveSelection(by delta: Int) {
        guard !results.isEmpty else { return }
        selection = min(max(selection + delta, 0), results.count - 1)
    }

    func activateSelection() {
        guard results.indices.contains(selection) else { return }
        activate(results[selection])
    }

    // MARK: - Opening the conversation in Messages
    //
    // Requirement 5. `Deeplink` owns the URL shapes and the reasoning behind them;
    // this is only the UI-facing plumbing. Note the deep link jumps to the *thread*,
    // not to the matched message inside it — see README_APP.md §4.

    /// Opens the result's conversation in Messages. Never throws and never crashes:
    /// every failure lands in `deeplinkError`, which the popup renders in place.
    func activate(_ result: SearchResult) {
        deeplinkError = nil
        Deeplink.open(result) { [weak self] failure in
            guard let self else { return }
            if let failure {
                self.deeplinkError = failure.errorDescription ?? "Couldn't open Messages."
            } else {
                // Messages is now frontmost, so the panel would lose key focus and
                // dismiss itself anyway; doing it explicitly makes it deterministic.
                self.onDidOpenConversation?()
            }
        }
    }
}
