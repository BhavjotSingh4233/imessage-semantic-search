import Foundation
import Carbon.HIToolbox

/// All the knobs in one place.
///
/// Project directory resolution order (first hit wins):
///   1. `MSEARCH_PROJECT_DIR` environment variable
///   2. `MSProjectDirectory` key in the .app bundle's Info.plist (written by package_app.sh)
///   3. `compiledDefaultProjectDir` below
///
/// A packaged .app's working directory is `/`, so every path below is absolute.
enum Config {

    // MARK: - Project layout

    /// Baked in at build time as a last resort. Overridable by the two mechanisms above.
    static let compiledDefaultProjectDir = "/Users/bobbysingh/Desktop/textmessagesemanticsearch"

    static let projectDir: URL = {
        let env = ProcessInfo.processInfo.environment
        if let p = env["MSEARCH_PROJECT_DIR"], !p.isEmpty {
            return URL(fileURLWithPath: (p as NSString).expandingTildeInPath, isDirectory: true)
        }
        if let p = Bundle.main.object(forInfoDictionaryKey: "MSProjectDirectory") as? String, !p.isEmpty {
            return URL(fileURLWithPath: (p as NSString).expandingTildeInPath, isDirectory: true)
        }
        return URL(fileURLWithPath: compiledDefaultProjectDir, isDirectory: true)
    }()

    /// The project venv's interpreter. `venv/bin/python3` and `venv/bin/python` are
    /// both present; prefer python3, fall back to python.
    static var pythonURL: URL {
        let three = projectDir.appendingPathComponent("venv/bin/python3")
        if FileManager.default.isExecutableFile(atPath: three.path) { return three }
        return projectDir.appendingPathComponent("venv/bin/python")
    }

    static var serverScriptURL: URL {
        projectDir.appendingPathComponent("search_server.py")
    }

    // MARK: - Server

    /// Must match `SEARCH_SERVER_PORT` (server default 8756). The server's bind
    /// address is hardcoded to 127.0.0.1 and is not configurable — see README_SERVER.md §1.
    static let port: Int = {
        if let s = ProcessInfo.processInfo.environment["SEARCH_SERVER_PORT"], let n = Int(s) { return n }
        return 8756
    }()

    static var baseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }

    /// README_SERVER.md: model load is ~7-8s. Give it generous headroom for a cold
    /// HuggingFace cache before declaring failure.
    static let readinessTimeout: TimeInterval = 180
    static let healthPollInterval: TimeInterval = 0.5

    // MARK: - Search UX

    static let resultCount = 10
    static let debounce: Duration = .milliseconds(250)
    static let snippetLength = 100

    // MARK: - Global hotkey

    /// Default: ⌘⇧Space.
    ///
    /// To change it, edit these two values. `keyCode` is a virtual key code from
    /// `Carbon.HIToolbox` (`kVK_Space`, `kVK_ANSI_K`, `kVK_F5`, …) — these are
    /// physical-key identifiers, layout independent. `modifiers` is an OR of
    /// Carbon's `cmdKey`, `shiftKey`, `optionKey`, `controlKey`.
    ///
    /// Examples:
    ///   ⌥Space        -> keyCode: UInt32(kVK_Space),   modifiers: UInt32(optionKey)
    ///   ⌃⌥⌘K         -> keyCode: UInt32(kVK_ANSI_K),  modifiers: UInt32(controlKey | optionKey | cmdKey)
    static let hotKeyCode: UInt32 = UInt32(kVK_Space)
    static let hotKeyModifiers: UInt32 = UInt32(cmdKey | shiftKey)
    static let hotKeyDisplay = "⌘⇧Space"

    // MARK: - Popup geometry

    static let popupWidth: CGFloat = 680
    static let popupMaxHeight: CGFloat = 520
    /// Fraction of screen height at which the popup's top edge sits (Spotlight-ish).
    static let popupVerticalAnchor: CGFloat = 0.24
}
