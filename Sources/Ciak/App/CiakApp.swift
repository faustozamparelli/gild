import AppKit
import SwiftUI

@main
struct CiakApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @ViewState private var editor = Editor(state: AppState())

    var body: some Scene {
        Window("Gild", id: "main") {
            MainView(editor: editor)
                .task {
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
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if args.contains("--appearance=light") {
            NSApp.appearance = NSAppearance(named: .aqua)
        } else if args.contains("--appearance=dark") {
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
