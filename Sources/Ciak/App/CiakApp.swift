import SwiftUI

@main
struct CiakApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @ViewState private var state = AppState()

    var body: some Scene {
        Window("Ciak", id: "recorder") {
            RecorderView(state: state)
                .task { await state.start() }
        }
        .windowResizability(.contentSize)
        // Always open the recorder at launch; never restore it closed.
        .defaultLaunchBehavior(.presented)
        .restorationBehavior(.disabled)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
