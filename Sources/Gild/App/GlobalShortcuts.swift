import AppKit
import Carbon.HIToolbox

/// Global Carbon hotkeys that work from any app, Gild included: `⌃⌥⌘R`
/// Record/Stop (or cancel the countdown), `⌃⌥⌘D` Discard the take (the last
/// take too while Gild is in front), `⌃⌥⌘A` select an area of the screen and
/// record it. Uses `RegisterEventHotKey`, which requires
/// no Accessibility permission. Skipped entirely during `--selftest*` runs.
@MainActor
final class GlobalShortcuts: NSObject {
    nonisolated static let hotKeySignature: OSType = 0x47494C44  // 'GILD'
    private static let recordHotKeyID: UInt32 = 1
    private static let discardHotKeyID: UInt32 = 2
    private static let areaHotKeyID: UInt32 = 3

    nonisolated static var isSelfTestRun: Bool {
        CommandLine.arguments.contains { $0.hasPrefix("--selftest") }
    }

    private let editor: Editor
    private nonisolated(unsafe) var eventHandlerRef: EventHandlerRef?
    private nonisolated(unsafe) var hotKeyRefs: [EventHotKeyRef] = []
    private var isTornDown = false

    init(editor: Editor) {
        self.editor = editor
        super.init()
        guard !Self.isSelfTestRun else { return }
        registerHotKeys()
    }

    deinit {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
        }
    }

    /// Unregisters all global hotkeys and removes the Carbon event handler.
    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true

        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()

        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }

    // MARK: Shared Recording Actions

    static func canToggleRecording(editor: Editor) -> Bool {
        let state = editor.state
        return state.phase == .recording || state.countdown != nil
            || (state.canResume && editor.exportProgress == nil)
            || (state.canRecord && editor.exportProgress == nil)
    }

    static func toggleRecording(editor: Editor) {
        let state = editor.state
        if state.countdown != nil {
            state.cancelCountdown()
        } else if state.phase == .recording {
            state.stop()
        } else if state.canResume && editor.exportProgress == nil {
            state.resume()
        } else if state.canRecord && editor.exportProgress == nil {
            state.record()
        }
    }

    static func canDiscardLast(editor: Editor) -> Bool {
        editor.state.canDiscard && editor.exportProgress == nil
    }

    static func discardLast(editor: Editor) {
        guard canDiscardLast(editor: editor) else { return }
        editor.state.discardLast()
    }

    // MARK: Global Hotkeys (Carbon HIToolbox)

    private func registerHotKeys() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, eventRef, userData in
            guard let eventRef, let userData else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr, hotKeyID.signature == GlobalShortcuts.hotKeySignature else {
                return OSStatus(eventNotHandledErr)
            }
            let controller = Unmanaged<GlobalShortcuts>.fromOpaque(userData).takeUnretainedValue()
            let id = hotKeyID.id
            Task { @MainActor [weak controller] in
                controller?.handleHotKey(id: id)
            }
            return noErr
        }

        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            userData,
            &eventHandlerRef
        )
        guard installStatus == noErr else { return }

        let modifiers = UInt32(cmdKey | optionKey | controlKey)
        registerHotKey(id: Self.recordHotKeyID, keyCode: UInt32(kVK_ANSI_R), modifiers: modifiers)
        registerHotKey(id: Self.discardHotKeyID, keyCode: UInt32(kVK_ANSI_D), modifiers: modifiers)
        registerHotKey(id: Self.areaHotKeyID, keyCode: UInt32(kVK_ANSI_A), modifiers: modifiers)
    }

    private func registerHotKey(id: UInt32, keyCode: UInt32, modifiers: UInt32) {
        let hotKeyID = EventHotKeyID(signature: Self.hotKeySignature, id: id)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            hotKeyRefs.append(ref)
        }
    }

    private func handleHotKey(id: UInt32) {
        guard !isTornDown,
              NSApp.modalWindow == nil,
              NSApp.mainWindow?.attachedSheet == nil else { return }
        switch id {
        case Self.recordHotKeyID:
            Self.toggleRecording(editor: editor)
        case Self.discardHotKeyID:
            // From another app only the take being recorded is discarded;
            // with Gild in front it also discards the last recorded take.
            guard editor.state.phase == .recording || NSApp.isActive else { return }
            Self.discardLast(editor: editor)
        case Self.areaHotKeyID:
            guard editor.exportProgress == nil else { return }
            editor.state.selectAreaAndRecord()
        default:
            break
        }
    }
}
