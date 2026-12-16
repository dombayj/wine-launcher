import CryptoKit
import Foundation

/// Direct3D 11 for games that stock Wine cannot start, from DXVK. Pummel Party is the first. The pieces:
/// which games (data, one line each), the exact DXVK release and its four files, and the checks.

/// One exact DXVK build: where its publisher offers it, what the file must be, and the files taken from it.
struct DirectX11Release: Sendable {
    struct File: Sendable {
        /// The path inside the archive, below `folder`.
        let archivePath: String
        /// `system32` (64-bit) or `syswow64` (32-bit), below `drive_c/windows`.
        let target: String
        let name: String
        let sha256: String
    }

    let url: URL
    let size: Int64
    let sha256: String
    /// The folder at the top of the archive.
    let folder: String
    let files: [File]

    var archiveName: String { url.lastPathComponent }

    static let current: DirectX11Release = {
        let folder = "dxvk-macOS-async-v1.10.3-20230507-repack"
        func file(_ arch: String, _ target: String, _ name: String, _ sha: String) -> File {
            File(archivePath: "\(folder)/\(arch)/\(name)", target: target, name: name, sha256: sha)
        }
        return DirectX11Release(
            url: URL(string: "https://github.com/Gcenx/DXVK-macOS/releases/download/v1.10.3-20230507-repack/\(folder).tar.gz")!,
            size: 2_793_443,
            sha256: "acd1520ad105d8ef124a09c8e11a259a5dc8bdc565ad18e0e52693f9807b2477",
            folder: folder,
            files: [
                file("x64", "system32", "d3d11.dll", "0ff0b0835dde29556bd01dfce7b1ae348d7f229cb1e1a37cc71ea1a028beeca4"),
                file("x64", "system32", "d3d10core.dll", "0fa08bba860c63e3abeeabfc96d0e7aa327411a975f8f23d2dc63594ef5f796e"),
                file("x32", "syswow64", "d3d11.dll", "f79d417f675d00008375eb4ea2318af6fcd0b27971d604d3cf345a0dcfa998a0"),
                file("x32", "syswow64", "d3d10core.dll", "2277187a4e13fc2049fe28cb8dd05b34b48c68031c386c3597ba0e18b0c3d327"),
            ])
    }()
}

enum DirectX11Error: Error, Equatable, CustomStringConvertible {
    case downloadFailed(String)
    case downloadTimedOut
    case wrongFile
    case unpackFailed(String)
    case unsafe(String)
    case cannotWrite(String)

    var description: String {
        switch self {
        case .downloadFailed(let why): "DXVK could not be downloaded: \(why)"
        case .downloadTimedOut: "The DXVK download did not finish in time."
        case .wrongFile: "The DXVK file is not the file it should be, so it was not used."
        case .unpackFailed(let why): "DXVK could not be unpacked: \(why)"
        case .unsafe(let what): "\"\(what)\" is a link or not the kind of item expected, so it was not touched."
        case .cannotWrite(let why): "A DXVK file could not be put in the bottle: \(why)"
        }
    }

    /// What went wrong, in a few neutral words (it does not say whose fault it is).
    var summary: String {
        switch self {
        case .downloadFailed, .downloadTimedOut: "the download did not finish."
        case .wrongFile: "the downloaded files were not the expected ones."
        case .unpackFailed, .unsafe, .cannotWrite: "the files could not be put in place."
        }
    }
}

/// Direct3D 11 through DXVK for the games in `games`, in one bottle. Needs the bottle's Steam not to run.
/// Nothing is bundled: the archive is downloaded from its publisher once, checked, and kept in
/// `cacheFolder`.
public struct DirectX11Setup: Sendable {
    /// The programs that get DXVK's Direct3D 11. Another game is one more line.
    static let games = ["PummelParty.exe"]

    private static let workPrefix = ".dxvk-download-"
    private static let largestFile = 64 * 1024 * 1024
    static let leftoverPrefix = ".dombay-dx11-"
    static let leftoverSuffix = ".tmp"

    let release: DirectX11Release
    let cacheFolder: URL
    let games: [String]
    let downloader: WineInstaller.Downloader
    let tar: URL
    /// The longest the whole download may take, however it goes (stalled or slowly trickling).
    let downloadLimit: Duration

    /// The real thing: downloads from the publisher into `downloadsFolder`.
    public static func production(downloadsFolder: URL) -> DirectX11Setup {
        DirectX11Setup(cacheFolder: downloadsFolder)
    }

    init(release: DirectX11Release = .current, cacheFolder: URL, games: [String] = DirectX11Setup.games,
         downloader: @escaping WineInstaller.Downloader = WineInstaller.download,
         tar: URL = URL(fileURLWithPath: "/usr/bin/tar"), downloadLimit: Duration = .seconds(20)) {
        self.release = release
        self.cacheFolder = cacheFolder
        self.games = games
        self.downloader = downloader
        self.tar = tar
        self.downloadLimit = downloadLimit
    }

    // MARK: Registry

    /// Every value that must be there, all REG_SZ. Other programs keep Wine's own Direct3D 11.
    var registrySettings: [SteamStore.RegistrySetting] {
        func setting(_ key: String, _ name: String, _ data: String) -> SteamStore.RegistrySetting {
            SteamStore.RegistrySetting(key: key, name: name, type: "REG_SZ", data: data)
        }
        var all: [SteamStore.RegistrySetting] = []
        for game in games {
            let key = #"HKCU\Software\Wine\AppDefaults\"# + game + #"\DllOverrides"#
            all += [setting(key, "d3d11", "native"), setting(key, "d3d10core", "native")]
        }
        let global = #"HKCU\Software\Wine\DllOverrides"#
        return all + [setting(global, "d3d11", "builtin"), setting(global, "d3d10core", "builtin")]
    }

    /// The values that are not (surely) in the bottle yet. Reads the bottle's `user.reg` without starting
    /// Wine. Anything unclear (no file, a link, too big, a different value) counts as missing, never as present.
    func missingRegistry(in bottle: Bottle) -> [SteamStore.RegistrySetting] {
        let found = UserRegistry.read(bottle)
        return registrySettings.filter { setting in
            let section = setting.key.dropFirst(#"HKCU\"#.count).lowercased()
            return found?[String(section)]?[setting.name.lowercased()] != setting.data
        }
    }

    // MARK: Files

    private func folder(_ file: DirectX11Release.File) -> [String] { ["drive_c", "windows", file.target] }

    /// True if all four files are in the bottle and have the right checksums. A link or odd item in the way throws.
    func filesAreInPlace(in bottle: Bottle) throws -> Bool {
        for file in release.files {
            let path = folder(file) + [file.name]
            switch try SteamPaths.kind(bottle, path) {
            case .missing: return false
            case .directory: throw DirectX11Error.unsafe(path.joined(separator: "/"))
            case .file:
                let full = SteamPaths.path(bottle, path)
                guard let data = try Self.readRegular(full, limit: Self.largestFile),
                      Self.sha256(data) == file.sha256 else { return false }
            }
        }
        return true
    }

    /// True if `ensure` would have anything to do. Starts nothing.
    func hasWork(in bottle: Bottle) throws -> Bool {
        try !filesAreInPlace(in: bottle) || !missingRegistry(in: bottle).isEmpty
    }

    /// Removes temporary files that a crash left in the two system folders: regular files whose name has
    /// exactly our prefix and suffix. Links are never followed, and a folder that is not a real folder is left alone.
    private func removeTemporaryFiles(in bottle: Bottle) {
        for target in Set(release.files.map(\.target)).sorted() {
            let folder = ["drive_c", "windows", target]
            guard case .directory? = try? SteamPaths.kind(bottle, folder) else { continue }
            let path = SteamPaths.path(bottle, folder)
            for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
            where name.hasPrefix(Self.leftoverPrefix) && name.hasSuffix(Self.leftoverSuffix) {
                guard let mode = lstatMode(path + "/" + name), mode & S_IFMT == S_IFREG else { continue }
                unlink(path + "/" + name)
            }
        }
    }

    /// Puts the four files in place, one atomic replacement each.
    func installFiles(in bottle: Bottle) async throws {
        removeTemporaryFiles(in: bottle)
        let fm = FileManager.default
        do { try fm.createDirectory(at: cacheFolder, withIntermediateDirectories: true) } catch {
            throw DirectX11Error.cannotWrite(error.localizedDescription)
        }
        removeLeftovers()
        let work = cacheFolder.appendingPathComponent(Self.workPrefix + UUID().uuidString, isDirectory: true)
        do { try fm.createDirectory(at: work, withIntermediateDirectories: false) } catch {
            throw DirectX11Error.cannotWrite(error.localizedDescription)
        }
        defer { try? fm.removeItem(at: work) }

        let archive = try await verifiedArchive(work: work)
        let unpacked = work.appendingPathComponent("unpacked", isDirectory: true)
        do { try fm.createDirectory(at: unpacked, withIntermediateDirectories: false) } catch {
            throw DirectX11Error.cannotWrite(error.localizedDescription)
        }
        do {
            try await WineInstaller.unpack(archive, into: unpacked, tool: tar, flags: "-xzf",
                                           members: release.files.map(\.archivePath))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw DirectX11Error.unpackFailed("\(error)")
        }
        try Task.checkCancellation()

        // Every file is read and checked before any is installed.
        var contents: [(DirectX11Release.File, Data)] = []
        for file in release.files {
            let path = unpacked.path + "/" + file.archivePath
            guard let data = try Self.readRegular(path, limit: Self.largestFile), Self.sha256(data) == file.sha256 else {
                throw DirectX11Error.wrongFile
            }
            contents.append((file, data))
        }
        for (file, data) in contents {
            try Task.checkCancellation()
            try Self.replace(file, with: data, in: bottle, at: folder(file))
        }
    }

    /// Writes a temporary file beside the target, then renames it over the target. A link or folder at the
    /// target, or anywhere on the way, is refused: nothing outside the bottle is ever reached.
    private static func replace(_ file: DirectX11Release.File, with data: Data, in bottle: Bottle,
                                at folder: [String]) throws {
        guard case .directory = try SteamPaths.kind(bottle, folder) else {
            throw DirectX11Error.cannotWrite("the folder \(folder.joined(separator: "/")) is missing.")
        }
        let target = folder + [file.name]
        switch try SteamPaths.kind(bottle, target) {
        case .missing, .file: break
        case .directory: throw DirectX11Error.unsafe(target.joined(separator: "/"))
        }
        let temporary = SteamPaths.path(bottle, folder) + "/" + leftoverPrefix + UUID().uuidString + leftoverSuffix
        let fd = Darwin.open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard fd >= 0 else { throw DirectX11Error.cannotWrite(String(cString: strerror(errno)) + ".") }
        var ok = true
        data.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let n = write(fd, raw.baseAddress! + done, raw.count - done)
                if n <= 0 { ok = false; return }
                done += n
            }
        }
        if ok { ok = fsync(fd) == 0 }
        let reason = String(cString: strerror(errno)) + "."
        Darwin.close(fd)
        guard ok, rename(temporary, SteamPaths.path(bottle, target)) == 0 else {
            let why = ok ? String(cString: strerror(errno)) + "." : reason
            unlink(temporary)
            throw DirectX11Error.cannotWrite(why)
        }
    }

    // MARK: The archive

    /// The archive with the right size and checksum: the kept copy if it is still good, else a new download
    /// that is kept once it has been checked. A file with the wrong checksum is never used.
    private func verifiedArchive(work: URL) async throws -> URL {
        let kept = cacheFolder.appendingPathComponent(release.archiveName)
        if lstatMode(kept.path) != nil {
            if let data = try? Self.readRegular(kept.path, limit: Int(release.size)), Int64(data.count) == release.size,
               Self.sha256(data) == release.sha256 {
                return kept
            }
            try? FileManager.default.removeItem(at: kept)   // damaged or not ours: never used
        }
        try Task.checkCancellation()

        let fresh = work.appendingPathComponent("download.tar.gz")
        let tooBig = Flag(), timedOut = Flag()
        let limit = release.size
        let box = TaskBox()
        let download = Task { [downloader, release] in
            try await downloader(release.url, fresh) { bytes in
                if bytes > limit { tooBig.set(); box.task?.cancel() }
            }
        }
        box.task = download
        // The whole download gets `downloadLimit`; then it is cancelled and waited for, so nothing keeps
        // writing, and the work folder (with any partial file) is removed by the caller.
        let timer = Task { [downloadLimit] in
            do { try await Task.sleep(for: downloadLimit, clock: SuspendingClock()) } catch { return }
            timedOut.set()
            download.cancel()
        }
        defer { timer.cancel() }
        do {
            try await withTaskCancellationHandler { try await download.value } onCancel: { download.cancel() }
        } catch let error as WineInstallError {
            if case .downloadFailed(let why) = error { throw DirectX11Error.downloadFailed(why) }
            throw DirectX11Error.downloadFailed(error.localizedDescription)
        } catch {
            try Task.checkCancellation()
            if timedOut.isSet { throw DirectX11Error.downloadTimedOut }
            if tooBig.isSet { throw DirectX11Error.wrongFile }
            throw DirectX11Error.downloadFailed(Self.plainReason(error))
        }
        if timedOut.isSet { throw DirectX11Error.downloadTimedOut }
        try Task.checkCancellation()
        guard !tooBig.isSet, let data = try Self.readRegular(fresh.path, limit: Int(release.size)),
              Int64(data.count) == release.size, Self.sha256(data) == release.sha256 else {
            throw DirectX11Error.wrongFile
        }
        do { try FileManager.default.moveItem(at: fresh, to: kept) } catch {
            throw DirectX11Error.cannotWrite(error.localizedDescription)
        }
        return kept
    }

    /// A network error in plain words. Only a Mac that is offline is said to have no connection; when just
    /// this site does not answer, it says so.
    static func plainReason(_ error: Error) -> String {
        if let url = error as? URLError {
            switch url.code {
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .timedOut, .networkConnectionLost:
                return "the download site did not answer."
            default: break
            }
        }
        return WineInstaller.plain(error)
    }

    private final class TaskBox: @unchecked Sendable {
        var task: Task<Void, Error>?
    }

    /// Work folders that a crash left behind, when older than a day.
    private func removeLeftovers() {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: cacheFolder.path)) ?? [] where name.hasPrefix(Self.workPrefix) {
            let url = cacheFolder.appendingPathComponent(name)
            let made = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            if let made, made.timeIntervalSinceNow < -86_400 { try? fm.removeItem(at: url) }
        }
    }

    // MARK: Everything

    /// Makes sure the files and the registry values are in the bottle. Files first, registry after, and the
    /// registry only if all four files are verified. Does nothing, and starts nothing, when all is in place.
    /// `report` is called only if there is work. `apply` writes the given registry values.
    func ensure(in bottle: Bottle, report: SteamProgressHandler,
                apply: ([SteamStore.RegistrySetting]) async throws -> Void) async throws {
        let filesReady = try filesAreInPlace(in: bottle)
        var todo = missingRegistry(in: bottle)
        if filesReady && todo.isEmpty { return }
        report(.settingUpDirectX11)
        if !filesReady {
            try await installFiles(in: bottle)
            guard try filesAreInPlace(in: bottle) else { throw DirectX11Error.wrongFile }
            todo = missingRegistry(in: bottle)
        }
        try Task.checkCancellation()
        if !todo.isEmpty { try await apply(todo) }
    }

    // MARK: Reading

    /// The bytes of a regular file, never through a link. nil if it is missing; throws for anything else.
    static func readRegular(_ path: String, limit: Int) throws -> Data? {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw DirectX11Error.unsafe(path)
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit else {
            throw DirectX11Error.unsafe(path)
        }
        return try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Wine's saved registry for the current user (`user.reg` in the bottle), read as text.
enum UserRegistry {
    private static let largest = 64 * 1024 * 1024

    /// Section path (lowercased, single backslashes, relative to the user's root) -> value name (lowercased)
    /// -> text, for the values that are plain text (`"name"="text"`). nil if the file cannot be read.
    static func read(_ bottle: Bottle) -> [String: [String: String]]? {
        guard let data = try? DirectX11Setup.readRegular(SteamPaths.path(bottle, ["user.reg"]), limit: largest) else { return nil }
        return parse(String(decoding: data, as: UTF8.self))
    }

    static func parse(_ text: String) -> [String: [String: String]] {
        var result: [String: [String: String]] = [:]
        var section: String?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = Substring(raw)
            if line.hasPrefix("[") {
                guard let end = line.lastIndex(of: "]") else { section = nil; continue }
                section = line[line.index(after: line.startIndex)..<end]
                    .replacingOccurrences(of: "\\\\", with: "\\").lowercased()
                continue
            }
            guard let section, line.hasPrefix("\""),
                  let (name, rest) = unquote(line), rest.hasPrefix("="),
                  let (data, tail) = unquote(rest.dropFirst()), tail.isEmpty else { continue }
            result[section, default: [:]][name.lowercased()] = data
        }
        return result
    }

    /// The text of a quoted string at the start, and what follows it.
    private static func unquote(_ s: Substring) -> (String, Substring)? {
        guard s.first == "\"" else { return nil }
        var out = ""
        var i = s.index(after: s.startIndex)
        while i < s.endIndex {
            let c = s[i]
            if c == "\\" {
                let next = s.index(after: i)
                guard next < s.endIndex else { return nil }
                out.append(s[next])
                i = s.index(after: next)
            } else if c == "\"" {
                return (out, s[s.index(after: i)...])
            } else {
                out.append(c)
                i = s.index(after: i)
            }
        }
        return nil
    }
}
