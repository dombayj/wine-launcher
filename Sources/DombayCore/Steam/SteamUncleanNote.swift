import Foundation

/// A note in the bottle folder (outside `drive_c`) that says: Steam may have ended without a clean
/// shutdown. After such an end, real Steam checks checksums at its next start, finds Dombay's helper in
/// place of its own `steamwebhelper.exe` and replaces it, which gives a black window. So the next open
/// repairs that first.
///
/// It is written, and made durable, before every start of `steam.exe` with the fix in place, and removed
/// only by a session whose Steam and programs all ended by themselves in a normal way. Whenever there is
/// doubt it stays: a repair that was not needed costs seconds, a missing one costs a black window.
enum SteamUncleanNote {
    static let fileName = ".dombay-steam-unclean"

    private static func path(_ bottle: Bottle) -> String {
        bottle.url.standardizedFileURL.path + "/" + fileName
    }

    /// True for anything at that path, a link or a folder too.
    static func exists(_ bottle: Bottle) -> Bool { lstatMode(path(bottle)) != nil }

    /// Does nothing if the note is already there.
    static func write(_ bottle: Bottle) throws {
        if let mode = lstatMode(path(bottle)) {
            if mode & S_IFMT == S_IFREG { return }
            throw SteamError.cannotRemember("\(fileName) is not an ordinary file.")
        }
        let fd = Darwin.open(path(bottle), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw SteamError.cannotRemember(String(cString: strerror(errno)) + ".") }
        let text = Array("Steam may not have ended cleanly. Dombay repairs its fix at the next open.\n".utf8)
        let ok = Darwin.write(fd, text, text.count) == text.count && fcntl(fd, F_FULLFSYNC) == 0
        Darwin.close(fd)
        guard ok else {
            unlink(path(bottle))
            throw SteamError.cannotRemember(String(cString: strerror(errno)) + ".")
        }
        syncFolder(bottle)
    }

    static func remove(_ bottle: Bottle) throws {
        guard unlink(path(bottle)) == 0 || errno == ENOENT else {
            throw SteamError.cannotRemember(String(cString: strerror(errno)) + ".")
        }
        syncFolder(bottle)
    }

    private static func syncFolder(_ bottle: Bottle) {
        let fd = Darwin.open(bottle.url.standardizedFileURL.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        _ = fcntl(fd, F_FULLFSYNC)
        Darwin.close(fd)
    }
}
