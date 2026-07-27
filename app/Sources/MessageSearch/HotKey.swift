import AppKit
import Carbon.HIToolbox

/// System-wide hotkey via Carbon's `RegisterEventHotKey`.
///
/// WHY CARBON AND NOT `NSEvent.addGlobalMonitorForEvents`:
///
///  * `RegisterEventHotKey` asks the window server to reserve a specific
///    key+modifier combination and deliver it to this process. It needs **no
///    special permission** — no Accessibility grant, no TCC prompt, nothing in
///    System Settings → Privacy & Security. It works the moment the app launches.
///  * `NSEvent.addGlobalMonitorForEvents(matching: .keyDown)` is a passive tap on
///    *every* keystroke system-wide, so macOS gates it behind
///    System Settings → Privacy & Security → Accessibility. The user would have to
///    grant that manually, re-grant it after every rebuild (the TCC entry is keyed
///    to the code signature / bundle identity, and an unsigned locally-built .app
///    changes identity when its binary changes), and the app would silently do
///    nothing until they did.
///
/// For a fixed launcher chord, Carbon is strictly better: no permission, exclusive
/// claim on the combination, and it tells us up front (via OSStatus) if another app
/// already owns the chord. Its only real limitations are that the API is old and
/// that it can't observe arbitrary key state — neither matters here.
///
/// Escape / arrow keys *inside* the popup use `NSEvent.addLocalMonitorForEvents`,
/// which is in-process and also permission-free.
final class HotKey {

    private var hotKeyRef: EventHotKeyRef?
    private let id: UInt32
    private let action: () -> Void

    private static var handlerRef: EventHandlerRef?
    private static var registry: [UInt32: HotKey] = [:]
    private static var nextID: UInt32 = 1
    /// 'MSCH'
    private static let signature: OSType = 0x4D534348

    enum RegistrationError: LocalizedError {
        case handlerFailed(OSStatus)
        case registerFailed(OSStatus)

        var errorDescription: String? {
            switch self {
            case .handlerFailed(let s):
                return "Could not install the Carbon event handler (OSStatus \(s))."
            case .registerFailed(let s):
                // -9878 (eventHotKeyExistsErr) is the interesting one.
                let hint = s == -9878
                    ? " That key combination is already claimed by another application — pick a different one in Config.swift."
                    : ""
                return "Could not register the global hotkey (OSStatus \(s))." + hint
            }
        }
    }

    /// - Parameters:
    ///   - keyCode: virtual key code, e.g. `UInt32(kVK_Space)`.
    ///   - modifiers: OR of Carbon `cmdKey`, `shiftKey`, `optionKey`, `controlKey`.
    init(keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) throws {
        self.action = action
        self.id = HotKey.nextID
        HotKey.nextID += 1

        try HotKey.installHandlerIfNeeded()

        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: HotKey.signature, id: id)
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        guard status == noErr, let ref else { throw RegistrationError.registerFailed(status) }

        self.hotKeyRef = ref
        HotKey.registry[id] = self
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        HotKey.registry[id] = nil
    }

    func unregister() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        hotKeyRef = nil
        HotKey.registry[id] = nil
    }

    /// Pushes a synthetic `kEventHotKeyPressed` carrying this hotkey's `EventHotKeyID`
    /// into the application event target — i.e. exactly what the window server sends
    /// when the chord is pressed. Used by `--self-test` to drive the real handler
    /// chain (InstallEventHandler callback -> registry lookup -> action) on a machine
    /// where synthesising a physical keystroke would need an Accessibility grant.
    /// The one link this cannot cover is the window server's key -> event translation.
    @discardableResult
    func injectSyntheticPress() -> OSStatus {
        var event: EventRef?
        let created = CreateEvent(
            nil,
            OSType(kEventClassKeyboard),
            UInt32(kEventHotKeyPressed),
            GetCurrentEventTime(),
            EventAttributes(kEventAttributeNone),
            &event
        )
        guard created == noErr, let event else { return created }
        defer { ReleaseEvent(event) }

        var hkID = EventHotKeyID(signature: HotKey.signature, id: id)
        let set = SetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            MemoryLayout<EventHotKeyID>.size,
            &hkID
        )
        guard set == noErr else { return set }
        return SendEventToEventTarget(event, GetApplicationEventTarget())
    }

    // MARK: - Shared Carbon handler

    private static func installHandlerIfNeeded() throws {
        guard handlerRef == nil else { return }
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        var ref: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, _ -> OSStatus in
                guard let event else { return OSStatus(eventNotHandledErr) }
                var hkID = EventHotKeyID()
                let got = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                guard got == noErr, hkID.signature == HotKey.signature else {
                    return OSStatus(eventNotHandledErr)
                }
                // Carbon dispatches on the main thread; hop anyway to be explicit.
                DispatchQueue.main.async { HotKey.registry[hkID.id]?.action() }
                return noErr
            },
            1,
            &spec,
            nil,
            &ref
        )
        guard status == noErr else { throw RegistrationError.handlerFailed(status) }
        handlerRef = ref
    }
}
