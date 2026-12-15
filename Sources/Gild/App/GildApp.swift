import AppKit
import SwiftUI

@main
struct GildApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @ViewState private var editor: Editor

    init() {
        // Must run before AppState/Editor read their settings.
        LegacyDefaults.migrate()
        // Load the license (and its Keychain migration) now, so exports and
        // the watermark see it before the Inspector is ever opened.
        _ = WatermarkLicense.shared
        _editor = ViewState(wrappedValue: Editor(state: AppState()))
    }

    var body: some Scene {
        Window("Gild", id: "main") {
            MainView(editor: editor)
                .task {
                    delegate.attach(editor: editor)
                    await editor.state.start()
                    editor.projectChanged()
                    await SelfTest.runFromArguments(editor: editor)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 820)
        .windowResizability(.contentMinSize)
        // Always open the window at launch; never restore it closed.
        .defaultLaunchBehavior(.presented)
        .restorationBehavior(.disabled)
        .commands {
            CommandGroup(after: .newItem) {
                Button("New Project") {
                    if editor.state.createNewProject() != nil { editor.showsProjects = false }
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled((editor.state.phase != .idle && editor.state.phase != .paused) || editor.exportProgress != nil)

                Button("Add Text") {
                    editor.addText()
                }
                .keyboardShortcut("t", modifiers: .command)
                .disabled(!editor.canEdit || editor.state.project?.editedClips.isEmpty != false)

                Button("Projects…") {
                    editor.showsProjects = true
                }
                .keyboardShortcut("o", modifiers: .command)
                .disabled((editor.state.phase != .idle && editor.state.phase != .paused) || editor.exportProgress != nil)

                Button("Save Project") {
                    editor.saveProject()
                }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(editor.state.project == nil)

                Button("Export MP4…") {
                    editor.export()
                }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(!editor.canExport)
            }

            CommandGroup(replacing: .undoRedo) {
                Button("Undo") {
                    if NSApp.keyWindow?.firstResponder is NSText {
                        NSApp.sendAction(Selector(("undo:")), to: nil, from: nil)
                    } else if editor.canEdit && editor.canUndo {
                        editor.undo()
                    }
                }
                .keyboardShortcut("z", modifiers: .command)

                Button("Redo") {
                    if NSApp.keyWindow?.firstResponder is NSText {
                        NSApp.sendAction(Selector(("redo:")), to: nil, from: nil)
                    } else if editor.canEdit && editor.canRedo {
                        editor.redo()
                    }
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
            }

            CommandGroup(after: .toolbar) {
                Button("Toggle Transcript") {
                    editor.toggleTranscript()
                }

                Button("Toggle Captions") {
                    editor.editStyle { $0.captionsEnabled.toggle() }
                }
                .disabled(!editor.canEdit)
            }

            CommandMenu("Recording") {
                // The same keys as the global shortcuts, which handle them
                // first; these items show the keys and are a fallback if
                // another app already owns a global shortcut.
                Button("Record / Stop") {
                    GlobalShortcuts.toggleRecording(editor: editor)
                }
                .keyboardShortcut("r", modifiers: [.command, .option, .control])
                .disabled(!GlobalShortcuts.canToggleRecording(editor: editor))

                Button("Record an Area…") {
                    editor.state.selectAreaAndRecord()
                }
                .keyboardShortcut("a", modifiers: [.command, .option, .control])
                .disabled(!editor.state.canRecord && !editor.state.canResume)

                Button("Discard Last") {
                    GlobalShortcuts.discardLast(editor: editor)
                }
                .keyboardShortcut("d", modifiers: [.command, .option, .control])
                .disabled(!GlobalShortcuts.canDiscardLast(editor: editor))
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var editor: Editor?
    var shortcuts: GlobalShortcuts?
    private var isTerminating = false

    func attach(editor: Editor) {
        self.editor = editor
        if shortcuts == nil {
            shortcuts = GlobalShortcuts(editor: editor)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if args.contains("--appearance=light") {
            NSApp.appearance = NSAppearance(named: .aqua)
        } else if args.contains("--appearance=dark") {
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        editor?.flushPendingSave()
        shortcuts?.teardown()

        guard !GlobalShortcuts.isSelfTestRun, let editor else {
            return .terminateNow
        }
        guard !isTerminating else { return .terminateLater }
        isTerminating = true

        let wasExporting = editor.exportProgress != nil
        if wasExporting {
            editor.cancelExport(resumeCapture: false)
        }

        let state = editor.state
        let needsFinish = state.phase == .recording || state.finishingCount > 0
        if state.phase == .recording || state.phase == .paused {
            state.stop()
        }

        Task { @MainActor in
            if wasExporting {
                await editor.waitForExportCleanup()
            }
            if needsFinish {
                let deadline = ContinuousClock.now + .seconds(4)
                while state.finishingCount > 0 && ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                editor.flushPendingSave()
            }
            await state.engine.shutdown()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// Copies settings saved under the app's former bundle ID (`dev.ciak.Ciak`)
/// once, so the rename to `com.faustozamparelli.gild` keeps the projects
/// folder, last style and capture options. The old domain is left in place.
enum LegacyDefaults {
    private static let legacyDomain = "dev.ciak.Ciak"
    private static let doneKey = "gild.migratedLegacyDefaults"

    static func migrate() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }
        defer { defaults.set(true, forKey: doneKey) }
        guard Bundle.main.bundleIdentifier != legacyDomain,
              let legacy = UserDefaults(suiteName: legacyDomain)?.persistentDomain(forName: legacyDomain)
        else { return }
        for (key, value) in legacy where key.hasPrefix("ciak.") || key == "lastStyle" {
            defaults.set(value, forKey: key)
        }
    }
}
