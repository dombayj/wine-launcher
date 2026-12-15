import AppKit
import DombayUI
import SwiftUI

struct LogView: View {
    @Bindable var logs: LogModel

    var body: some View {
        VStack(spacing: 0) {
            switch logs.content {
            case .noLogs:
                ContentUnavailableView("No logs yet", systemImage: "doc.text",
                                       description: Text("A log is made when a store is set up or opened."))
            case .loading:
                ProgressView("Reading the log…").frame(maxWidth: .infinity, maxHeight: .infinity)
            case .unreadable(let reason):
                ContentUnavailableView("This log could not be read", systemImage: "exclamationmark.triangle",
                                       description: Text(reason))
            case .text(let text, let isPartial):
                LogTextView(text: text)
                Divider()
                Text((isPartial ? "Only the newest part of this long log is shown. " : "")
                    + "Error lines alone do not mean that something failed. Logs stay on this Mac.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 8)
            }
        }
        .frame(minWidth: 520, minHeight: 300)
        .toolbar {
            if !logs.entries.isEmpty {
                Picker("Log", selection: $logs.selection) {
                    ForEach(logs.entries) { entry in
                        Text(entry.date.formatted(date: .abbreviated, time: .standard)).tag(Optional(entry.id))
                    }
                }
                .help("Choose which log to show")
                Button("Reload", systemImage: "arrow.clockwise") { logs.reload() }
                    .keyboardShortcut("r")
                    .help("Read the log again")
                Button("Show in Finder", systemImage: "folder") {
                    if let url = logs.selectedURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
                .help("Show this log in Finder")
            }
        }
        .onAppear { if logs.entries.isEmpty { logs.show() } }   // opened from the Window menu
    }
}

/// Text that can be searched and stays fast when it is long.
private struct LogTextView: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isRichText = false
            view.usesFindBar = true
            view.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            view.textColor = .textColor
            view.textContainerInset = NSSize(width: 8, height: 8)
            view.setAccessibilityLabel("Log text")
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        view.string = text
        view.scrollToEndOfDocument(nil)
    }
}
