import AppKit

// Deliberately a classic NSApplication bootstrap rather than SwiftUI's `App`
// protocol + `@main`: an SPM executable target's top-level `main.swift` cannot also
// carry `@main`, and `MenuBarExtra`/`Settings` scenes assume a full app bundle. This
// runs correctly both as a bare `swift run` binary and inside the packaged .app.
//
// `NSApplication.delegate` is a weak reference, so the delegate is parked in a
// static to keep it alive for the process lifetime.
@MainActor
enum Bootstrap {
    static var delegate: AppDelegate?

    static func main() {
        let app = NSApplication.shared
        let d = AppDelegate()
        delegate = d
        app.delegate = d
        // Menu-bar-only. LSUIElement in the packaged Info.plist does the same thing;
        // this makes a bare `swift run` behave identically.
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

// Top-level code always runs on the main thread.
MainActor.assumeIsolated { Bootstrap.main() }
