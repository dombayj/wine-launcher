import Foundation

/// One game store on the home screen. The view models only know this protocol, so they can be tested
/// with a fake, and another store can be added later with its own code.
public protocol GameStore: Sendable {
    /// The name the user sees, for example "Steam".
    var name: String { get }

    /// True if the store is set up. Throws if it cannot be used at all, for example because Wine is missing.
    func isSetUp() throws -> Bool

    /// Installs the store. Cancelling the task cancels the setup.
    func setUp(events: StoreEvents) async throws

    /// Opens the store, or brings its window to the front. Asking again while it runs gives the same session.
    func open(events: StoreEvents) async throws -> any StoreSession

    /// Closes the store, then the rest of its bottle, for at most about `timeout`. Never forces anything.
    func close(timeout: Duration, onMacAccess: @escaping @Sendable (String) -> Void) async throws -> StoreCloseResult

    /// Stops everything in the store's bottle. Only after the user chose it.
    func forceQuit() async throws

    /// Turns an error thrown by this store into something to show.
    func failure(for error: any Error) -> StoreFailure
}

/// What a store tells while it works. The calls may come from any thread.
public struct StoreEvents: Sendable {
    public let stage: @Sendable (StoreStage) -> Void
    /// A link to a Mac disk could not be removed; the text says why.
    public let macAccess: @Sendable (String) -> Void
    /// The store updated itself while open and undid Dombay's fix.
    public let needsRestart: @Sendable () -> Void

    public init(stage: @escaping @Sendable (StoreStage) -> Void = { _ in },
                macAccess: @escaping @Sendable (String) -> Void = { _ in },
                needsRestart: @escaping @Sendable () -> Void = {}) {
        self.stage = stage
        self.macAccess = macAccess
        self.needsRestart = needsRestart
    }
}

/// One step of a setup or opening, in plain words.
public struct StoreStage: Equatable, Sendable {
    public let title: String
    public let detail: String?
    /// Only if it is really measured; nil shows a bar that just moves.
    public let progress: StoreProgress?

    public init(_ title: String, detail: String? = nil, progress: StoreProgress? = nil) {
        self.title = title
        self.detail = detail
        self.progress = progress
    }
}

/// Measured progress of a step.
public struct StoreProgress: Equatable, Sendable {
    /// From 0 to 1.
    public let fraction: Double
    /// For example "35% (118 of 336 MB)".
    public let text: String

    public init(fraction: Double, text: String) {
        self.fraction = min(1, max(0, fraction))
        self.text = text
    }
}

/// The running store. It ends when all programs of its bottle have finished.
public protocol StoreSession: AnyObject, Sendable {
    func waitForEnd() async -> StoreSessionEnd
}

public struct StoreSessionEnd: Equatable, Sendable {
    /// Set if this should be shown as a failure.
    public let failure: StoreFailure?
    /// Set if a link to a Mac disk could not be removed while it ran.
    public let macAccess: String?

    public init(failure: StoreFailure? = nil, macAccess: String? = nil) {
        self.failure = failure
        self.macAccess = macAccess
    }
}

public enum StoreCloseResult: Equatable, Sendable {
    case finished
    /// The store itself has not finished.
    case stillRunning
    /// The store has finished, but these programs have not.
    case programsStillRunning([String])
}

public struct StoreFailure: Equatable, Sendable {
    public let title: String
    public let message: String
    /// The log that belongs to this failure, if the error names one.
    public let logFile: URL?

    public init(title: String, message: String, logFile: URL? = nil) {
        self.title = title
        self.message = message
        self.logFile = logFile
    }
}
