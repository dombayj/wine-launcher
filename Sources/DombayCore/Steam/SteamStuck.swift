import Foundation

/// Signs that the first Windows Steam of a new bottle is stuck. Wine under Rosetta can crash or hang a
/// 32-bit program at random (WineHQ bug 60494); starting Steam again usually works. Only reading.

/// Looks for `virtual_setup_exception` in the part of Wine's log that is new since the last look. Cheap:
/// it reads only what was added. Anything unexpected means "not seen".
final class WineCrashScan {
    private let url: URL
    private var offset: UInt64 = 0
    private var carry = Data()
    private(set) var seen = false
    private static let needle = Data("virtual_setup_exception".utf8)

    init(url: URL) { self.url = url }

    /// Forgets what was seen, for the next start of Steam. Lines already in the log are not read again.
    func clear() { seen = false }

    func poll() {
        guard !seen else { return }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return }
        let size = UInt64(max(0, info.st_size))
        if size < offset { offset = 0; carry = Data() }   // the log was cut down to its limit
        while offset < size, !seen {
            guard (try? file.seek(toOffset: offset)) != nil,
                  let data = try? file.read(upToCount: Int(min(size - offset, 256 * 1024))), !data.isEmpty else { return }
            offset += UInt64(data.count)
            let text = carry + data
            if text.range(of: Self.needle) != nil { seen = true }
            carry = text.suffix(Self.needle.count - 1)
        }
    }
}

extension SteamUpdateLog {
    /// True if this run's bootstrap log ends with "Update complete, launching Steam..." (and perhaps
    /// "Shutdown"): Steam has applied an update and should have started again, which writes a new
    /// "Startup" line at once. Only a hint: a crash can come before the line is written.
    func endedAfterUpdate() -> Bool {
        guard let text = tailOfThisRun() else { return false }
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let last = lines.last else { return false }
        if last.contains("Update complete, launching Steam") { return true }
        return last.hasSuffix("Shutdown") && lines.dropLast().last?.contains("Update complete, launching Steam") == true
    }
}
