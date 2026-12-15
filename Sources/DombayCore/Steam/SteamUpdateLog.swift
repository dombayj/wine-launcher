import Foundation

/// Reads how far Steam's own download is from `logs/bootstrap_log.txt`, which Steam writes while it updates
/// itself: `[time] Downloading update (9,978 of 336,229 KB)...`, several lines a second. Only for showing
/// progress: anything unexpected means "not known", never an error.
struct SteamUpdateLog {
    struct Download: Equatable, Sendable {
        let doneKB: Int64
        let totalKB: Int64
    }

    private let path: String
    /// Lines before this are from an earlier run of Steam.
    private let start: UInt64
    /// Steam's windows are drawn by its web helper, which writes this file once it runs.
    private let windowsLog: String
    private let windowsStart: Stamp?

    private struct Stamp: Equatable { let size: off_t, changed: Int, nanoseconds: Int }

    private static func stamp(_ path: String) -> Stamp? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return Stamp(size: info.st_size, changed: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
    }

    init(steamFolder: String) {
        path = steamFolder + "/logs/bootstrap_log.txt"
        windowsLog = steamFolder + "/logs/webhelper.txt"
        windowsStart = Self.stamp(windowsLog)
        var info = stat()
        start = lstat(path, &info) == 0 ? UInt64(max(0, info.st_size)) : 0
    }

    /// True once Steam has started its windows since this was made. It does that only after its update has
    /// been installed, so there is nothing left to wait for.
    func windowsStarted() -> Bool {
        guard let now = Self.stamp(windowsLog) else { return false }
        return now != windowsStart
    }

    /// The download that is going on now, or nil if there is none or it is not known.
    func download() -> Download? { tailOfThisRun().flatMap(Self.parse) }

    /// Up to 8 KB from the end of the log, not reaching back before this run. Nil if not known.
    func tailOfThisRun() -> String? {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else { return nil }
        let size = UInt64(info.st_size)
        let first = size < start ? 0 : start   // shorter than before: Steam began a new file
        let from = max(first, size > 8192 ? size - 8192 : 0)
        guard (try? file.seek(toOffset: from)) != nil, let data = try? file.read(upToCount: 8192) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The newest complete line decides. Any line other than a download figure means that Steam is doing
    /// something else now, such as unpacking.
    static func parse(_ text: String) -> Download? {
        guard let end = text.lastIndex(where: \.isNewline),
              let line = text[..<end].split(whereSeparator: \.isNewline).last,
              let match = line.firstMatch(of: /Downloading update \(([0-9][0-9.,]*) of ([0-9][0-9.,]*) KB\)/),
              let done = Int64(match.1.filter(\.isNumber)), let total = Int64(match.2.filter(\.isNumber)),
              total > 0, done <= total
        else { return nil }
        return Download(doneKB: done, totalKB: total)
    }
}
