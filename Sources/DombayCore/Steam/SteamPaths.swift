import Foundation

/// Where Windows Steam lives inside its bottle, and safe ways to look there.
enum SteamPaths {
    static let steamFolder = ["drive_c", "Program Files (x86)", "Steam"]
    static let steamExe = steamFolder + ["steam.exe"]
    static let windowsSteamExe = #"C:\Program Files (x86)\Steam\steam.exe"#
    static let windowsInstaller = #"C:\SteamSetup.exe"#
    static let webHelperFolder = steamFolder + ["bin", "cef", "cef.win64"]

    enum Kind: Equatable {
        case missing
        case file(size: Int64)
        case directory
    }

    static func path(_ bottle: Bottle, _ components: [String]) -> String {
        ([bottle.url.standardizedFileURL.path] + components).joined(separator: "/")
    }

    /// Looks at the item at `components` below the bottle without following a
    /// link anywhere. A link or odd item on the way, or at the end, is refused,
    /// so nothing is ever read or changed outside the bottle.
    static func kind(_ bottle: Bottle, _ components: [String]) throws -> Kind {
        var path = bottle.url.standardizedFileURL.path
        guard let root = lstatMode(path), root & S_IFMT == S_IFDIR else {
            throw WineError.notARealFolder(bottle.name)
        }
        for (index, name) in components.enumerated() {
            path += "/" + name
            let shown = components[0...index].joined(separator: "/")
            var info = stat()
            guard lstat(path, &info) == 0 else {
                if errno == ENOENT || errno == ENOTDIR { return .missing }
                throw SteamError.unsafePath(shown)
            }
            let last = index == components.count - 1
            switch info.st_mode & S_IFMT {
            case S_IFDIR where !last: continue
            case S_IFDIR: return .directory
            case S_IFREG where last: return .file(size: Int64(info.st_size))
            default: throw SteamError.unsafePath(shown)
            }
        }
        return .directory
    }

    /// Written into a bottle when setup creates it and removed as the very last step of setup.
    static let unfinishedMarker = ".dombay-setup-unfinished"

    static func isMarkedUnfinished(_ bottle: Bottle) -> Bool {
        lstatMode(bottle.url.standardizedFileURL.path + "/" + unfinishedMarker) != nil
    }

    static func hasSteamExe(_ bottle: Bottle) throws -> Bool {
        if case .file = try kind(bottle, steamExe) { return true }
        return false
    }
}

/// What an earlier Steam left in a bottle. Looks only a few levels into
/// `drive_c`, never into `windows`, and never follows links.
struct SteamTraces {
    var steamExe = false
    var steamapps: [String] = []
    var userdata: [String] = []

    var hasAny: Bool { steamExe || !steamapps.isEmpty || !userdata.isEmpty || unreadable }

    /// A folder below `drive_c` could not be looked into, so games or saves may be in it.
    var unreadable = false

    /// Saves or other files of the user in the Windows user folders (never looked into more than needed).
    var userFolderData = false

    /// Games: a `steamapps` folder with an app manifest or something in `common`. Saves: something in
    /// `userdata`, or files in the user folders (see `userFoldersHoldData`).
    var hasGamesOrSaves: Bool {
        // A folder that cannot be read counts as holding data.
        func isEmpty(_ path: String) -> Bool {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return false }
            return names.isEmpty
        }
        if unreadable || userFolderData || userdata.contains(where: { !isEmpty($0) }) { return true }
        return steamapps.contains { folder in
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return true }
            if names.contains(where: { $0.lowercased().hasPrefix("appmanifest_") }) { return true }
            guard let common = names.first(where: { $0.lowercased() == "common" }) else { return false }
            return !isEmpty(folder + "/" + common)
        }
    }

    /// Folders that Wine and Steam fill by themselves, relative to a user's `AppData`.
    private static let ownAppData: Set<String> = [
        "local/steam", "local/temp", "local/microsoft", "local/wine", "local/crashdumps",
        "roaming/microsoft", "roaming/wine", "locallow/microsoft",
    ]

    /// True if `Documents`, `Saved Games` or `AppData` of any user (except `Public`) holds a file or link,
    /// or cannot be looked into. Empty folders, and what Wine and Steam make themselves, do not count.
    static func userFoldersHoldData(_ bottle: Bottle) -> Bool {
        let users = bottle.url.standardizedFileURL.path + "/drive_c/users"
        guard let mode = lstatMode(users) else { return false }
        guard mode & S_IFMT == S_IFDIR, let names = try? FileManager.default.contentsOfDirectory(atPath: users) else {
            return true
        }
        for user in names where user.lowercased() != "public" {
            for folder in ["Documents", "Saved Games", "AppData"] {
                if holdsData(users + "/" + user + "/" + folder, relative: folder == "AppData" ? "" : nil) { return true }
            }
        }
        return false
    }

    /// `relative` is the path below `AppData` (lowercased), or nil outside `AppData`.
    private static func holdsData(_ path: String, relative: String?) -> Bool {
        guard let mode = lstatMode(path) else { return false }
        guard mode & S_IFMT == S_IFDIR else { return true }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return true }
        for name in names {
            let child = path + "/" + name
            let rel = relative.map { $0.isEmpty ? name.lowercased() : $0 + "/" + name.lowercased() }
            if let rel, ownAppData.contains(rel) { continue }
            guard let m = lstatMode(child) else { continue }
            if m & S_IFMT != S_IFDIR { return true }
            if holdsData(child, relative: rel) { return true }
        }
        return false
    }

    static func scan(_ bottle: Bottle, maxDepth: Int = 4) -> SteamTraces {
        var traces = SteamTraces()
        func walk(_ path: String, depth: Int) {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else {
                if lstatMode(path) != nil { traces.unreadable = true }   // there, but cannot be looked into
                return
            }
            for name in names {
                let full = path + "/" + name
                guard let mode = lstatMode(full) else { continue }
                let lower = name.lowercased()
                if mode & S_IFMT == S_IFREG, lower == "steam.exe" { traces.steamExe = true }
                guard mode & S_IFMT == S_IFDIR else { continue }
                if lower == "steamapps" { traces.steamapps.append(full) }
                if lower == "userdata" { traces.userdata.append(full) }
                if depth < maxDepth, !(depth == 1 && lower == "windows") { walk(full, depth: depth + 1) }
            }
        }
        walk(bottle.url.standardizedFileURL.path + "/drive_c", depth: 1)
        traces.userFolderData = userFoldersHoldData(bottle)
        return traces
    }
}
