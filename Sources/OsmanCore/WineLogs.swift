import Foundation

/// One Wine log file. Several runs can write to the same one; it counts as a
/// single log when old ones are pruned. It is never pruned until `finish()`.
public final class WineLog: @unchecked Sendable {
    public let url: URL
    let handle: FileHandle
    private let logs: WineLogs
    private let lock = NSLock()
    private var open = true

    init(url: URL, handle: FileHandle, logs: WineLogs) {
        self.url = url
        self.handle = handle
        self.logs = logs
    }

    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return open }

    /// A separate copy of the file descriptor for one run, taken under the lock
    /// so it cannot be closed meanwhile. The caller closes it. Throws
    /// `logFinished` if the log is finished.
    func duplicateHandle() throws -> FileHandle {
        lock.lock()
        defer { lock.unlock() }
        guard open else { throw WineError.logFinished }
        let copy = dup(handle.fileDescriptor)
        guard copy >= 0 else { throw WineError.cannotWriteLog(reason: String(cString: strerror(errno)) + ".") }
        return FileHandle(fileDescriptor: copy, closeOnDealloc: true)
    }

    /// Closes the file and prunes old logs. Safe to repeat. A log counts as
    /// new from the moment it finishes, so it is not pruned just because it
    /// was started long ago.
    public func finish() {
        lock.lock()
        let wasOpen = open
        open = false
        if wasOpen { futimens(handle.fileDescriptor, nil) }
        lock.unlock()
        guard wasOpen else { return }
        try? handle.close()
        logs.release(url)
        logs.prune()
    }

    deinit { finish() }
}

/// Log files of Wine runs: only the newest 10 are kept.
///
/// Names look like `wine-20261214-153045-123-0a1b2c3d.log` (UTC date and time,
/// then milliseconds and random hex). Only regular files with exactly such a
/// name are ever counted or deleted.
struct WineLogs: Sendable {
    let folder: URL

    /// Logs in progress in this process. Never deleted.
    private static let active = ActiveSet()
    private final class ActiveSet: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: Set<String> = []
        func insert(_ p: String) { lock.lock(); paths.insert(p); lock.unlock() }
        func remove(_ p: String) { lock.lock(); paths.remove(p); lock.unlock() }
        func contains(_ p: String) -> Bool { lock.lock(); defer { lock.unlock() }; return paths.contains(p) }
    }

    static func isLogName(_ name: String) -> Bool {
        name.wholeMatch(of: /wine-[0-9]{8}-[0-9]{6}-[0-9]{3}-[0-9a-f]{8}\.log/) != nil
    }

    private func path(_ name: String) -> String { folder.standardizedFileURL.path + "/" + name }

    private var folderIsLink: Bool { (lstatMode(folder.standardizedFileURL.path) ?? 0) & S_IFMT == S_IFLNK }

    /// Creates a new empty log file, marked as being written until `finish()`.
    /// `random` is only for tests.
    func create(date: Date = Date(), random: String? = nil) throws -> WineLog {
        guard !folderIsLink else {
            throw WineError.cannotWriteLog(reason: "the logs folder is a link.")
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw WineError.cannotWriteLog(reason: (error as NSError).localizedDescription)
        }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let p = utc.dateComponents([.year, .month, .day, .hour, .minute, .second, .nanosecond], from: date)
        let stamp = String(format: "%04d%02d%02d-%02d%02d%02d-%03d", p.year!, p.month!, p.day!,
                           p.hour!, p.minute!, p.second!, (p.nanosecond ?? 0) / 1_000_000)
        let suffix = random ?? String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(8))
        let full = path("wine-\(stamp)-\(suffix).log")
        // Exclusive and never through a link: fails if anything is there already.
        let fd = open(full, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw WineError.cannotWriteLog(reason: String(cString: strerror(errno)) + ".")
        }
        Self.active.insert(full)
        return WineLog(url: URL(fileURLWithPath: full),
                       handle: FileHandle(fileDescriptor: fd, closeOnDealloc: true), logs: self)
    }

    func release(_ url: URL) { Self.active.remove(url.standardizedFileURL.path) }

    /// Deletes all but the newest `keep` log files, except ones being written.
    /// "Newest" is by last change (a log is touched when it finishes), then by
    /// name. A background Wine process of an older run may still hold its log
    /// open; that file is not known to be active and may be deleted (it then
    /// keeps writing to nothing). Does nothing if the folder is a link.
    func prune(keep: Int = 10) {
        guard !folderIsLink,
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        var logs: [(name: String, sec: Int, nsec: Int)] = []
        for name in names where Self.isLogName(name) {
            var info = stat()
            guard lstat(path(name), &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            logs.append((name, info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec))
        }
        logs.sort { ($0.sec, $0.nsec, $0.name) > ($1.sec, $1.nsec, $1.name) }   // newest first
        for log in logs.dropFirst(keep) where !Self.active.contains(path(log.name)) {
            unlink(path(log.name))
        }
    }
}
