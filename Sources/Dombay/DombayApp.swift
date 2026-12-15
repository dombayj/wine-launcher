import DombayUI
import SwiftUI

@main
struct DombayApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Dombay", id: WindowID.home) {
            HomeView(home: delegate.home)
        }
        .defaultSize(width: 540, height: 320)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) { StoreCommands(home: delegate.home) }
            CommandGroup(replacing: .help) { ShowLogButton(home: delegate.home) }
        }

        Window("Log", id: WindowID.log) {
            LogView(logs: delegate.home.logs)
        }
        .defaultSize(width: 760, height: 520)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
    }
}

enum WindowID {
    static let home = "home"
    static let log = "log"
}

/// The File menu: everything the home screen offers, for the keyboard.
private struct StoreCommands: View {
    let home: HomeModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ForEach(home.stores) { store in
            Button("Open \(store.name)") {
                openWindow(id: WindowID.home)   // it shows the progress
                store.activate()
            }
            .keyboardShortcut("o")
            .disabled(!store.canActivate)
        }
        Divider()
        ShowLogButton(home: home).keyboardShortcut("l")
    }
}

struct ShowLogButton: View {
    let home: HomeModel
    var file: URL?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Show Log", systemImage: "doc.text") {
            home.logs.show(file)
            openWindow(id: WindowID.log)
        }
    }
}
