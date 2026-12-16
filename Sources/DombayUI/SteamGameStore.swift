import DombayCore
import Foundation

/// Windows Steam for the home screen: passes everything on to `SteamStore` and puts it into plain words.
public struct SteamGameStore: GameStore {
    public let name = "Steam"
    private let steam: SteamStore
    private let install: WineInstall
    private let wineInstaller: WineInstaller
    private let lastSession = LastSession()

    public init(folders: AppFolders, helper: URL) {
        self.init(folders: folders, helper: helper, wineInstaller: WineInstaller(install: folders.wine))
    }

    init(folders: AppFolders, helper: URL, wineInstaller: WineInstaller) {
        install = folders.wine
        self.wineInstaller = wineInstaller
        steam = SteamStore(runner: WineRunner(install: folders.wine, logsFolder: folders.logs),
                           bottles: BottleManager(bottlesFolder: folders.bottles), helper: helper,
                           directX11: .production(downloadsFolder: folders.downloads))
    }

    public func isSetUp() throws -> Bool {
        try steam.isSetUp()   // a missing Wine is downloaded when Steam is set up or opened
    }

    public func setUp(events: StoreEvents) async throws {
        try await getWine(events)
        _ = try await steam.setUp(progress: { events.stage(Self.stage(for: $0)) },
                                  onDriveLinkProblem: { events.macAccess($0.description) })
    }

    public func open(events: StoreEvents) async throws -> any StoreSession {
        try await getWine(events)
        let session = try await steam.open(progress: { events.stage(Self.stage(for: $0)) },
                             onDriveLinkProblem: { events.macAccess($0.description) },
                             onFixOutdated: events.needsRestart)
        lastSession.set(session)
        return session
    }

    private func getWine(_ events: StoreEvents) async throws {
        try await wineInstaller.installIfNeeded { events.stage(Self.stage(for: $0)) }
    }

    public func close(timeout: Duration,
                      onMacAccess: @escaping @Sendable (String) -> Void) async throws -> StoreCloseResult {
        do {
            switch try await steam.close(timeout: timeout, onDriveLinkProblem: { onMacAccess($0.description) }) {
            case .nothingWasRunning, .closed: return .finished
            case .stillRunning: return .stillRunning
            case .programsStillRunning(let names): return .programsStillRunning(names)
            }
        } catch SteamError.anotherDombayRunning {
            // That copy looks after Steam. This one never started anything, so it has nothing to close.
            return .finished
        } catch WineError.wineMissing where !lastSession.isRunning {
            return .finished   // without Wine nothing was started, and quitting must still work
        }
    }

    public func forceQuit() async throws { try await steam.forceQuit() }

    static func stage(for progress: WineInstallProgress) -> StoreStage {
        switch progress {
        case .downloading(let done, let total):
            let fraction = total > 0 ? Double(done) / Double(total) : 0
            return StoreStage("Downloading Wine…", detail: "Wine runs Windows programs on a Mac. This is needed only once.",
                              progress: StoreProgress(fraction: fraction,
                                                      text: "\(Int(fraction * 100))% (\(done / 1_000_000) of \(total / 1_000_000) MB)"))
        case .unpacking:
            return StoreStage("Unpacking Wine…")
        }
    }

    private static let updateDetail = "This can take several minutes. Steam's window may appear and be black for a moment. "
        + "Do not sign in yet: Steam closes by itself and then opens again."

    static func stage(for progress: SteamProgress) -> StoreStage {
        switch progress {
        case .downloading:
            return StoreStage("Downloading Steam's installer…", detail: "It comes directly from Valve.")
        case .preparing:
            return StoreStage("Preparing a place for Steam…", detail: "Wine is making the bottle that Steam and its games will use.")
        case .applyingFixes:
            return StoreStage("Applying the fixes for Mac…")
        case .installing:
            return StoreStage("Installing Steam…",
                              detail: "Click through Steam's installer in its own window. Keep the folder it suggests.")
        case .updating:
            return StoreStage("Steam is updating itself…", detail: updateDetail)
        case .downloadingUpdate(let done, let total):
            let fraction = total > 0 ? Double(done) / Double(total) : 0
            return StoreStage("Steam is updating itself…", detail: updateDetail,
                              progress: StoreProgress(fraction: fraction,
                                                      text: "Downloading: \(Int(fraction * 100))% (\(done / 1000) of \(total / 1000) MB)"))
        case .settingUpDirectX11:
            return StoreStage("Setting up DirectX 11…")
        case .repairing:
            return StoreStage("Repairing Steam…", detail: "A Steam update removed one of Dombay's fixes. It is being put back.")
        }
    }

    public func failure(for error: any Error) -> StoreFailure {
        if case WineError.wineMissing = error {
            return StoreFailure(
                title: "Wine is missing",
                message: "Dombay needs its own copy of Wine to run Steam, and it was not found or cannot be started. "
                    + "Put “\(install.appURL.lastPathComponent)” in this folder, then try again:\n"
                    + install.appURL.deletingLastPathComponent().path)
        }
        if let problem = error as? WineInstallError {
            return StoreFailure(title: problem == .rosettaMissing ? "Rosetta is missing" : "Wine could not be installed",
                                message: problem.localizedDescription)
        }
        return StoreFailure(title: "Something went wrong with Steam", message: error.localizedDescription,
                            logFile: Self.logFile(of: error))
    }

    static func logFile(of error: any Error) -> URL? {
        switch error as? SteamError {
        case .prepareFailed(let log), .registryFailed(_, let log), .steamEndedBeforeUpdate(let log),
             .cannotCheckSteam(let log): return log
        default: return nil
        }
    }

    static func end(of result: SteamSessionResult) -> StoreSessionEnd {
        var failure: StoreFailure?
        if result.endedQuickly {
            let reason = result.problem.map { " " + $0 } ?? ""
            failure = StoreFailure(title: "Steam closed right after it was opened",
                                   message: "Try again. If it happens again, the log may show why." + reason,
                                   logFile: result.logFile)
        } else if let problem = result.problem {
            failure = StoreFailure(title: "There was a problem while Steam was open", message: problem,
                                   logFile: result.logFile)
        }
        return StoreSessionEnd(failure: failure, macAccess: result.driveLinkError?.description)
    }
}

/// The newest session, to know whether this app has Steam running.
private final class LastSession: @unchecked Sendable {
    private let lock = NSLock()
    private var session: SteamSession?
    func set(_ new: SteamSession) { lock.withLock { session = new } }
    var isRunning: Bool { lock.withLock { session }.map { !$0.isFinished } ?? false }
}

extension SteamSession: StoreSession {
    public func waitForEnd() async -> StoreSessionEnd { SteamGameStore.end(of: await result()) }
}
