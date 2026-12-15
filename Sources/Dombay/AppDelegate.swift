import AppKit
import DombayUI
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let home: HomeModel
    private var quitWindow: NSWindow?

    override init() {
        let folders: AppFolders
        do {
            folders = try AppFolders()
        } catch {
            // Only possible during development. Never falls back to the real data.
            FileHandle.standardError.write(Data("Dombay: \(error.localizedDescription)\n".utf8))
            exit(2)
        }
        // `scripts/make-app.sh` puts the compiled helper there.
        let resources = Bundle.main.resourceURL ?? Bundle.main.bundleURL
        let steam = SteamGameStore(folders: folders, helper: resources.appendingPathComponent("webhelper.exe"))
        home = HomeModel(stores: [StoreModel(store: steam)], logs: LogModel(folder: folders.logs))
        super.init()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)   // also when started with `swift run`, without an app bundle
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        home.stores.forEach { $0.refresh() }
    }

    /// Steam can be open while Dombay's window is closed, so closing the window must not quit.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Dombay ends only after `reply`, so never before Steam has been closed. This also holds up a log out
    /// or restart of the Mac until Steam is closed.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if home.isQuitting {
            quitWindow?.makeKeyAndOrderFront(nil)
            return .terminateLater
        }
        home.closeForQuitting { [weak self] in
            self?.quitWindow?.orderOut(nil)
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        // Not at once: if nothing runs, it is over in a moment.
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            if home.quitting != nil { showQuitWindow() }
        }
        return .terminateLater
    }

    /// A window of its own, because the home window may be closed.
    private func showQuitWindow() {
        let window = NSWindow(contentViewController: NSHostingController(rootView: QuitView(home: home)))
        window.title = "Quitting Dombay"
        window.styleMask = [.titled]
        window.isReleasedWhenClosed = false
        window.center()
        quitWindow = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}
