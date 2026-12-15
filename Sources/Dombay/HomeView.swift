import DombayUI
import SwiftUI

struct HomeView: View {
    let home: HomeModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Game stores")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                ForEach(home.stores) { StoreView(home: home, store: $0) }
            }
            .padding(20)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(minWidth: 440, minHeight: 300)
        .toolbar {
            ShowLogButton(home: home)
                .labelStyle(.titleAndIcon)
                .help("Show what Wine wrote while Steam was set up or running")
        }
    }
}

/// A store with everything that is going on in it.
struct StoreView: View {
    let home: HomeModel
    let store: StoreModel

    var body: some View {
        VStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 0) {
                StoreButton(store: store)
                details
            }
            .background(.background.secondary, in: shape)
            .overlay { shape.strokeBorder(.separator) }

            if let problem = store.macAccess {
                NoticeView(symbol: "exclamationmark.shield.fill", tint: .red,
                           title: "Windows programs may be able to reach files on this Mac",
                           message: "Dombay could not remove a link from \(store.name)'s bottle to the Mac's disks. "
                               + "To be safe, quit Dombay, which also closes \(store.name).\n\(problem)") {
                    ShowLogButton(home: home)
                    Button("Dismiss") { store.dismissMacAccess() }
                }
            }
            if store.needsRestart {
                NoticeView(symbol: "arrow.clockwise.circle.fill", tint: .orange,
                           title: "\(store.name) has updated itself and needs a restart",
                           message: "The update removed one of Dombay's fixes, so \(store.name)'s window may turn black. "
                               + "Save and close your game first. Dombay repairs the fix when \(store.name) opens again.") {
                    Button("Restart \(store.name)") { store.restart() }
                        .disabled(!store.canActivate)
                }
            }
        }
        .sheet(item: restart) { ClosingView(model: $0).interactiveDismissDisabled() }
        .onChange(of: announcement) { _, new in
            if let new { AccessibilityNotification.Announcement(new).post() }
        }
        .onChange(of: store.macAccess) { _, new in
            if new != nil {
                AccessibilityNotification.Announcement("Windows programs may be able to reach files on this Mac").post()
            }
        }
        .onChange(of: store.needsRestart) { _, new in
            if new { AccessibilityNotification.Announcement("\(store.name) needs a restart").post() }
        }
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 12) }

    private var restart: Binding<ClosingModel?> {
        Binding(get: { store.closing.flatMap { $0.purpose == .restart ? $0 : nil } }, set: { _ in })
    }

    private var announcement: String? {
        switch store.phase {
        case .working(let stage, _): [stage.title, stage.detail].compactMap { $0 }.joined(separator: " ")
        case .failed(let failure): failure.title + ". " + failure.message
        case .open: "\(store.name) is open"
        case .ready: nil
        }
    }

    @ViewBuilder private var details: some View {
        switch store.phase {
        case .working(let stage, let canCancel):
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(stage.title).fontWeight(.medium)
                        if let detail = stage.detail { Text(detail).foregroundStyle(.secondary) }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .combine)
                    Spacer(minLength: 0)
                    if canCancel {
                        Button("Cancel", role: .cancel) { store.cancelSetup() }
                            .keyboardShortcut(.cancelAction)
                            .help("Stop the setup and remove what it has made so far")
                    }
                }
                StageProgress(progress: stage.progress, label: stage.title)
            }
            .padding(16)
        case .failed(let failure):
            Divider()
            MessageView(symbol: "exclamationmark.triangle.fill", tint: .orange,
                        title: failure.title, message: failure.message) {
                ShowLogButton(home: home, file: failure.logFile)
                Button("Try Again") { store.tryAgain() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!store.canActivate)
            }
            .padding(16)
        case .ready, .open:
            EmptyView()
        }
    }
}

/// The bar of a step: filled as far as was measured, or only moving when nothing can be measured.
struct StageProgress: View {
    let progress: StoreProgress?
    let label: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Group {
                if let progress {
                    ProgressView(value: progress.fraction).animation(.easeOut, value: progress.fraction)
                } else {
                    ProgressView()
                }
            }
            .progressViewStyle(.linear)
            .tint(.teal)
            .accessibilityLabel(label)
            if let progress {
                Text(progress.text).font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    .accessibilityHidden(true)   // the bar already says it
            }
        }
    }
}

/// The store itself: one large button.
struct StoreButton: View {
    let store: StoreModel

    var body: some View {
        Button { store.activate() } label: {
            HStack(spacing: 14) {
                // A neutral placeholder, not the store's own logo.
                Image(systemName: "gamecontroller.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(Color.teal.mix(with: .black, by: 0.35).gradient, in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 3) {
                    Text(store.name).font(.title3.weight(.semibold))
                    Text(status).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if let action {
                    Text(action)
                        .fontWeight(.medium)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 5)
                        .background(.quaternary, in: Capsule())
                }
            }
            .padding(16)
        }
        .buttonStyle(StoreButtonStyle())
        .keyboardShortcut(isDefault ? .defaultAction : nil)
        .disabled(!store.canActivate)
        .accessibilityLabel(store.name)
        .accessibilityValue(status)
        .accessibilityHint(hint)
    }

    private var isDefault: Bool { if case .failed = store.phase { false } else { true } }

    private var status: String {
        switch store.phase {
        case .ready(isSetUp: false): "Not set up yet"
        case .ready(isSetUp: true): "Ready to open"
        case .working: "Please wait"
        case .open: "Open in its own window"
        case .failed: "Needs your attention"
        }
    }

    private var action: String? {
        switch store.phase {
        case .ready(isSetUp: false): "Set Up"
        case .ready(isSetUp: true): "Open"
        case .open: "Show"
        case .working, .failed: nil
        }
    }

    private var hint: String {
        switch store.phase {
        case .ready(isSetUp: false): "Sets up \(store.name), then opens it"
        case .open: "Brings \(store.name)'s window to the front"
        default: "Opens \(store.name)"
        }
    }
}

private struct StoreButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Label(configuration: configuration) }

    struct Label: View {
        let configuration: Configuration
        @State private var isHovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 12)
            configuration.label
                .contentShape([.interaction, .focusEffect], shape)
                .background(Color.primary.opacity(configuration.isPressed ? 0.1 : isHovering && isEnabled ? 0.05 : 0),
                            in: shape)
                .onHover { isHovering = $0 }
        }
    }
}

/// A symbol, a title, a plain sentence and buttons.
struct MessageView<Buttons: View>: View {
    let symbol: String
    let tint: Color
    let title: String
    let message: String
    @ViewBuilder let buttons: Buttons

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).font(.title2).foregroundStyle(tint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).fontWeight(.semibold)
                    Text(message).foregroundStyle(.secondary).textSelection(.enabled)
                }
                .fixedSize(horizontal: false, vertical: true)
                HStack { buttons }
            }
            Spacer(minLength: 0)
        }
    }
}

/// A message in a box of its own, with a coloured edge.
struct NoticeView<Buttons: View>: View {
    let symbol: String
    let tint: Color
    let title: String
    let message: String
    @ViewBuilder let buttons: Buttons

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        MessageView(symbol: symbol, tint: tint, title: title, message: message) { buttons }
            .padding(16)
            .background(tint.opacity(0.1), in: shape)
            .overlay { shape.strokeBorder(tint.opacity(0.5)) }
    }
}
