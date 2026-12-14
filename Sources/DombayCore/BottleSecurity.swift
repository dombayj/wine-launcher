import Foundation

/// File type bits of the item itself (a link is not followed); nil if missing.
func lstatMode(_ path: String) -> mode_t? {
    var info = stat()
    return lstat(path, &info) == 0 ? info.st_mode : nil
}

func realPath(_ path: String) -> String? {
    guard let p = Darwin.realpath(path, nil) else { return nil }
    defer { free(p) }
    return String(cString: p)
}

/// What `BottleSecurity.secure` did. Paths are relative to the bottle.
public struct SecurityReport: Equatable, Sendable {
    public var removedLinks: [String] = []
    public var replacedFolders: [String] = []
    /// Entries in `dosdevices` that are not links; they were left alone.
    public var leftAlone: [String] = []
    /// Links directly in `drive_c` that lead outside the bottle. Only reported,
    /// not changed (see `BottleSecurity` for the limit).
    public var outsideLinks: [String] = []
}

/// Cuts a bottle off from the Mac's files. This is not a sandbox: Wine can
/// still reach Mac files by other ways. Safe to repeat.
///
/// Everything is checked first and changed after, so a refusal changes nothing.
/// Only links inside the bottle are removed; their targets are never touched,
/// and nothing is read or written through a link.
///
/// What is checked:
/// - `dosdevices`: every link except `c:` is removed (`c:` must lead to the
///   bottle's own `drive_c`, compared by real path).
/// - Windows user folders (`drive_c/users/*`), at every depth, never entering
///   links: a link that leads outside the bottle is replaced by an empty
///   private folder.
/// - Links directly in `drive_c` that lead outside are only reported. Deeper
///   levels of `drive_c` (the games, Windows, Program Files) are not scanned,
///   so this stays quick with large games.
///
/// Not protected: a program changing the bottle at the very moment this runs.
public enum BottleSecurity {
    private enum Action {
        case replaceWithFolder(path: String, shown: String)
    }

    private struct Context {
        let root: String
        let realRoot: String
        let driveC: String
        let driveExists: Bool

        init(_ bottle: Bottle) throws {
            root = bottle.url.standardizedFileURL.path
            guard let mode = lstatMode(root), mode & S_IFMT == S_IFDIR else {
                throw WineError.notARealFolder(bottle.name)
            }
            realRoot = realPath(root) ?? root
            driveC = root + "/drive_c"
            // drive_c must be a real folder, or `c:` and the users would lead outside.
            if let m = lstatMode(driveC) {
                if m & S_IFMT != S_IFDIR { throw WineError.unsafeLink("drive_c") }
                driveExists = true
            } else {
                driveExists = false
            }
        }

        func isInside(_ real: String) -> Bool { real == realRoot || real.hasPrefix(realRoot + "/") }
    }

    @discardableResult
    public static func secure(_ bottle: Bottle) throws -> SecurityReport {
        let ctx = try Context(bottle)
        var report = SecurityReport()
        var actions: [Action] = []
        let plan = try sweepDrives(ctx, remove: false)   // looks only
        if let problem = plan.problem { throw problem }
        report.leftAlone = plan.leftAlone
        try planUsers(ctx, &actions)
        try planDriveCLinks(ctx, &report)
        try apply(actions, ctx, &report)
        let done = try sweepDrives(ctx, remove: true)
        if let problem = done.problem { throw problem }
        report.removedLinks = done.removed
        return report
    }

    /// Only the `dosdevices` part of `secure`: removes every link except `c:`.
    /// Cheap enough to repeat while Wine runs. If one thing fails (a wrong
    /// `c:`, a link that cannot be removed) the rest is still removed, then the
    /// first problem is thrown.
    @discardableResult
    static func removeDriveLinks(_ bottle: Bottle) throws -> SecurityReport {
        let sweep = try sweepDrives(try Context(bottle), remove: true)
        if let problem = sweep.problem { throw problem }
        return SecurityReport(removedLinks: sweep.removed, leftAlone: sweep.leftAlone)
    }

    // MARK: - Planning

    private struct Sweep {
        var removed: [String] = []
        var leftAlone: [String] = []
        var problem: WineError?
    }

    /// Goes through `dosdevices` and (if `remove`) removes every link but `c:`.
    /// The folder is opened once without following links, and everything is
    /// done relative to that descriptor, so swapping the folder for a link
    /// cannot make this touch anything elsewhere. A link that is already gone
    /// counts as removed (another pass may have been faster).
    private static func sweepDrives(_ ctx: Context, remove: Bool) throws -> Sweep {
        var sweep = Sweep()
        let fd = open(ctx.root + "/dosdevices", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else {
            switch errno {
            case ENOENT: return sweep
            case ELOOP, ENOTDIR: throw WineError.unsafeLink("dosdevices")
            default: throw WineError.cannotSecure("dosdevices", reason: String(cString: strerror(errno)))
            }
        }
        defer { close(fd) }
        func fail(_ error: WineError) { sweep.problem = sweep.problem ?? error }

        for name in try entries(of: fd).sorted() {
            let shown = "dosdevices/" + name
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno != ENOENT { fail(.cannotSecure(shown, reason: String(cString: strerror(errno)))) }
                continue
            }
            guard info.st_mode & S_IFMT == S_IFLNK else {
                sweep.leftAlone.append(shown)
                continue
            }
            if name == "c:" {
                do { try checkC(ctx.root + "/dosdevices/c:", dos: ctx.root + "/dosdevices", ctx) } catch { fail(error as! WineError) }
            } else if !remove || unlinkat(fd, name, 0) == 0 || errno == ENOENT {
                sweep.removed.append(shown)
            } else {
                fail(.cannotSecure(shown, reason: String(cString: strerror(errno))))
            }
        }
        return sweep
    }

    private static func entries(of fd: Int32) throws -> [String] {
        let copy = dup(fd)
        guard copy >= 0, let dir = fdopendir(copy) else {
            let reason = String(cString: strerror(errno))
            if copy >= 0 { close(copy) }
            throw WineError.cannotSecure("dosdevices", reason: reason)
        }
        defer { closedir(dir) }
        var names: [String] = []
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }

    /// `c:` must lead to the bottle's own drive_c, compared by real path (so
    /// `../drive_c/x/..` with `x` a link outside is refused).
    private static func checkC(_ entry: String, dos: String, _ ctx: Context) throws {
        let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: entry)) ?? ""
        if ctx.driveExists {
            if let real = realPath(entry), real == realPath(ctx.driveC) { return }
        } else if realPath(entry) == nil {
            // drive_c does not exist yet: nothing can lead outside through it.
            let text = URL(fileURLWithPath: target, relativeTo: URL(fileURLWithPath: dos)).standardizedFileURL.path
            if text == ctx.driveC { return }
        }
        throw WineError.driveCDoesNotPointHome(target)
    }

    private static func planUsers(_ ctx: Context, _ actions: inout [Action]) throws {
        guard ctx.driveExists else { return }
        let users = ctx.driveC + "/users"
        guard let usersMode = lstatMode(users) else { return }
        guard usersMode & S_IFMT == S_IFDIR else { throw WineError.unsafeLink("drive_c/users") }
        for user in try list(users, "drive_c/users").sorted() {
            let home = users + "/" + user
            guard let homeMode = lstatMode(home) else { continue }
            if homeMode & S_IFMT == S_IFLNK { throw WineError.unsafeLink("drive_c/users/" + user) }
            guard homeMode & S_IFMT == S_IFDIR else { continue }
            try walk(home, "drive_c/users/" + user, ctx, &actions)
        }
    }

    /// Looks at every entry below `path`, entering real folders only.
    private static func walk(_ path: String, _ shown: String, _ ctx: Context, _ actions: inout [Action]) throws {
        // Things may appear and vanish while a program runs: skip what is gone.
        for name in try list(path, shown, missingIsEmpty: true).sorted() {
            let entry = path + "/" + name
            let entryShown = shown + "/" + name
            switch (lstatMode(entry) ?? 0) & S_IFMT {
            case S_IFLNK:
                // Inside the bottle is fine. A dangling link leads nowhere we
                // can vouch for, so it is replaced.
                if let real = realPath(entry), ctx.isInside(real) { continue }
                actions.append(.replaceWithFolder(path: entry, shown: entryShown))
            case S_IFDIR:
                try walk(entry, entryShown, ctx, &actions)
            default:
                continue
            }
        }
    }

    private static func planDriveCLinks(_ ctx: Context, _ report: inout SecurityReport) throws {
        guard ctx.driveExists else { return }
        for name in try list(ctx.driveC, "drive_c").sorted() {
            let entry = ctx.driveC + "/" + name
            guard (lstatMode(entry) ?? 0) & S_IFMT == S_IFLNK else { continue }
            if let real = realPath(entry), ctx.isInside(real) { continue }
            report.outsideLinks.append("drive_c/" + name)
        }
    }

    // MARK: - Doing

    private static func apply(_ actions: [Action], _ ctx: Context, _ report: inout SecurityReport) throws {
        for action in actions {
            switch action {
            case .replaceWithFolder(let path, let shown):
                if try replaceWithFolder(path, shown, ctx) { report.replacedFolders.append(shown) }
            }
        }
    }

    /// Replaces a link that leads outside by an empty private folder. Returns
    /// false if there is nothing left to replace. A running program may change
    /// things meanwhile, so each try looks again first: only a link that still
    /// leads outside is removed, never a real file or folder.
    private static func replaceWithFolder(_ path: String, _ shown: String, _ ctx: Context) throws -> Bool {
        let parent = (path as NSString).deletingLastPathComponent
        var removed = false
        var reason = ""
        for _ in 0..<20 {
            if let mode = lstatMode(path) {
                guard mode & S_IFMT == S_IFLNK else { return false }
                if let real = realPath(path), ctx.isInside(real) { return false }
                if unlink(path) != 0 {
                    if errno == ENOENT { continue }   // vanished meanwhile
                    throw WineError.cannotSecure(shown, reason: String(cString: strerror(errno)))
                }
                removed = true
            } else if !removed || lstatMode(parent) == nil {
                return false   // the link, or the folder it was in, is gone
            }
            if mkdir(path, 0o700) == 0 { return true }
            let code = errno
            reason = String(cString: strerror(code))
            // EEXIST: something new is there. EINVAL: macOS is deleting the parent.
            guard [EEXIST, ENOENT, ENOTDIR, EINVAL].contains(code) else { break }
            usleep(1000)
        }
        throw WineError.cannotSecure(shown, reason: reason)
    }

    private static func list(_ path: String, _ shown: String, missingIsEmpty: Bool = false) throws -> [String] {
        do { return try FileManager.default.contentsOfDirectory(atPath: path) }
        catch {
            if missingIsEmpty, isMissing(error) { return [] }
            throw WineError.cannotSecure(shown, reason: (error as NSError).localizedDescription)
        }
    }

    /// "No such file" or "not a folder any more", as opposed to real trouble.
    private static func isMissing(_ error: Error) -> Bool {
        let ns = error as NSError
        let posix = ns.domain == NSPOSIXErrorDomain ? ns
            : ns.userInfo[NSUnderlyingErrorKey] as? NSError
        if let posix, posix.domain == NSPOSIXErrorDomain {
            return posix.code == Int(ENOENT) || posix.code == Int(ENOTDIR)
        }
        return ns.domain == NSCocoaErrorDomain
            && (ns.code == NSFileReadNoSuchFileError || ns.code == NSFileNoSuchFileError)
    }

    // MARK: - Layout before Wine first runs

    private static let privateFolders = ["Desktop", "Documents", "Downloads", "Music", "Pictures", "Videos"]

    /// Creates what is missing of: `drive_c`, `dosdevices` with only `c:`
    /// (`../drive_c`), and real private (0700) user folders in
    /// `drive_c/users/<userName>`. With these in place Wine does not create
    /// `z:` or links to the Mac's folders. Anything that already exists is left
    /// exactly as it is. A link where `drive_c`, `dosdevices`, `users` or the
    /// user's own folder should be is refused; a link in place of Desktop and
    /// the like is left for `secure` to replace.
    public static func seedPrivateLayout(_ bottle: Bottle, userName: String = NSUserName()) throws {
        let ctx = try Context(bottle)
        guard !userName.isEmpty, userName != ".", userName != "..",
              !userName.contains("/"), !userName.contains("\0") else {
            throw WineError.cannotSecure(userName, reason: "that is not a usable user folder name.")
        }
        let drive = ctx.driveC
        try ensureFolder(drive, "drive_c", 0o755)
        try ensureFolder(ctx.root + "/dosdevices", "dosdevices", 0o755)
        let c = ctx.root + "/dosdevices/c:"
        if lstatMode(c) == nil {
            do { try FileManager.default.createSymbolicLink(atPath: c, withDestinationPath: "../drive_c") }
            catch { throw WineError.cannotSecure("dosdevices/c:", reason: (error as NSError).localizedDescription) }
        }
        try ensureFolder(drive + "/users", "drive_c/users", 0o755)
        let home = drive + "/users/" + userName
        try ensureFolder(home, "drive_c/users/" + userName, 0o755)
        for name in privateFolders where lstatMode(home + "/" + name) == nil {
            try ensureFolder(home + "/" + name, "drive_c/users/\(userName)/\(name)", 0o700)
        }
    }

    private static func ensureFolder(_ path: String, _ shown: String, _ permissions: Int) throws {
        if let mode = lstatMode(path) {
            guard mode & S_IFMT == S_IFDIR else { throw WineError.unsafeLink(shown) }
            return
        }
        do {
            try FileManager.default.createDirectory(
                atPath: path, withIntermediateDirectories: false,
                attributes: [.posixPermissions: permissions])
        } catch {
            throw WineError.cannotSecure(shown, reason: (error as NSError).localizedDescription)
        }
    }
}
