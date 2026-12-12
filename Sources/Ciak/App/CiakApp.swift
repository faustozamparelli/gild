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
        .defaultSize(width: 1280, height: 820)
        .windowResizability(.contentMinSize)
        // Always open the window at launch; never restore it closed.
        .defaultLaunchBehavior(.presented)
        .restorationBehavior(.disabled)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
