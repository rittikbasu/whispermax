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
#else
        // Test and render entry points belong to the isolated Debug app.
        guard !ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("--whispermax-") }),
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
#endif
        WhisperMaxApp.main()
    }
}

struct WhisperMaxApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("whispermax", id: "main") {
            MainWindow(updates: appDelegate.updates)
                .environment(appDelegate.controller)
                .onAppear {
                    let controller = appDelegate.controller
                    appDelegate.openWindow = { settings in
                        if settings { controller.sidebarSelection = .settings }
                        openWindow(id: "main")
                        NSApp.activate()
                    }
                }
        }
        .defaultSize(width: MainWindowChrome.initialSize.width, height: MainWindowChrome.initialSize.height)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    appDelegate.controller.sidebarSelection = .settings
                    openWindow(id: "main")
                    NSApp.activate()
                }
                .keyboardShortcut(",", modifiers: .command)
                .disabled(!appDelegate.controller.onboarding.isComplete)
            }
            CommandMenu("View") {
                Button("Search") {
                    openWindow(id: "main")
                    appDelegate.controller.isSearchingHistory = true
                    appDelegate.controller.focusSearchField?()
                    NSApp.activate()
                }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(!appDelegate.controller.onboarding.isComplete || appDelegate.controller.sidebarSelection == .settings)
                Button("History") {
                    appDelegate.controller.sidebarSelection = .home
                    openWindow(id: "main")
                }
                .keyboardShortcut("1", modifiers: .command)
                .disabled(!appDelegate.controller.onboarding.isComplete)
                Button("Dictionary") {
                    appDelegate.controller.sidebarSelection = .dictionary
                    openWindow(id: "main")
                }
                .keyboardShortcut("2", modifiers: .command)
                .disabled(!appDelegate.controller.onboarding.isComplete)
            }
        }

    }
}
