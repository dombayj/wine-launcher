import Foundation

/// How a session ended.
public struct SteamSessionResult: Equatable, Sendable {
    /// From the start of the session to the moment the bottle's Wine programs had all finished.
    public let duration: Duration
    /// True if Steam was started by this session and `steam.exe` itself ended within
    /// `SteamTimings.quickEnd` with a failure, or without Steam being there afterwards. A screen
    /// should show that as a failure.
    public let endedQuickly: Bool
    /// The exit status of the first `steam.exe`; nil if the session took over a running Steam.
    public let exitStatus: Int32?
    /// The first problem removing a link to a Mac disk. The bottle may then
    /// have been able to reach Mac files. Never ignore it.
    public let driveLinkError: WineError?
    /// Any other problem the session met, in plain words (also a failed second start of Steam).
    public let problem: String?
    public let logFile: URL
}

/// Windows Steam running in its bottle. It lasts until all of the bottle's
/// Wine programs have finished, not only the first `steam.exe`, because Steam
/// restarts itself after updates. While it lasts, links to Mac disks are
/// removed again and again.
public final class SteamSession: @unchecked Sendable {
    public let bottle: Bottle
    public var logFile: URL { log.url }
    let log: WineLog
    /// Set when the first `steam.exe` has been handed to Wine, and when it has ended.
    let firstRunLaunched = Flag()
    let firstRunEnded = Flag()
    /// Set by `forceQuit` once it has confirmed that the bottle's programs are gone. A session that cannot
    /// get an answer from Wine ends then, instead of trying for ever.
    let endRequested = Flag()
    /// Set as soon as there is any doubt that Steam and the bottle's programs end by themselves in a normal
    /// way: a takeover (Steam was started by something that may be gone), a stop or force quit, a first
    /// `steam.exe` that failed. Set before the stop is issued, so a session that ends because of it
    /// can never look clean. Then the session leaves the note for an unclean end.
    let unclean = Flag()
    let takeOver: Bool
    let problems = FirstValue<String>()
    private let lock = NSLock()
    private var done = false
    private var ending = false
    private var relaunches: [Flag] = []
    private var task: Task<SteamSessionResult, Never>?

    init(bottle: Bottle, log: WineLog, takeOver: Bool) {
        self.bottle = bottle
        self.log = log
        self.takeOver = takeOver
        if takeOver { firstRunLaunched.set(); firstRunEnded.set(); unclean.set() }
    }

    public var isFinished: Bool { lock.withLock { done } }

    /// Waits until the session is over.
    public func result() async -> SteamSessionResult {
        let task = lock.withLock { self.task }
        return await task!.value
    }

    func attach(_ task: Task<SteamSessionResult, Never>) { lock.withLock { self.task = task } }
    func markFinished() { lock.withLock { done = true } }

    /// A second `steam.exe` is about to be started in this session. False if the session is already
    /// ending, then a new session is needed. The flag must be set when it has been handed to Wine, and
    /// given to `endRelaunch` when it has ended.
    func beginRelaunch() -> Flag? {
        lock.withLock {
            guard !ending && !done else { return nil }
            let launched = Flag()
            relaunches.append(launched)
            return launched
        }
    }
    func endRelaunch(_ launched: Flag) { lock.withLock { relaunches.removeAll { $0 === launched } } }

    /// True while a `steam.exe` started by this session (the first or a later one) has not ended. While
    /// no `steam.exe` is listed, such a start may still bring one.
    var startsPending: Bool { !firstRunEnded.isSet || lock.withLock { !relaunches.isEmpty } }
    /// True once every `steam.exe` this session is starting has been handed to Wine.
    var startsLaunched: Bool { firstRunLaunched.isSet && lock.withLock { relaunches.allSatisfy(\.isSet) } }

    /// The session decides to end. False while a second `steam.exe` is being started; after a true
    /// no more can be started.
    func beginEnding() -> Bool {
        lock.withLock {
            guard relaunches.isEmpty else { return false }
            ending = true
            return true
        }
    }
}

/// Keeps the first value set, from any thread.
final class FirstValue<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    func set(_ value: T) { lock.withLock { if stored == nil { stored = value } } }
    var value: T? { lock.withLock { stored } }
}
