import DombayUI
import SwiftUI

/// The content of the window shown while Dombay quits.
struct QuitView: View {
    let home: HomeModel

    var body: some View {
        if let model = home.quitting { ClosingView(model: model) }
    }
}

/// Closing a store: waits, or asks what to do with programs that do not close.
struct ClosingView: View {
    let model: ClosingModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 14) {
                if isBusy {
                    ProgressView().controlSize(.small).padding(.top, 2).accessibilityHidden(true)
                } else {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title).foregroundStyle(.orange).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.headline)
                    Text(message).foregroundStyle(.secondary).textSelection(.enabled)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                buttons
            }
        }
        .padding(20)
        .frame(width: 420)
        .onChange(of: model.state, initial: true) {
            AccessibilityNotification.Announcement(title + ". " + message).post()
            // The user may be in another app by now: the Dock icon bounces once.
            if !isBusy { NSApp.requestUserAttention(.informationalRequest) }
        }
    }

    private var store: String { model.storeName }

    private var isBusy: Bool {
        switch model.state {
        case .closing, .waiting, .forcing, .finished: true
        case .asking, .failed, .macAccess: false
        }
    }

    private func names(_ programs: [String]) -> String { programs.formatted(.list(type: .and)) }

    private var title: String {
        switch model.state {
        case .closing: "Closing \(store)…"
        case .asking(let programs):
            programs.isEmpty ? "\(store) is still running"
                : programs.count == 1 ? "A Windows program is still running" : "Windows programs are still running"
        case .waiting(let programs): programs.isEmpty ? "Waiting for \(store) to close…" : "Waiting for \(names(programs))…"
        case .forcing: "Forcing \(store) to quit…"
        case .failed: "\(store) could not be closed"
        case .macAccess: "Windows programs may have been able to reach files on this Mac"
        case .finished: "\(store) is closed"
        }
    }

    private var message: String {
        switch model.state {
        case .closing:
            return model.purpose == .quit ? "Dombay quits when \(store) and its programs have closed."
                : "It opens again when it has closed."
        case .asking(let programs):
            let what = programs.isEmpty ? "\(store) has not closed yet. It may be busy, or waiting for an answer in its own window."
                : "Still running: \(names(programs)). Save your game and close it, or keep waiting."
            return what + " If you force it to quit, you can lose progress that has not been saved."
        case .waiting: return "Close it in its own window. Nothing is forced."
        case .forcing: return "All programs in \(store)'s bottle are being stopped."
        case .failed(let message, _): return message
        case .macAccess(let problem):
            return "Everything is closed now, but a link from \(store)'s bottle to the Mac's disks could not be removed.\n\(problem)"
        case .finished: return ""
        }
    }

    @ViewBuilder private var buttons: some View {
        if model.purpose == .restart, model.state != .forcing, model.state != .finished {
            Button("Cancel Restart", role: .cancel) { model.cancel() }.keyboardShortcut(.cancelAction)
        }
        switch model.state {
        case .closing, .forcing, .finished:
            EmptyView()
        case .asking:
            Button("Force Quit", role: .destructive) { model.forceQuit() }
            Button("Keep Waiting") { model.keepWaiting() }.keyboardShortcut(.defaultAction)
        case .waiting:
            Button("Force Quit", role: .destructive) { model.forceQuit() }
        case .failed(_, let afterForcing):
            if afterForcing, model.purpose == .quit {
                Button("Quit Dombay Anyway", role: .destructive) { model.quitAnyway() }
            }
            Button("Force Quit", role: .destructive) { model.forceQuit() }
            Button("Try Again") { model.tryAgain() }.keyboardShortcut(.defaultAction)
        case .macAccess:
            Button("Quit Dombay") { model.acknowledge() }.keyboardShortcut(.defaultAction)
        }
    }
}
