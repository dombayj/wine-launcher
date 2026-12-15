import Foundation
import Observation

/// The logs the user can read. Only looks at files; never changes or sends them.
@MainActor @Observable
public final class LogModel {
    public struct Entry: Identifiable, Hashable, Sendable {
        public let url: URL
        public let date: Date
        public var id: String { url.path }
    }

    public enum Content: Equatable, Sendable {
        case noLogs
        case loading
        /// `isPartial`: only the newest part of a long log.
        case text(String, isPartial: Bool)
        case unreadable(String)
    }

    /// A log can be 50 MB; a window does not need more than its newest part.
    nonisolated static let readLimit = 1024 * 1024

    public private(set) var entries: [Entry] = []
    public private(set) var content: Content = .noLogs
    public var selection: Entry.ID? { didSet { if selection != oldValue { load() } } }

    private let folder: URL
    private var loading: Task<Void, Never>?

    public init(folder: URL) { self.folder = folder }

    public var selectedURL: URL? { entries.first { $0.id == selection }?.url }

    /// Lists the logs again and shows `preferred`, or the newest one.
    public func show(_ preferred: URL? = nil) {
        entries = Self.list(folder, including: preferred)
        let wanted = preferred?.path
        let new = entries.first { $0.id == wanted }?.id ?? entries.first?.id
        if selection == new { load() } else { selection = new }
    }

    /// Reads the same log again; it may have grown.
    public func reload() {
        entries = Self.list(folder, including: selectedURL)
        if !entries.contains(where: { $0.id == selection }) { selection = entries.first?.id } else { load() }
    }

    /// Wine's logs, newest first. `including` may lie elsewhere, for example in the folder of process lists.
    nonisolated static func list(_ folder: URL, including extra: URL? = nil) -> [Entry] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var urls = names.filter { $0.hasPrefix("wine-") && $0.hasSuffix(".log") }.map(folder.appendingPathComponent)
        if let extra, !urls.contains(where: { $0.path == extra.path }) { urls.append(extra) }
        return urls.compactMap { url in
            guard let info = try? FileManager.default.attributesOfItem(atPath: url.path),
                  info[.type] as? FileAttributeType == .typeRegular,
                  let date = info[.modificationDate] as? Date else { return nil }
            return Entry(url: url, date: date)
        }.sorted { $0.date > $1.date }
    }

    private func load() {
        loading?.cancel()
        guard let url = selectedURL else { content = .noLogs; return }
        if case .text = content {} else { content = .loading }
        loading = Task {
            let read = await Task.detached { Self.read(url) }.value
            if !Task.isCancelled { content = read }
        }
    }

    nonisolated static func read(_ url: URL, limit: Int = readLimit) -> Content {
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let size = try file.seekToEnd()
            let start = size > UInt64(limit) ? size - UInt64(limit) : 0
            try file.seek(toOffset: start)
            let data = try file.read(upToCount: limit) ?? Data()
            return .text(String(decoding: data, as: UTF8.self), isPartial: start > 0)
        } catch {
            return .unreadable(error.localizedDescription)
        }
    }
}
