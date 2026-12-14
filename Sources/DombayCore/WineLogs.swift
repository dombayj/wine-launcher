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

/// Log files of Wine runs: only the newest 10 are kept, and none grows past
/// `limit`.
///
/// Names look like `wine-20261214-153045-123-0a1b2c3d.log` (UTC date and time,
/// then milliseconds and random hex). Only regular files with exactly such a
/// name are ever counted or deleted.
///
/// Size: a log over `limit` bytes is cut in place. The first fifth of the limit
/// and the newest half of it are kept, with a marker line between them. Logs
/// are opened with O_APPEND, so a Wine process that still writes continues at
/// the new end. Lines written during the cut can be lost. The check runs when
/// a log is made and then every `checkInterval` while any log in the folder is
/// still held open, also by Wine programs that outlive the run that started them.
///
/// Held logs: every log is locked with `flock` when it is made. The lock belongs
/// to the open file description, which child processes share, so it stays until
/// the last of them closes the file. A log is deleted only if that lock can be
/// taken, so a log a Wine program still writes to is never deleted, also after
/// the app was restarted. The lock is never released by hand.
struct WineLogs: Sendable {
    let folder: URL
    var limit: Int64 = 50 * 1024 * 1024
    var checkInterval: Duration = .seconds(5)

    /// Logs in progress in this process. Never deleted.
    private static let active = ActiveSet()
    private final class ActiveSet: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: Set<String> = []
        func insert(_ p: String) { lock.lock(); paths.insert(p); lock.unlock() }
        func remove(_ p: String) { lock.lock(); paths.remove(p); lock.unlock() }
        func contains(_ p: String) -> Bool { lock.lock(); defer { lock.unlock() }; return paths.contains(p) }
    }

    /// Held while a log is made and locked, while old logs are listed and
    /// deleted, and while a lock is tested. Otherwise testing a new log's lock
    /// could keep it from being locked, and two cleanups at once could work
    /// from an old list.
    private static let filesLock = NSLock()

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
        let fd = try Self.filesLock.withLock {
            let fd = open(full, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_APPEND, 0o600)
            guard fd >= 0 else {
                throw WineError.cannotWriteLog(reason: String(cString: strerror(errno)) + ".")
            }
            _ = flock(fd, LOCK_EX | LOCK_NB)   // see "Held logs"; if the disk cannot lock, `active` still protects it
            Self.active.insert(full)
            return fd
        }
        enforceLimit()
        Monitor.start(self)
        return WineLog(url: URL(fileURLWithPath: full),
                       handle: FileHandle(fileDescriptor: fd, closeOnDealloc: true), logs: self)
    }

    func release(_ url: URL) { Self.active.remove(url.standardizedFileURL.path) }

    /// Deletes all but the newest `keep` log files, except ones being written.
    /// "Newest" is by last change (a log is touched when it finishes), then by
    /// name. A log that is active in this process, or that any process still
    /// holds open (a Wine process of an older run, or of an earlier start of the
    /// app), is not deleted: it is skipped, and is deleted by a later call once
    /// it is no longer held. Does nothing if the folder is a link.
    func prune(keep: Int = 10) {
        Self.filesLock.lock()
        defer { Self.filesLock.unlock() }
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
            deleteIfNotHeld(path(log.name), sec: log.sec, nsec: log.nsec)
        }
    }

    /// Opens the file separately and deletes it only if its lock can be taken,
    /// that is, if nobody still holds it open. Never through a link, regular
    /// files only, and only if the name still leads to the file that was locked.
    /// A log changed since it was listed has just finished, so it is new: kept.
    private func deleteIfNotHeld(_ full: String, sec: Int, nsec: Int) {
        let fd = open(full, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var opened = stat(), named = stat()
        guard fstat(fd, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG,
              opened.st_mtimespec.tv_sec == sec, opened.st_mtimespec.tv_nsec == nsec,
              flock(fd, LOCK_EX | LOCK_NB) == 0,
              lstat(full, &named) == 0, named.st_ino == opened.st_ino, named.st_dev == opened.st_dev
        else { return }
        unlink(full)
    }

    /// True if some open file description still holds the log's lock.
    private func isHeld(_ full: String) -> Bool {
        Self.filesLock.lock()
        defer { Self.filesLock.unlock() }
        if Self.active.contains(full) { return true }
        let fd = open(full, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return flock(fd, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK
    }

    // MARK: - Size limit

    static let marker = "\n[Dombay: the middle of this log was removed because it got too big]\n"

    /// Cuts every log in the folder that is over the limit. Returns true if any
    /// log is still held open (so checking should go on).
    @discardableResult
    func enforceLimit() -> Bool {
        guard !folderIsLink,
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return false }
        var anyHeld = false
        for name in names where Self.isLogName(name) {
            let full = path(name)
            trim(full)
            if isHeld(full) { anyHeld = true }
        }
        return anyHeld
    }

    /// Cuts one log in place (never through a link, regular files only).
    func trim(_ full: String) {
        let fd = open(full, O_RDWR | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, Int64(info.st_size) > limit else { return }
        let size = Int64(info.st_size)
        let head = limit / 5, tail = limit / 2
        let marker = Array(Self.marker.utf8)
        guard head + Int64(marker.count) + tail < size else { return }
        var kept = [UInt8](repeating: 0, count: Int(tail))
        guard pread(fd, &kept, kept.count, off_t(size - tail)) == kept.count else { return }
        let middle = marker + kept
        guard pwrite(fd, middle, middle.count, off_t(head)) == middle.count else { return }
        _ = ftruncate(fd, off_t(head) + off_t(middle.count))
    }

    /// One checking task per logs folder, running while any log in it is held.
    private enum Monitor {
        private struct Entry { var logs: WineLogs; var starts: Int }
        private static let lock = NSLock()
        nonisolated(unsafe) private static var running: [String: Entry] = [:]

        static func start(_ logs: WineLogs) {
            let key = logs.folder.standardizedFileURL.path
            lock.lock()
            let alreadyRunning = running[key] != nil
            running[key] = Entry(logs: logs, starts: (running[key]?.starts ?? 0) + 1)   // newest settings win
            lock.unlock()
            guard !alreadyRunning else { return }
            Task.detached {
                while true {
                    try? await Task.sleep(for: logs.checkInterval)
                    let entry = snapshot(key)
                    let held = entry.logs.enforceLimit()
                    if finishIfIdle(key, held: held, starts: entry.starts) { return }
                }
            }
        }

        private static func snapshot(_ key: String) -> Entry {
            lock.lock(); defer { lock.unlock() }
            return running[key]!
        }

        /// Stops only if nothing is held and no log was made during the last pass.
        private static func finishIfIdle(_ key: String, held: Bool, starts: Int) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !held, running[key]!.starts == starts else { return false }
            running[key] = nil
            return true
        }
    }
}
