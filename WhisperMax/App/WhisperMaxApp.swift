import SwiftUI

@main
enum WhisperMaxLaunch {
    @MainActor
    static func main() {
#if DEBUG
        if let output = RenderMode.outputDirectory {
            RenderMode.run(in: output)
            return
        }
#endif
        WhisperMaxApp.main()
    }
}

struct WhisperMaxApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("whispermax", id: "main") {
            MainWindow()
                .environment(appDelegate.controller)
        }
        .defaultSize(width: MainWindowChrome.initialSize.width, height: MainWindowChrome.initialSize.height)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    appDelegate.controller.sidebarSelection = .settings
                    openWindow(id: "main")
                    NSApp.activate()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandMenu("View") {
                Button("History") {
                    appDelegate.controller.sidebarSelection = .home
                    openWindow(id: "main")
                }
                .keyboardShortcut("1", modifiers: .command)
                Button("Dictionary") {
                    appDelegate.controller.sidebarSelection = .dictionary
                    openWindow(id: "main")
                }
                .keyboardShortcut("2", modifiers: .command)
            }
        }

        MenuBarExtra("Fluid Speech Pro Trial", image: "WhisperMaxMenuBarMark") {
            MenuBarView()
                .environment(appDelegate.controller)
        }
        .menuBarExtraStyle(.menu)
    }
}
