import Foundation

/// The steps `SteamStore.setUp` and `SteamStore.open` report, so a screen can show them.
public enum SteamProgress: Equatable, Sendable {
    case preparing
    case downloading
    case installing
    case applyingFixes
    /// Steam is started once so that it can download its own update.
    case updating
    /// The same, while Steam says how much of its update it has downloaded.
    case downloadingUpdate(doneKB: Int64, totalKB: Int64)
    /// A Steam update replaced the black-window fix; it is being put back.
    case repairing
    /// Direct3D 11 for Pummel Party is being put in the bottle (only when there is something to do).
    case settingUpDirectX11
}

/// Things that can go wrong with Windows Steam. `description` is a plain
/// sentence that can be shown to the user as it is.
public enum SteamError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case helperMissing(path: String)
    case helperInvalid(path: String)
    case alreadySetUp
    case notSetUp
    case bottleHasData(String)
    case bottleNotOurs(String)
    case prepareFailed(logFile: URL)
    case downloadFailed(String)
    case badDownloadStatus(Int)
    case insecureDownload(String)
    case notAWindowsProgram
    case badDownloadSize(Int)
    case cannotWriteInstaller(String)
    case steamNotFound(expected: String)
    case registryFailed(key: String, logFile: URL)
    case unsafePath(String)
    case webHelperTooSmall(found: Int64, needed: Int64)
    case webHelperFailed(String)
    case steamEndedBeforeUpdate(logFile: URL)
    case updateTookTooLong
    case steamIsRunning
    case cannotCheckSteam(logFile: URL)
    case stillRunningAfterStop
    case anotherDombayRunning
    case steamWouldNotClose
    case setupFailedAndCleanupFailed(original: String, cleanup: String)
    case programsLeftRunning(original: String)
    case cannotRemember(String)

    public var description: String {
        switch self {
        case .helperMissing(let path):
            return "Dombay's own helper file for Steam's window is missing at \"\(path)\", so Steam was not started or set up."
        case .helperInvalid(let path):
            return "The file at \"\(path)\" is not a helper made by Dombay, so Steam was not started or set up."
        case .alreadySetUp:
            return "Steam is already installed in its bottle, so it was not set up again."
        case .notSetUp:
            return "Steam is not installed yet. Set it up first."
        case .bottleHasData(let name):
            return "The bottle \"\(name)\" exists and already holds Steam folders such as games or saved data, so it was not touched. Remove it yourself if you really want to start again."
        case .bottleNotOurs(let name):
            return "A bottle named \"\(name)\" already exists, but it was not left by an unfinished setup of Dombay, so it was not touched. Rename or remove it yourself."
        case .prepareFailed:
            return "Wine could not prepare Steam's bottle. Show the log for details."
        case .downloadFailed(let reason):
            return "Steam's installer could not be downloaded: \(reason)"
        case .badDownloadStatus(let code):
            return "Steam's download server answered with status \(code) instead of 200, so the installer was not used."
        case .insecureDownload(let url):
            return "The download was sent somewhere that is not a secure HTTPS address (\(url)), so the installer was not used."
        case .notAWindowsProgram:
            return "The downloaded file is not a Windows program, so it was not used."
        case .badDownloadSize(let size):
            return "The downloaded installer has an unreasonable size (\(size) bytes), so it was not used."
        case .cannotWriteInstaller(let reason):
            return "The installer could not be copied into the bottle: \(reason)"
        case .steamNotFound(let expected):
            return "Steam was not found at \(expected). The installer was probably cancelled or another folder was chosen. Try again and keep the suggested folder."
        case .registryFailed(let key, _):
            return "A setting could not be written for Wine (\(key)). Show the log for details."
        case .unsafePath(let what):
            return "\"\(what)\" is a link or not the kind of item expected, so Steam's files were not touched."
        case .webHelperTooSmall(let found, let needed):
            return "Steam's window helper file is only \(found) bytes, too small to hold Dombay's fix (\(needed) bytes), so nothing was changed."
        case .webHelperFailed(let reason):
            return "The fix for Steam's black window could not be applied: \(reason)"
        case .steamEndedBeforeUpdate:
            return "Steam closed before it had finished updating itself. Show the log for details."
        case .updateTookTooLong:
            return "Steam took too long to finish updating itself. Check your internet connection and try again."
        case .steamIsRunning:
            return "Steam is running, so its files were not changed. Close Steam first."
        case .cannotCheckSteam:
            return "Wine could not tell whether Steam is running. Show the log for details."
        case .stillRunningAfterStop:
            return "Some Windows programs are still running although they were told to stop. They may be stuck; restarting the Mac may be needed."
        case .anotherDombayRunning:
            return "Another copy of Dombay is already running and looks after Steam. Close it first."
        case .steamWouldNotClose:
            return "Steam did not close by itself. Close it yourself and try again."
        case .setupFailedAndCleanupFailed(let original, let cleanup):
            return "\(original) The unfinished bottle could not be cleaned up either: \(cleanup)"
        case .programsLeftRunning(let original):
            return "\(original) Programs in Steam's bottle are still running and were left alone. Close them, or use Force Quit."
        case .cannotRemember(let reason):
            return "Dombay could not write its note that Steam is running (\(reason)), so Steam was not started."
        }
    }

    public var errorDescription: String? { description }
}
