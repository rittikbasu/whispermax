import SwiftUI

@main
struct WhisperMaxApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Fluid Speech Pro Trial", id: "main") {
            MainWindowView()
                .environment(appDelegate.controller)
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 1120, height: 840)
        .windowStyle(.hiddenTitleBar)

        MenuBarExtra("Fluid Speech Pro Trial", image: "WhisperMaxMenuBarMark") {
            MenuBarView()
                .environment(appDelegate.controller)
        }
        .menuBarExtraStyle(.menu)
    }
}
