import AppKit
import Carbon.HIToolbox
import Observation

/// Menu bar status item and global Carbon hotkeys (`⌃⌥⌘R` Record/Stop,
/// `⌃⌥⌘D` Discard active recording). Uses `RegisterEventHotKey`, which requires no
/// Accessibility permissions. Skipped entirely during `--selftest*` runs.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    nonisolated static let hotKeySignature: OSType = 0x47494C44  // 'GILD'
    private static let recordHotKeyID: UInt32 = 1
    private static let discardHotKeyID: UInt32 = 2

    nonisolated static var isSelfTestRun: Bool {
        CommandLine.arguments.contains { $0.hasPrefix("--selftest") }
    }

    private let editor: Editor
    private var statusItem: NSStatusItem?
    private var menu: NSMenu?
    private var recordingTimer: Timer?
    private nonisolated(unsafe) var eventHandlerRef: EventHandlerRef?
    private nonisolated(unsafe) var hotKeyRefs: [EventHotKeyRef] = []
    private var isTornDown = false

    init(editor: Editor) {
        self.editor = editor
        super.init()
        guard !Self.isSelfTestRun else { return }
        setupStatusItem()
        registerHotKeys()
        observeState()
    }

    deinit {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
        }
    }

    /// Stops any timer, removes the menu bar item, unregisters all global
    /// hotkeys, and removes the Carbon event handler.
    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true

        stopRecordingTimer()

        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
        menu = nil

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

    // MARK: Status Item

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        self.statusItem = item
        self.menu = menu
    }

    private func observeState() {
        guard !isTornDown else { return }
        let (phase, isMicSilent) = withObservationTracking {
            (editor.state.phase, editor.state.isMicSilent)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeState()
            }
        }
        updateStatusItem(phase: phase, isMicSilent: isMicSilent)
    }

    private func updateStatusItem(phase: AppState.Phase, isMicSilent: Bool) {
        guard !isTornDown, let button = statusItem?.button else { return }

        if phase == .recording {
            renderRecordingButton(button, isMicSilent: isMicSilent)
            startRecordingTimerIfNeeded()
        } else {
            stopRecordingTimer()
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
            let image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: "Gild")?
                .withSymbolConfiguration(config)
            image?.isTemplate = true
            button.image = image
            button.attributedTitle = NSAttributedString()
            button.title = ""
            button.toolTip = phase == .paused ? "Gild — Ready" : "Gild"
        }
    }

    private func renderRecordingButton(_ button: NSStatusBarButton, isMicSilent: Bool) {
        button.image = nil

        let title = NSMutableAttributedString()
        let dotFont = NSFont.systemFont(ofSize: 10, weight: .bold)
        let timerFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)

        title.append(NSAttributedString(
            string: "● ",
            attributes: [
                .foregroundColor: NSColor.systemRed,
                .font: dotFont,
                .baselineOffset: 0.5,
            ]
        ))
        title.append(NSAttributedString(
            string: Self.formatElapsed(editor.state.recordedSeconds(at: Date())),
            attributes: [
                .font: timerFont,
            ]
        ))

        if isMicSilent {
            let micConfig = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.systemOrange]))
            if let micImage = NSImage(systemSymbolName: "mic.slash.fill", accessibilityDescription: "Microphone silent")?
                .withSymbolConfiguration(micConfig) {
                micImage.isTemplate = false
                let attachment = NSTextAttachment()
                attachment.image = micImage
                if micImage.size.width > 0 && micImage.size.height > 0 {
                    attachment.bounds = CGRect(x: 0, y: -1.5, width: micImage.size.width, height: micImage.size.height)
                }
                title.append(NSAttributedString(string: " ", attributes: [.font: timerFont]))
                title.append(NSAttributedString(attachment: attachment))
            }
        }

        button.attributedTitle = title
        button.toolTip = isMicSilent ? "Gild — Recording (Microphone silent)" : "Gild — Recording"
    }

    private func startRecordingTimerIfNeeded() {
        guard recordingTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard !self.isTornDown,
                      self.editor.state.phase == .recording,
                      let button = self.statusItem?.button else {
                    self.stopRecordingTimer()
                    return
                }
                self.renderRecordingButton(button, isMicSilent: self.editor.state.isMicSilent)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        recordingTimer = timer
    }

    private func stopRecordingTimer() {
        recordingTimer?.invalidate()
        recordingTimer = nil
    }

    private static func formatElapsed(_ seconds: Double) -> String {
        let whole = max(0, Int(seconds.isFinite ? seconds : 0))
        let hours = whole / 3600
        let minutes = (whole % 3600) / 60
        let secs = whole % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let state = editor.state
        let isRecording = state.phase == .recording

        let recordItem = NSMenuItem(
            title: state.countdown != nil ? "Cancel Countdown" : isRecording ? "Stop Recording" : "Record",
            action: #selector(handleRecordMenuItem),
            keyEquivalent: "r"
        )
        recordItem.keyEquivalentModifierMask = [.command, .option, .control]
        recordItem.target = self
        recordItem.isEnabled = Self.canToggleRecording(editor: editor)
        menu.addItem(recordItem)

        let discardItem = NSMenuItem(
            title: "Discard Last",
            action: #selector(handleDiscardMenuItem),
            keyEquivalent: "d"
        )
        discardItem.keyEquivalentModifierMask = [.command, .option, .control]
        discardItem.target = self
        discardItem.isEnabled = Self.canDiscardLast(editor: editor)
        menu.addItem(discardItem)

        let countdownItem = NSMenuItem(
            title: "3-Second Countdown",
            action: #selector(toggleCountdown),
            keyEquivalent: ""
        )
        countdownItem.target = self
        countdownItem.state = state.countdownEnabled ? .on : .off
        menu.addItem(countdownItem)

        menu.addItem(.separator())

        let showItem = NSMenuItem(
            title: "Show Gild",
            action: #selector(showMainWindow),
            keyEquivalent: ""
        )
        showItem.target = self
        menu.addItem(showItem)

        let quitItem = NSMenuItem(
            title: "Quit Gild",
            action: #selector(quitApp),
            keyEquivalent: "q"
        )
        quitItem.keyEquivalentModifierMask = [.command]
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func handleRecordMenuItem() {
        Self.toggleRecording(editor: editor)
    }

    @objc private func toggleCountdown() {
        editor.state.countdownEnabled.toggle()
    }

    @objc private func handleDiscardMenuItem() {
        Self.discardLast(editor: editor)
    }

    @objc private func showMainWindow() {
        NSApp.activate()
        if let window = NSApp.windows.first(where: { $0.canBecomeMain })
            ?? NSApp.windows.first(where: { !$0.isExcludedFromWindowsMenu }) {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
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
            guard status == noErr, hotKeyID.signature == MenuBarController.hotKeySignature else {
                return OSStatus(eventNotHandledErr)
            }
            let controller = Unmanaged<MenuBarController>.fromOpaque(userData).takeUnretainedValue()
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
            guard editor.state.phase == .recording else { return }
            Self.discardLast(editor: editor)
        default:
            break
        }
    }
}
