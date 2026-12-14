import Foundation

/// Things that can go wrong when running Wine or securing a bottle.
/// `description` is a plain sentence that can be shown to the user as it is.
public enum WineError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case wineMissing(path: String)
    case notARealFolder(String)
    case cannotStart(reason: String)
    case cannotWriteLog(reason: String)
    case programOutsideBottle(String)
    case runTimedOut
    case waitTimedOut
    case stopTimedOut
    case wineserverFailed(String)
    case processWontStop
    case unsafeLink(String)
    case driveCDoesNotPointHome(String)
    case cannotSecure(String, reason: String)
    case bottleNotSafe(String)
    case bottleInUse(String)
    case logFinished
    case bottleNotPrepared(String)
    case bottleBeingSetUp(String)

    public var description: String {
        switch self {
        case .wineMissing(let path):
            return "Wine was not found or cannot be started at \"\(path)\"."
        case .notARealFolder(let name):
            return "\"\(name)\" is not a real bottle folder (it is missing, a file or a link), so Wine was not started."
        case .cannotStart(let reason):
            return "Wine could not be started: \(reason)"
        case .cannotWriteLog(let reason):
            return "The Wine log could not be created: \(reason)"
        case .programOutsideBottle(let path):
            return "\"\(path)\" is a Mac path outside the bottle. Windows programs can only be started from inside the bottle, so it was not started."
        case .runTimedOut:
            return "Wine took too long and was ended."
        case .waitTimedOut:
            return "Wine did not finish in time."
        case .stopTimedOut:
            return "Wine did not stop in time."
        case .wineserverFailed(let what):
            return "Wine's background service did not finish cleanly: \(what)"
        case .processWontStop:
            return "A Wine process did not react when it was told to stop. It may be stuck; restarting the Mac may be needed."
        case .unsafeLink(let what):
            return "\"\(what)\" is a link or not a folder, so the bottle was not touched."
        case .driveCDoesNotPointHome(let target):
            return "The C: drive of this bottle points to \"\(target)\", not to its own drive_c folder, so the bottle was not touched."
        case .cannotSecure(let what, let reason):
            return "\"\(what)\" could not be made private: \(reason)"
        case .bottleInUse(let name):
            return "This bottle is in use. \"\(name)\" already has Wine programs running, so nothing was changed. Close them first."
        case .logFinished:
            return "That log was already finished and cannot be written to any more."
        case .bottleNotPrepared(let name):
            return "The bottle \"\(name)\" has not been set up yet, so Wine was not started. Set it up first; otherwise Wine would give its programs access to the Mac's folders."
        case .bottleBeingSetUp(let name):
            return "The bottle \"\(name)\" is being set up right now, so Wine was not started. Try again when that has finished."
        case .bottleNotSafe(let name):
            return "The bottle \"\(name)\" may still be able to reach files on this Mac and is not safe to use. Remove it and create it again."
        }
    }

    public var errorDescription: String? { description }
}
