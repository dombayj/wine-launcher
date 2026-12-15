import CryptoKit
import Foundation

/// The file steps of the black-window fix. Public only so that tests can stop after one.
public enum SteamFixStep: Equatable, Sendable {
    case leftoverRemoved, helperWritten, backupMade, originalKept, helperPlaced, backupRemoved, backupRestored
}

/// An earlier version of our helper that has no marker text in it: its first `length` bytes have this SHA-256.
public struct SteamKnownHelper: Equatable, Sendable {
    public let length: Int
    public let sha256Hex: String
    public init(length: Int, sha256Hex: String) {
        self.length = length
        self.sha256Hex = sha256Hex
    }
}

/// The black-window fix: Dombay's own helper takes the place of Steam's
/// `steamwebhelper.exe`, and the original is kept beside it as
/// `steamwebhelper_real.exe`. The helper is padded with zero bytes to the
/// original's size, because Steam checks sizes.
///
/// Our helper, of any version, is recognised by `marker` (a text that
/// `helper/webhelper.c` keeps in the compiled file) with only zero bytes after
/// the program, or by `knownHelpers`. A file that is not ours is taken for a
/// Steam file and kept, so what counts as ours must never be too narrow.
/// Files that cannot be read are an error, never "not ours".
///
/// Every change is a write to a temporary file in the same folder, then
/// renames. Nothing is ever renamed over an existing `steamwebhelper_real.exe`:
/// it is first moved to a backup name, and the backup is removed only after
/// the new state was checked. The steps, in order:
/// 1. write the padded helper to the temporary file,
/// 2. move an existing `steamwebhelper_real.exe` to the backup name,
/// 3. rename `steamwebhelper.exe` (a new original) to `steamwebhelper_real.exe`,
/// 4. rename the temporary file to `steamwebhelper.exe`,
/// 5. check, then remove the backup.
/// Stopping after any step is repaired by running the check again, and a
/// working original always exists under one of the three names.
///
/// Callers must make sure Steam is not running. Links are refused.
struct SteamWebHelperFix {
    typealias Step = SteamFixStep

    enum Plan: Equatable {
        case upToDate
        /// Everything is right except an old backup that can go.
        case removeBackup
        /// `steamwebhelper_real.exe` is missing or ours, and the backup holds the original.
        case restoreBackup(size: Int64)
        /// No original anywhere. `remove` lists our own helper files that are in the way.
        case needsFirstStart(remove: [String])
        /// `moveOriginal`: the file in place is a new original that must be kept first.
        /// `repair`: an earlier fix existed (so this is not the first time).
        case install(size: Int64, moveOriginal: Bool, repair: Bool)
        /// `steamwebhelper.exe` is empty or too small but a good original exists: Steam repairs
        /// the file when it starts, and the check is made again afterwards.
        case leaveToSteam
    }

    static let marker = Data("DOMBAY-STEAMWEBHELPER-MARKER-1".utf8)
    /// The helper that was in the working Steam before the marker existed.
    static let knownHelpers = [
        SteamKnownHelper(length: 59392,
                         sha256Hex: "a90270735913a34eaa386ad8bc3422281b4a9156ff23fb25b32e6759d91a4b20"),
    ]
    /// Our helpers are small; a program with the marker and more than this is not one.
    static let largestHelper = 1024 * 1024

    static let targetName = "steamwebhelper.exe"
    static let realName = "steamwebhelper_real.exe"
    static let temporaryName = "steamwebhelper.exe.dombay-new"
    static let backupName = "steamwebhelper_real.exe.dombay-old"

    let bottle: Bottle
    let helper: Data
    var known: [SteamKnownHelper] = SteamWebHelperFix.knownHelpers
    /// Called after each file step. Tests throw from it to simulate a stop.
    var afterStep: (@Sendable (Step) throws -> Void)?

    private var folder: String { SteamPaths.path(bottle, SteamPaths.webHelperFolder) }
    private func file(_ name: String) -> String { folder + "/" + name }

    /// True if `helper` may be used as ours: it has the marker, or is a known helper.
    static func isAcceptableHelper(_ data: Data, known: [SteamKnownHelper]) -> Bool {
        isOurs([UInt8](data), known: known) || data.range(of: marker) != nil
    }

    // MARK: Reading

    /// The size of `name` if it is a regular file there, nil if missing.
    private func size(_ name: String) throws -> Int64? {
        switch try SteamPaths.kind(bottle, SteamPaths.webHelperFolder + [name]) {
        case .missing: return nil
        case .file(let size): return size
        case .directory: throw SteamError.unsafePath(name)
        }
    }

    /// The whole file, nil if missing. Any problem reading it is thrown.
    private func bytes(_ name: String) throws -> [UInt8]? {
        guard let size = try size(name) else { return nil }
        let fd = open(file(name), O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw readFailure(name) }
        defer { close(fd) }
        var data = [UInt8](repeating: 0, count: Int(size))
        var done = 0
        while done < data.count {
            let n = data.withUnsafeMutableBytes { read(fd, $0.baseAddress! + done, $0.count - done) }
            if n < 0 { throw readFailure(name) }
            if n == 0 { break }
            done += n
        }
        guard done == data.count else { throw SteamError.webHelperFailed("\(name) changed while it was read.") }
        return data
    }

    private func readFailure(_ name: String) -> SteamError {
        SteamError.webHelperFailed("\(name) could not be read: \(String(cString: strerror(errno))).")
    }

    static func isOurs(_ data: [UInt8], known: [SteamKnownHelper]) -> Bool {
        guard let last = data.lastIndex(where: { $0 != 0 }) else { return false }
        if last < largestHelper, Data(data[0...last]).range(of: marker) != nil { return true }
        for helper in known where data.count >= helper.length {
            guard data[helper.length...].allSatisfy({ $0 == 0 }) else { continue }
            let digest = SHA256.hash(data: data[0..<helper.length])
            if digest.map({ String(format: "%02x", $0) }).joined() == helper.sha256Hex { return true }
        }
        return false
    }

    private func isCurrent(_ data: [UInt8]) -> Bool {
        data.count >= helper.count && data.starts(with: helper) && data[helper.count...].allSatisfy { $0 == 0 }
    }

    // MARK: Plan

    /// Looks only; changes nothing.
    func plan() throws -> Plan {
        guard case .directory = try SteamPaths.kind(bottle, SteamPaths.webHelperFolder) else {
            return .needsFirstStart(remove: [])
        }
        let target = try bytes(Self.targetName)
        let real = try bytes(Self.realName)
        let backup = try bytes(Self.backupName)
        let needed = Int64(helper.count)
        let targetOurs = target.map { Self.isOurs($0, known: known) } ?? false
        let realOurs = real.map { Self.isOurs($0, known: known) } ?? false
        let goodReal = real != nil && !realOurs
        let goodBackup = backup.map { !Self.isOurs($0, known: known) && Int64($0.count) >= needed } ?? false

        if let target, !targetOurs {
            // Steam's own file is in place: keep it as the original.
            let size = Int64(target.count)
            if size < needed {
                if goodReal { return .leaveToSteam }
                throw SteamError.webHelperTooSmall(found: size, needed: needed)
            }
            return .install(size: size, moveOriginal: true, repair: real != nil || backup != nil)
        }
        if goodReal, let real {
            guard Int64(real.count) >= needed else {
                throw SteamError.webHelperTooSmall(found: Int64(real.count), needed: needed)
            }
            if let target, target.count == real.count, isCurrent(target) {
                return backup == nil ? .upToDate : .removeBackup
            }
            // Missing, wrong size, or an older helper of ours: only the helper is written again.
            return .install(size: Int64(real.count), moveOriginal: false, repair: true)
        }
        if goodBackup, let backup { return .restoreBackup(size: Int64(backup.count)) }
        var ours: [String] = []
        if targetOurs { ours.append(Self.targetName) }
        if realOurs { ours.append(Self.realName) }
        return .needsFirstStart(remove: ours)
    }

    // MARK: Perform

    /// Carries out a plan. Throws `webHelperFailed` if a step does not work.
    func perform(_ plan: Plan) throws {
        switch plan {
        case .upToDate, .leaveToSteam:
            return
        default:
            // Looked at again, so that nothing is ever written through a link.
            guard case .directory = try SteamPaths.kind(bottle, SteamPaths.webHelperFolder) else {
                throw SteamError.webHelperFailed("Steam's window helper folder is missing.")
            }
        }
        switch plan {
        case .upToDate, .leaveToSteam:
            return
        case .removeBackup:
            try remove(Self.backupName)
            try afterStep?(.backupRemoved)
        case .restoreBackup:
            if try size(Self.realName) != nil { try remove(Self.realName) }   // ours, so nothing is lost
            try rename(Self.backupName, Self.realName)
            try afterStep?(.backupRestored)
        case .needsFirstStart(let remove):
            for name in remove { try self.remove(name) }
        case .install(let size, let moveOriginal, _):
            try removeLeftover()
            try writeHelper(size: size)
            try afterStep?(.helperWritten)
            if moveOriginal {
                if try self.size(Self.realName) != nil {
                    if try self.size(Self.backupName) != nil { try remove(Self.backupName) }
                    try rename(Self.realName, Self.backupName)
                    try afterStep?(.backupMade)
                }
                try rename(Self.targetName, Self.realName)
                try afterStep?(.originalKept)
            }
            try rename(Self.temporaryName, Self.targetName)
            try afterStep?(.helperPlaced)
            switch try self.plan() {
            case .upToDate: break
            case .removeBackup:
                try remove(Self.backupName)
                try afterStep?(.backupRemoved)
            default:
                throw SteamError.webHelperFailed("the files were not as expected afterwards.")
            }
        }
    }

    private func remove(_ name: String) throws {
        guard unlink(file(name)) == 0 || errno == ENOENT else { throw failure("removing \(name)") }
    }

    private func removeLeftover() throws {
        var info = stat()
        guard lstat(file(Self.temporaryName), &info) == 0 else { return }
        if info.st_mode & S_IFMT == S_IFDIR { throw SteamError.unsafePath(Self.temporaryName) }
        try remove(Self.temporaryName)
        try afterStep?(.leftoverRemoved)
    }

    private func writeHelper(size: Int64) throws {
        let path = file(Self.temporaryName)
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard fd >= 0 else { throw failure("creating the temporary file") }
        var ok = true
        helper.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let n = write(fd, raw.baseAddress! + done, raw.count - done)
                if n <= 0 { ok = false; return }
                done += n
            }
        }
        // Zero padding: extending the file reads back as zero bytes.
        if ok { ok = ftruncate(fd, off_t(size)) == 0 }
        if ok { ok = fsync(fd) == 0 }
        close(fd)
        if !ok {
            unlink(path)
            throw failure("writing the temporary file")
        }
    }

    private func rename(_ from: String, _ to: String) throws {
        guard Darwin.rename(file(from), file(to)) == 0 else { throw failure("renaming \(from)") }
    }

    private func failure(_ what: String) -> SteamError {
        SteamError.webHelperFailed("\(what) failed: \(String(cString: strerror(errno))).")
    }

    // MARK: Steam's first update, and updates while Steam runs

    /// True if the file Steam downloads exists (and is big enough to be real).
    func downloadedFileExists() -> Bool {
        guard let size = try? size(Self.targetName) else { return false }
        return size >= Int64(helper.count)
    }

    /// Size, change time and file number of the file in place: cheap to compare.
    func targetStamp() -> String {
        var info = stat()
        guard lstat(file(Self.targetName), &info) == 0 else { return "missing" }
        return "\(info.st_size) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec) \(info.st_ino)"
    }

    /// A description of the downloaded file's folder, Steam's own folder (files only) and its
    /// `package` folder, with sizes and change times; `*.log` files are left out because Steam and the
    /// helper keep writing them. While Steam is still updating, it keeps changing.
    func updateSignature() -> String {
        let steam = SteamPaths.path(bottle, SteamPaths.steamFolder)
        return [Self.listing(folder, folders: true),
                Self.listing(steam, folders: false),
                Self.listing(steam + "/package", folders: true)].joined(separator: "\n--\n")
    }

    private static func listing(_ path: String, folders: Bool) -> String {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [])
            .filter { !$0.lowercased().hasSuffix(".log") }.sorted()
        return names.map { name -> String in
            var info = stat()
            guard lstat(path + "/" + name, &info) == 0 else { return name }
            if info.st_mode & S_IFMT == S_IFDIR && !folders { return name + "/" }
            return "\(name) \(info.st_size) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
        }.joined(separator: "\n")
    }
}
