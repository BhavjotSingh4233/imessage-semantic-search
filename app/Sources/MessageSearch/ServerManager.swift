import Foundation
import Combine

/// What the popup needs to know about the backend.
enum ServerState: Equatable {
    case idle
    case launching                 // process spawned, port not answering yet
    case loading(Double?)          // /health says "loading"; Double = uptime_seconds if known
    case ready(Health)
    case failed(String)

    var isReady: Bool { if case .ready = self { return true }; return false }

    var summary: String {
        switch self {
        case .idle:                return "Idle"
        case .launching:           return "Starting search server…"
        case .loading:             return "Loading embedding model…"
        case .ready(let h):        return "Ready · \(h.index_chunks ?? 0) chunks · \(h.device ?? "?")"
        case .failed(let m):       return "Failed: \(m)"
        }
    }
}

/// Owns the `search_server.py` child process and the readiness poll.
///
/// Two important behaviours:
///  * If a server is *already* answering on the port when we start, we adopt it
///    instead of spawning a duplicate (and correspondingly do not kill it on quit).
///  * The child is launched with `currentDirectoryURL` set to the project root so
///    the server's relative `SEARCH_INDEX_DB` default (`./data/search_index.sqlite`)
///    resolves, even though a packaged .app's own cwd is `/`.
@MainActor
final class ServerManager: ObservableObject {

    @Published private(set) var state: ServerState = .idle

    private let client = SearchClient()
    private var process: Process?
    private var didSpawn = false
    private var pollTask: Task<Void, Never>?
    private var stderrPipe: Pipe?
    private var lastStderr = ""

    // MARK: - Start

    func start() {
        guard case .idle = state else { return }
        pollTask = Task { await self.run() }
    }

    private func run() async {
        // 1. Adopt an already-running server if there is one.
        if let existing = try? await client.health() {
            didSpawn = false
            log("adopted an already-running server on port \(Config.port)")
            await pollUntilReady(initial: existing)
            return
        }

        // 2. Otherwise spawn one.
        state = .launching
        do {
            try spawn()
        } catch {
            state = .failed(error.localizedDescription)
            return
        }
        await pollUntilReady(initial: nil)
    }

    private func spawn() throws {
        let python = Config.pythonURL
        let script = Config.serverScriptURL
        let fm = FileManager.default

        guard fm.isExecutableFile(atPath: python.path) else {
            throw Failure("venv Python not found or not executable at \(python.path). "
                          + "Set MSEARCH_PROJECT_DIR or MSProjectDirectory to the project folder.")
        }
        guard fm.isReadableFile(atPath: script.path) else {
            throw Failure("search_server.py not found at \(script.path).")
        }

        let p = Process()
        p.executableURL = python
        p.arguments = [script.path]
        p.currentDirectoryURL = Config.projectDir          // so ./data/... resolves
        var env = ProcessInfo.processInfo.environment
        env["SEARCH_SERVER_PORT"] = String(Config.port)
        env["PYTHONUNBUFFERED"] = "1"
        p.environment = env

        // Capture stderr (uvicorn logs there) so a startup crash produces a real message.
        let pipe = Pipe()
        p.standardError = pipe
        p.standardOutput = pipe
        stderrPipe = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let s = String(data: data, encoding: .utf8), let me = self else { return }
            Task { @MainActor in me.absorbLog(s) }
        }

        p.terminationHandler = { [weak self] proc in
            guard let me = self else { return }
            let status = proc.terminationStatus
            Task { @MainActor in me.childDied(status: status) }
        }

        try p.run()
        process = p
        didSpawn = true
        log("spawned \(python.path) \(script.path) (pid \(p.processIdentifier))")
    }

    // MARK: - Readiness poll

    private func pollUntilReady(initial: Health?) async {
        if let initial { apply(initial) }
        if state.isReady { return }

        let deadline = Date().addingTimeInterval(Config.readinessTimeout)
        while !Task.isCancelled {
            if didSpawn, let p = process, !p.isRunning {
                state = .failed("search_server.py exited (status \(p.terminationStatus)).\n"
                                + lastStderrTail())
                return
            }
            if Date() > deadline {
                state = .failed("Server did not become ready within \(Int(Config.readinessTimeout))s.")
                return
            }
            do {
                let h = try await client.health()
                apply(h)
                if state.isReady { return }
                if case .failed = state { return }
            } catch {
                // Port not up yet; keep waiting.
                if case .launching = state {} else { state = .launching }
            }
            try? await Task.sleep(for: .milliseconds(Int(Config.healthPollInterval * 1000)))
        }
    }

    private func apply(_ h: Health) {
        if h.isReady {
            state = .ready(h)
            log("server ready · model=\(h.model ?? "?") device=\(h.device ?? "?") "
                + "chunks=\(h.index_chunks ?? -1) load=\(h.model_load_seconds.map { String(format: "%.2fs", $0) } ?? "?")")
        } else if h.isError {
            state = .failed(h.error ?? "model failed to load")
        } else {
            state = .loading(h.uptime_seconds)
        }
    }

    // MARK: - Stop

    /// SIGTERM, then SIGKILL if it does not go quietly. Only touches a process we
    /// spawned ourselves — an adopted server is left alone.
    func stop() {
        pollTask?.cancel()
        pollTask = nil
        stderrPipe?.fileHandleForReading.readabilityHandler = nil

        guard didSpawn, let p = process, p.isRunning else { return }
        p.terminationHandler = nil
        log("terminating search_server.py (pid \(p.processIdentifier))")
        p.terminate()                                   // SIGTERM -> uvicorn graceful shutdown

        let deadline = Date().addingTimeInterval(5)
        while p.isRunning && Date() < deadline {
            usleep(50_000)
        }
        if p.isRunning {
            log("SIGTERM ignored; sending SIGKILL")
            kill(p.processIdentifier, SIGKILL)
            p.waitUntilExit()
        }
        process = nil
    }

    private func childDied(status: Int32) {
        guard didSpawn else { return }
        state = .failed("search_server.py exited unexpectedly (status \(status)).\n" + lastStderrTail())
    }

    // MARK: - Logging

    private func absorbLog(_ s: String) {
        lastStderr = String((lastStderr + s).suffix(4000))
        FileHandle.standardError.write(Data(s.utf8))     // pass through for `swift run`
    }

    private func lastStderrTail() -> String {
        String(lastStderr.split(separator: "\n").suffix(6).joined(separator: "\n"))
    }

    private func log(_ s: String) { NSLog("[MessageSearch/server] %@", s) }

    private struct Failure: LocalizedError {
        let msg: String
        init(_ m: String) { msg = m }
        var errorDescription: String? { msg }
    }
}
