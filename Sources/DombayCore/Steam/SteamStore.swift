import Foundation

public typealias SteamProgressHandler = @Sendable (SteamProgress) -> Void

/// All the waiting times of the Steam code. Tests pass short ones. Waits use a clock that stops while
/// the Mac sleeps.
public struct SteamTimings: Sendable {
    /// How often Steam's files and processes are looked at while waiting.
    public var pollInterval: Duration = .seconds(2)
    /// How long Steam's files must stay unchanged before its first update counts as finished.
    public var quietPeriod: Duration = .seconds(45)
    /// The longest time during Steam's first update in which nothing at all changes (no download).
    public var noProgressLimit: Duration = .seconds(10 * 60)
    /// How long Steam gets to close by itself during setup, before it is stopped.
    public var setupCloseWait: Duration = .seconds(60)
    /// After `steam.exe` has gone: how long the bottle's other programs get before they are looked at.
    public var closeGrace: Duration = .seconds(10)
    /// How long Wine gets to end its programs after they were told to stop.
    public var stopWait: Duration = .seconds(30)
    /// How long `wineserver -w` may take before a bottle counts as in use. Real Wine took up to 4.2 seconds
    /// when nothing ran, so this stays well above that.
    public var busyProbe: Duration = .seconds(10)
    /// After the last program of a session ended, how long to look again for one that Steam restarted late.
    /// Also how long `steam.exe` must stay gone before Steam counts as closed.
    public var restartGap: Duration = .seconds(2)
    /// A `steam.exe` that fails or is gone sooner than this after starting counts as a failed start.
    public var quickEnd: Duration = .seconds(5)
    /// While closing: how often a `steam.exe` that is still there is asked to quit again. It may be a new
    /// one after a restart, or one that was not ready for the first request.
    public var shutdownRepeat: Duration = .seconds(10)
    /// The longest a short Wine command (`reg`, `tasklist`, `steam.exe -shutdown`) may take.
    public var commandTimeout: Duration = .seconds(120)
    /// How often a running Steam's window helper is looked at, to notice an update that undid the fix.
    public var fixCheckInterval: Duration = .seconds(30)
    /// The same, much more often during the first minutes after a start (one `lstat` each time), when an
    /// update of Steam is most likely.
    public var fixCheckEarlyInterval: Duration = .seconds(2)
    /// How long after a start `fixCheckEarlyInterval` is used.
    public var fixCheckEarlyPeriod: Duration = .seconds(5 * 60)
    /// How long close and force quit wait for a Steam that this app has just started to show up.
    public var startVisibleWait: Duration = .seconds(30)
    /// The least time a `tasklist` reading gets, also near the end of a close, because Wine needs a few
    /// seconds to start it. Never more than `commandTimeout`.
    public var tasklistMinimum: Duration = .seconds(15)
    /// Once the bottle's programs have finished: how long the `steam.exe` that this app started for the
    /// first update may take to end by itself before it is cancelled.
    public var launcherEndWait: Duration = .seconds(10)
    /// A session's pause before it asks Wine again after Wine's `wineserver -w` failed, and the longer
    /// pause after 30 failures in a row.
    public var failureRetry: Duration = .seconds(1)
    public var slowFailureRetry: Duration = .seconds(5)
    /// A first Steam that has not changed any file or download figure for this long, with no download
    /// under way and no window started, is stuck and is started again.
    public var stuckAfterUpdate: Duration = .seconds(90)
    /// The same, when there is a sign of a crash (`virtual_setup_exception` in Wine's log, or an update
    /// that ended with "Update complete" and no new start).
    public var stuckAfterCrash: Duration = .seconds(20)
    /// After Dombay's own Direct3D 11 registry values were written: how long `wineserver -w` may take. Running
    /// out of time is no failure there, because Wine saves the registry by itself.
    public var registrySaveWait: Duration = .seconds(5)
    /// How often a stuck or early-ended first Steam is started again before the error is given.
    public var stuckRestarts: Int = 3

    public init() {}
}

public enum SteamCloseResult: Equatable, Sendable {
    case nothingWasRunning
    /// Steam finished. `remainingProgramsStopped` is true if only Wine's own programs and Steam's helpers
    /// were left after the grace period, and they were stopped.
    case closed(remainingProgramsStopped: Bool)
    /// Steam has not finished within the timeout. Nothing was forced.
    case stillRunning
    /// Steam has finished but other programs (probably games) still run. Nothing was forced; the screen
    /// should ask the user, and `forceQuit()` stops them.
    case programsStillRunning([String])
}

public struct SteamSetupResult: Equatable, Sendable {
    public let bottle: Bottle
    public let logFile: URL
}

/// Windows Steam, the first store: its main bottle, setup, the fix for its
/// black window, opening and closing. Logic only; no screens.
///
/// Setup, open, close and force quit of one bottle never overlap, also between several `SteamStore`
/// objects; close and force quit cancel a setup or open that is still going. A lock file refuses a
/// second copy of Dombay. `steam.exe` is found with Wine's `tasklist` inside the bottle's own Wine
/// server, so Mac Steam and other bottles can never be mistaken for it.
public final class SteamStore: @unchecked Sendable {
    public static let bottleName = "Steam"

    /// The helper that was in the working Steam before the helper had its marker.
    public static let defaultKnownHelpers: [SteamKnownHelper] = SteamWebHelperFix.knownHelpers

    /// Downloads over the network. Tests never use it.
    public static let urlSessionDownloader: SteamDownloader = SteamInstaller.urlSessionDownloader

    /// Registry settings for the whole bottle (Retina mode as tested with Isaac).
    static let registrySettings: [RegistrySetting] = [
        RegistrySetting(key: #"HKCU\Software\Wine\Mac Driver"#, name: "RetinaMode", type: "REG_SZ", data: "y"),
        RegistrySetting(key: #"HKCU\Control Panel\Desktop"#, name: "LogPixels", type: "REG_DWORD", data: "192"),
    ]

    /// Fixes for single games. Steam's overlay hangs Isaac, and turning it off in Steam still loads it.
    static let gameFixes: [GameFix] = [GameFix(program: "isaac-ng.exe", blockedDLL: "gameoverlayrenderer")]

    /// Wine's own programs, which run in every bottle.
    static let wineBackground: Set<String> = [
        "services.exe", "winedevice.exe", "plugplay.exe", "svchost.exe", "explorer.exe", "rpcss.exe",
        "tasklist.exe", "start.exe", "conhost.exe", "winemenubuilder.exe", "wineboot.exe",
    ]
    /// Steam's own helpers, which may outlive `steam.exe` for a moment.
    static let steamHelpers: Set<String> = [
        "steamwebhelper.exe", "steamwebhelper_real.exe", "steamservice.exe", "steamerrorreporter.exe",
        "steamerrorreporter64.exe", "gameoverlayui.exe", "gameoverlayui64.exe",
    ]

    struct RegistrySetting: Equatable {
        let key, name, type, data: String
    }

    struct GameFix: Equatable {
        let program: String
        let blockedDLL: String
        var setting: RegistrySetting {
            RegistrySetting(key: #"HKCU\Software\Wine\AppDefaults\"# + program + #"\DllOverrides"#,
                            name: blockedDLL, type: "REG_SZ", data: "")
        }
    }

    let runner: WineRunner
    let bottles: BottleManager
    let helper: URL
    let downloader: SteamDownloader
    let installerArguments: [String]
    let timings: SteamTimings
    let userName: String
    let knownHelpers: [SteamKnownHelper]
    let fixStepHook: (@Sendable (SteamFixStep) throws -> Void)?
    /// Direct3D 11 for the games that need it; nil switches it off (tests that do not look at it).
    let directX11: DirectX11Setup?
    private let gate: SteamGate

    /// - Parameters:
    ///   - helper: Dombay's own compiled `webhelper.c`. It is not part of the repository. It must contain
    ///     the marker text of the helper, or be one of `knownHelpers`.
    ///   - downloader: Fetches Steam's installer. Tests pass one that uses no network.
    ///   - installerArguments: Added after the installer's path; a tester can pass `/S`.
    ///   - knownHelpers: Older helpers without the marker that are still recognised as ours.
    ///   - fixStepHook: Tests only: called after each file step of the black-window fix.
    ///   - directX11: Direct3D 11 for Pummel Party, set up before every start of Steam. Nil: not done.
    public init(runner: WineRunner, bottles: BottleManager, helper: URL,
                downloader: @escaping SteamDownloader = SteamStore.urlSessionDownloader,
                installerArguments: [String] = [], timings: SteamTimings = SteamTimings(),
                userName: String = NSUserName(),
                knownHelpers: [SteamKnownHelper] = SteamStore.defaultKnownHelpers,
                fixStepHook: (@Sendable (SteamFixStep) throws -> Void)? = nil,
                directX11: DirectX11Setup? = nil) {
        self.runner = runner
        self.bottles = bottles
        self.helper = helper
        self.downloader = downloader
        self.installerArguments = installerArguments
        self.timings = timings
        self.userName = userName
        self.knownHelpers = knownHelpers
        self.fixStepHook = fixStepHook
        self.directX11 = directX11
        self.gate = SteamGate.gate(for: bottles)
    }

    // MARK: - Looking

    /// Steam's main bottle, if the folder exists.
    func existingBottle() throws -> Bottle? {
        let wanted = Self.bottleName.precomposedStringWithCanonicalMapping.lowercased()
        return try bottles.list().first {
            $0.name.precomposedStringWithCanonicalMapping.lowercased() == wanted
        }
    }

    /// True if Steam's bottle holds `steam.exe` in the expected place and setup was finished.
    public func isSetUp() throws -> Bool {
        guard let bottle = try existingBottle(), !SteamPaths.isMarkedUnfinished(bottle) else { return false }
        return try SteamPaths.hasSteamExe(bottle)
    }

    private func liveSession() -> SteamSession? {
        guard let session = gate.session, !session.isFinished else { return nil }
        return session
    }

    private func fix(for bottle: Bottle) throws -> SteamWebHelperFix {
        guard lstatMode(helper.path).map({ $0 & S_IFMT == S_IFREG }) == true,
              let data = try? Data(contentsOf: helper), !data.isEmpty
        else { throw SteamError.helperMissing(path: helper.path) }
        guard SteamWebHelperFix.isAcceptableHelper(data, known: knownHelpers) else {
            throw SteamError.helperInvalid(path: helper.path)
        }
        return SteamWebHelperFix(bottle: bottle, helper: data, known: knownHelpers, afterStep: fixStepHook)
    }

    private static func describe(_ error: Error) -> String {
        if error is CancellationError { return "Setup was cancelled." }
        return error.localizedDescription
    }

    private static func pause(_ duration: Duration) async throws {
        try await Task.sleep(for: duration, clock: SuspendingClock())
    }

    // MARK: - Set up

    /// Installs Windows Steam with the Mac fixes: Steam's bottle, the registry settings, Valve's installer
    /// (the user clicks through it), and the black-window fix (which needs Steam's first update, so Steam
    /// is started once and closed again). Steam is closed when this returns; call `open` to start it.
    ///
    /// The bottle gets a marker file when it is created, removed as the very last step. A bottle with the
    /// marker is unfinished: `open` and `isSetUp` refuse it, and a new setup replaces it if it is not in use
    /// and holds no games or saves. A bottle without the marker is never removed by setup.
    ///
    /// Links to Mac disks are watched for from before the installer until Steam is confirmed closed; a
    /// problem removing one fails the setup (and is also passed to `onDriveLinkProblem` at once).
    ///
    /// If it fails or is cancelled, the bottle's programs are stopped and waited for, and the unfinished
    /// bottle is removed, but only if this call created it (with the marker) and it holds no games or saves.
    public func setUp(progress: SteamProgressHandler? = nil,
                      onDriveLinkProblem: DriveLinkProblemHandler? = nil) async throws -> SteamSetupResult {
        try runner.install.validate()
        try SteamGate.lockInstance(for: bottles)
        let report: SteamProgressHandler = progress ?? { _ in }
        return try await gate.runStartup { [self] in
            try await setUpBody(report: report, problems: DriveProblems(onDriveLinkProblem))
        }
    }

    private func setUpBody(report: SteamProgressHandler, problems: DriveProblems) async throws -> SteamSetupResult {
        _ = try fix(for: Bottle(name: Self.bottleName, url: bottles.bottlesFolder))   // the helper file is usable
        if liveSession() != nil { throw SteamError.alreadySetUp }
        try Task.checkCancellation()

        // Nothing is created before the download has been checked.
        report(.downloading)
        let installer = try await fetchInstaller()

        let logs = OperationLogs(runner)
        defer { logs.finish() }
        let created = CreatedBottle()
        var watcher: Task<WineError?, Never>?
        do {
            try Task.checkCancellation()
            report(.preparing)
            let bottle = try await createBottle(created, logs: logs)
            watcher = DriveLinkWatcher.start(bottle, onProblem: problems.handler)
            try Task.checkCancellation()
            report(.applyingFixes)
            try await applyRegistry(in: bottle, log: try logs.main(), problems: problems)
            try Task.checkCancellation()
            report(.installing)
            try await runInstaller(installer, in: bottle, log: try logs.main(), problems: problems)
            try problems.check()
            try await ensureFix(bottle, logs: logs, report: report,
                                context: FixContext(mayForce: true, closeIfRunning: true, sessionLive: false,
                                                    problems: problems))
            // The installer may have started Steam, or something may still run: everything is closed now.
            let closed = try await closeSequence(bottle, logs: logs, timeout: timings.setupCloseWait,
                                                 mayForce: true, probeBusy: true, problems: problems, pending: nil)
            if case .stillRunning = closed { throw SteamError.steamWouldNotClose }
            watcher?.cancel()
            let problem = await watcher?.value
            watcher = nil
            if let problem { throw problem }
            try problems.check()
            try Task.checkCancellation()
            try Self.removeMarker(bottle)   // the very last step
            return SteamSetupResult(bottle: bottle, logFile: try logs.main().url)
        } catch {
            // The watcher runs until the bottle's programs are confirmed finished, and is stopped only
            // just before the bottle is deleted.
            throw await cleanUp(after: error, created: created, watcher: watcher, problems: problems)
        }
    }

    private func fetchInstaller() async throws -> Data {
        let download: SteamDownload
        do { download = try await downloader(SteamInstaller.url) }
        catch let error as SteamError { throw error }
        catch is CancellationError { throw CancellationError() }
        catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw SteamError.downloadFailed((error as NSError).localizedDescription)
        }
        try Task.checkCancellation()
        return try SteamInstaller.validate(download)
    }

    private func createBottle(_ created: CreatedBottle, logs: OperationLogs) async throws -> Bottle {
        if let old = try existingBottle() {
            let expected = SteamPaths.windowsSteamExe
            let marked = SteamPaths.isMarkedUnfinished(old)
            let traces = SteamTraces.scan(old)
            if !marked {
                // Not ours to remove, whatever is in it.
                if try SteamPaths.hasSteamExe(old) { throw SteamError.alreadySetUp }
                if traces.steamExe { throw SteamError.steamNotFound(expected: expected) }
                if traces.hasGamesOrSaves || traces.hasAny { throw SteamError.bottleHasData(old.name) }
                throw SteamError.bottleNotOurs(old.name)
            }
            if traces.hasGamesOrSaves { throw SteamError.bottleHasData(old.name) }
            if try await isBusy(old) { throw WineError.bottleInUse(old.name) }
            try Task.checkCancellation()
            try bottles.delete(old)   // unfinished by an earlier setup: nothing in it to lose
        }
        try Task.checkCancellation()
        let bottle = try bottles.create(name: Self.bottleName)
        created.bottle = bottle
        try Self.writeMarker(bottle)
        let log = try logs.main()
        let result = try await runner.prepare(bottle, userName: userName, log: log)
        guard result.succeeded else { throw SteamError.prepareFailed(logFile: log.url) }
        return bottle
    }

    private static func writeMarker(_ bottle: Bottle) throws {
        let path = bottle.url.standardizedFileURL.path + "/" + SteamPaths.unfinishedMarker
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard fd >= 0 else { throw SteamError.cannotWriteInstaller("the setup marker: " + String(cString: strerror(errno)) + ".") }
        Darwin.close(fd)
    }

    private static func removeMarker(_ bottle: Bottle) throws {
        let path = bottle.url.standardizedFileURL.path + "/" + SteamPaths.unfinishedMarker
        guard unlink(path) == 0 else { throw SteamError.cannotWriteInstaller("the setup marker: " + String(cString: strerror(errno)) + ".") }
    }

    /// Copies the installer into `drive_c` and starts it by its `C:\` path: without a Z: drive a Mac
    /// path outside the bottle would crash Wine. The user clicks through it, so there is no timeout.
    private func runInstaller(_ data: Data, in bottle: Bottle, log: WineLog, problems: DriveProblems) async throws {
        let copy = SteamPaths.path(bottle, ["drive_c", "SteamSetup.exe"])
        let fd = Darwin.open(copy, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard fd >= 0 else { throw SteamError.cannotWriteInstaller(String(cString: strerror(errno)) + ".") }
        defer { unlink(copy) }
        var ok = true
        data.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let n = write(fd, raw.baseAddress! + done, raw.count - done)
                if n <= 0 { ok = false; return }
                done += n
            }
        }
        Darwin.close(fd)
        guard ok else { throw SteamError.cannotWriteInstaller(String(cString: strerror(errno)) + ".") }

        let result = try await runner.run([SteamPaths.windowsInstaller] + installerArguments, in: bottle,
                                          timeout: nil, log: log, onDriveLinkProblem: problems.handler)
        problems.note(result)
        // The installer may have started Steam itself; that is dealt with later.
        guard try SteamPaths.hasSteamExe(bottle) else {
            throw SteamError.steamNotFound(expected: SteamPaths.windowsSteamExe)
        }
    }

    /// Writes the settings and waits for Wine to finish, so that they are saved to the bottle's files.
    func applyRegistry(in bottle: Bottle, log: WineLog, problems: DriveProblems,
                       settings: [RegistrySetting] = SteamStore.registrySettings + SteamStore.gameFixes.map(\.setting),
                       waitForWine: Bool = true, saveWait: Duration? = nil) async throws {
        for setting in settings {
            let result = try await runner.run(
                ["reg", "add", setting.key, "/v", setting.name, "/t", setting.type, "/d", setting.data, "/f"],
                in: bottle, timeout: timings.commandTimeout, log: log, onDriveLinkProblem: problems.handler)
            problems.note(result)
            guard result.exitStatus == 0, !result.endedBySignal else {
                throw SteamError.registryFailed(key: setting.key, logFile: log.url)
            }
        }
        guard waitForWine else { return }
        switch try await runner.waitForExit(of: bottle, timeout: saveWait ?? timings.stopWait) {
        case .finished(exitStatus: 0): break
        case .timedOut: if saveWait == nil { throw WineError.waitTimedOut }   // else Wine saves it by itself
        case .finished(let status): throw WineError.wineserverFailed("it exited with status \(status).")
        case .endedBySignal(let signal): throw WineError.wineserverFailed("it was ended by signal \(signal).")
        }
    }

    /// Removes what this setup created, in a task the caller's cancellation cannot reach. Returns
    /// the error to throw: the original one, or one that also says the clean-up failed.
    private func cleanUp(after original: Error, created: CreatedBottle,
                         watcher: Task<WineError?, Never>?, problems: DriveProblems) async -> Error {
        guard let bottle = created.bottle else {
            watcher?.cancel()
            _ = await watcher?.value
            return original
        }
        let problem: String? = await Task.detached { [self] () -> String? in
            var mayStillRun = true
            func stopWatching() async {
                if mayStillRun {
                    // Programs may still run in a bottle that stays: a session keeps its drives safe.
                    _ = try? startSession(bottle, takeOver: true, problems: problems, watch: nil)
                }
                watcher?.cancel()
                _ = await watcher?.value
            }
            do {
                _ = try await runner.stop(bottle, timeout: timings.stopWait)
                switch try await runner.waitForExit(of: bottle, timeout: timings.stopWait) {
                case .finished(exitStatus: 0): mayStillRun = false
                default:
                    await stopWatching()
                    return "its programs did not finish, so it was left where it is."
                }
                guard SteamPaths.isMarkedUnfinished(bottle) else {
                    await stopWatching()
                    return "it has no mark of an unfinished setup, so it was left where it is."
                }
                if SteamTraces.scan(bottle).hasGamesOrSaves {
                    await stopWatching()
                    return "it holds games or saved data, so it was left where it is."
                }
                await stopWatching()   // the bottle is going away: nothing left to watch
                try bottles.delete(bottle)
                return nil
            } catch {
                await stopWatching()
                return Self.describe(error)
            }
        }.value
        guard let problem else { return original }
        return SteamError.setupFailedAndCleanupFailed(original: Self.describe(original), cleanup: problem)
    }

    // MARK: - Wine state

    /// True if the bottle has Wine programs running. `wineserver -w` does not return while there are.
    private func isBusy(_ bottle: Bottle, limit: Duration? = nil) async throws -> Bool {
        switch try await runner.waitForExit(of: bottle, timeout: limit ?? timings.busyProbe) {
        case .timedOut: return true
        case .finished(exitStatus: 0): return false
        case .finished(let status): throw WineError.wineserverFailed("it exited with status \(status).")
        case .endedBySignal(let signal): throw WineError.wineserverFailed("it was ended by signal \(signal).")
        }
    }

    /// The image names (lowercased) of the programs in the bottle, from Wine's `tasklist` talking to this
    /// bottle's own Wine server. A reading counts only if it lists `tasklist.exe` itself; anything else
    /// is `cannotCheckSteam` and its log is kept. The log of a good reading is deleted at once, so that
    /// these readings do not push other logs out.
    ///
    /// Throws `TasklistTimedOut` if it did not answer within `limit`; callers that are not waiting for a
    /// deadline turn that into `cannotCheckSteam`.
    static func readProcesses(runner: WineRunner, bottle: Bottle, limit: Duration,
                              problems: DriveProblems) async throws -> [String] {
        let logs = WineLogs(folder: runner.logsFolder.appendingPathComponent("tasklist", isDirectory: true),
                            limit: runner.logLimit, checkInterval: runner.logCheckInterval)
        let log = try logs.create()
        var keep = true
        defer {
            log.finish()
            if !keep { try? FileManager.default.removeItem(at: log.url) }
        }
        let result: WineRunResult
        do {
            result = try await runner.run(["tasklist", "/fo", "csv", "/nh"], in: bottle, timeout: limit, log: log,
                                          onDriveLinkProblem: problems.handler)
        } catch WineError.runTimedOut {
            throw TasklistTimedOut(logFile: log.url)
        }
        problems.note(result)
        // A program name that is not valid UTF-8 must not make the whole reading useless.
        guard result.exitStatus == 0, !result.endedBySignal,
              let data = try? Data(contentsOf: log.url),
              let names = parseTasklist(String(decoding: data, as: UTF8.self))
        else { throw SteamError.cannotCheckSteam(logFile: log.url) }
        keep = false
        return names
    }

    struct TasklistTimedOut: Error { let logFile: URL }

    /// The image names (lowercased) from `tasklist /fo csv /nh` output (CRLF line ends, Wine's own messages
    /// mixed in), or nil if `tasklist.exe` itself is not listed, which a real reading always does.
    static func parseTasklist(_ output: String) -> [String]? {
        var names: [String] = []
        for line in output.split(whereSeparator: \.isNewline) where line.hasPrefix("\"") {
            let rest = line.dropFirst()
            guard let end = rest.firstIndex(of: "\"") else { continue }
            names.append(rest[rest.startIndex..<end].lowercased())
        }
        return names.contains("tasklist.exe") ? names : nil
    }

    private func steamIsRunning(_ bottle: Bottle, problems: DriveProblems, probeBusy: Bool,
                                limit: Duration? = nil) async throws -> Bool {
        if probeBusy, !(try await isBusy(bottle)) { return false }
        do {
            let names = try await Self.readProcesses(runner: runner, bottle: bottle,
                                                     limit: limit ?? timings.commandTimeout, problems: problems)
            return names.contains("steam.exe")
        } catch let timeout as TasklistTimedOut {
            throw SteamError.cannotCheckSteam(logFile: timeout.logFile)
        }
    }

    private func requestShutdown(_ bottle: Bottle, logs: OperationLogs, limit: Duration,
                                 problems: DriveProblems) async throws {
        do {
            let result = try await runner.run([SteamPaths.windowsSteamExe, "-shutdown"], in: bottle,
                                              timeout: limit, log: try logs.main(),
                                              onDriveLinkProblem: problems.handler)
            problems.note(result)
        } catch WineError.runTimedOut {
            // The command only passes the request on; Steam's own end is what is waited for.
        }
    }

    /// Stops everything and confirms that nothing is left. A Steam that starts between the stop and the
    /// confirmation (a start that was on its way) is stopped by another round; there are at most three,
    /// all within `stopWait`.
    @discardableResult
    private func stopAndConfirm(_ bottle: Bottle, ordinary: Bool = false) async throws -> WineStopResult {
        // Before the stop, so that a session that ends because of it can never look clean.
        if !ordinary { liveSession()?.unclean.set() }
        let clock = SuspendingClock()
        let deadline = clock.now + timings.stopWait
        func left() -> Duration { max(.milliseconds(100), clock.now.duration(to: deadline)) }
        var outcome: WineStopResult?
        for round in 1...3 {
            let result = try await runner.stop(bottle, timeout: left())
            if outcome == nil || result == .stopped { outcome = result }
            let wait = round == 3 ? left() : min(left(), timings.stopWait / 3)
            switch try await runner.waitForExit(of: bottle, timeout: wait) {
            case .finished(exitStatus: 0): return outcome ?? result
            case .timedOut: if round == 3 || clock.now >= deadline { throw SteamError.stillRunningAfterStop }
            case .finished(let status): throw WineError.wineserverFailed("it exited with status \(status).")
            case .endedBySignal(let signal): throw WineError.wineserverFailed("it was ended by signal \(signal).")
            }
        }
        throw SteamError.stillRunningAfterStop
    }

    // MARK: - Close

    /// For quitting the app: Steam first, then the bottle's remaining programs.
    ///
    /// A setup or open that is still going is cancelled and waited for first. Then it runs `steam.exe
    /// -shutdown` and waits for `steam.exe` to be gone (and to stay gone for `restartGap`, since Steam
    /// restarts itself), for at most `timeout` in all; every command gets only the time that is left. If it
    /// has not finished by then, `.stillRunning` is returned and nothing is forced: the screen offers Keep
    /// Waiting (call this again) or Force Quit (`forceQuit()`).
    ///
    /// Once `steam.exe` is gone, the other programs get `closeGrace`. If then only Wine's own background
    /// programs and Steam's helpers are left, they are stopped. If anything else is left (a game, or a name
    /// not known), `.programsStillRunning` lists it and nothing is forced. With nothing running it returns
    /// at once and does not start Wine to run `-shutdown`.
    ///
    /// A problem removing a link to a Mac disk goes to `onDriveLinkProblem` and does not stop the closing.
    public func close(timeout: Duration,
                      onDriveLinkProblem: DriveLinkProblemHandler? = nil) async throws -> SteamCloseResult {
        try runner.install.validate()
        try SteamGate.lockInstance(for: bottles)
        let problems = DriveProblems(onDriveLinkProblem)
        return try await gate.runExclusive { [self] in
            guard let bottle = try existingBottle() else { return .nothingWasRunning }
            let logs = OperationLogs(runner)
            defer { logs.finish() }
            let session = liveSession()
            // With no session, the drives of whatever runs are watched by a session made for it.
            let result = try await closeSequence(bottle, logs: logs, timeout: timeout, mayForce: false,
                                                 probeBusy: session == nil, problems: problems, pending: session,
                                                 protectDrives: true)
            return result
        }
    }

    /// Stops all Wine programs of Steam's bottle and confirms that nothing is left. Only for when the
    /// user asked for it. A setup or open that is still going is cancelled and waited for first.
    @discardableResult
    public func forceQuit() async throws -> WineStopResult {
        try runner.install.validate()
        try SteamGate.lockInstance(for: bottles)
        let problems = DriveProblems(nil)
        return try await gate.runExclusive { [self] in
            guard let bottle = try existingBottle() else { return .nothingWasRunning }
            let session = liveSession()
            session?.unclean.set()
            _ = try? await waitForPendingStart(session, bottle: bottle, within: timings.startVisibleWait, problems: problems)
            let result = try await stopAndConfirm(bottle)
            // A Steam that was being started has ended with the rest, or it starts only now: stop that too.
            if let session {
                let clock = SuspendingClock()
                let deadline = clock.now + timings.stopWait
                while session.startsPending {
                    if clock.now >= deadline { throw SteamError.stillRunningAfterStop }
                    try await Self.pause(.milliseconds(500))
                    if session.startsPending, session.startsLaunched { try await stopAndConfirm(bottle) }
                }
                session.endRequested.set()   // confirmed: a session that Wine cannot answer may end now
            }
            return result
        }
    }

    /// Waits until a Steam that this app has just started (the first or a later one) shows up in
    /// `tasklist`, or all those starts have ended. False if it did not show up in time.
    private func waitForPendingStart(_ session: SteamSession?, bottle: Bottle, within: Duration,
                                     problems: DriveProblems) async throws -> Bool {
        guard let session, session.startsPending else { return true }
        let clock = SuspendingClock()
        let deadline = clock.now + within
        while clock.now < deadline {
            if !session.startsPending { return true }
            if session.startsLaunched {
                // Never longer than the time that is left, so a slow `tasklist` cannot hold things up.
                let limit = max(.seconds(1), min(timings.commandTimeout, clock.now.duration(to: deadline)))
                if let names = try? await Self.readProcesses(runner: runner, bottle: bottle,
                                                              limit: limit, problems: problems),
                   names.contains("steam.exe") { return true }
            }
            try await Self.pause(.milliseconds(100))
        }
        return !session.startsPending
    }

    private func closeSequence(_ bottle: Bottle, logs: OperationLogs, timeout: Duration, mayForce: Bool,
                               probeBusy: Bool, problems: DriveProblems,
                               pending: SteamSession?, protectDrives: Bool = false) async throws -> SteamCloseResult {
        let clock = SuspendingClock()
        let deadline = clock.now + timeout
        func left() -> Duration { max(.zero, clock.now.duration(to: deadline)) }
        // `tasklist` gets a sensible time even near the deadline: Wine needs seconds to start it.
        func limit() -> Duration { min(timings.commandTimeout, max(timings.tasklistMinimum, left())) }

        var pending = pending
        // With no session and no setup watching, the drives are watched from the start, also while it is
        // looked at whether anything runs.
        var probeWatcher = (protectDrives && pending == nil) ? DriveLinkWatcher.start(bottle, onProblem: problems.handler) : nil
        func endProbeWatch() async {
            probeWatcher?.cancel()
            _ = await probeWatcher?.value
            probeWatcher = nil
        }
        do {
            if probeBusy, !(try await isBusy(bottle, limit: max(.seconds(1), min(timings.busyProbe, left())))) {
                await endProbeWatch()
                return .nothingWasRunning
            }
            if protectDrives, pending == nil {
                // Programs run and no session watches them: a session watches the drives from now until
                // they end, also after this returns.
                pending = try startSession(bottle, takeOver: true, problems: problems, watch: nil)
            }
        } catch {
            await endProbeWatch()
            throw error
        }
        await endProbeWatch()
        var requested: SuspendingClock.Instant?
        var sawSteam = false
        do {
            return try await closeLoop(bottle, logs: logs, mayForce: mayForce, problems: problems, pending: pending,
                                       requested: &requested, sawSteam: &sawSteam,
                                       left: left, limit: limit)
        } catch let error as WineError where Self.isSecurityProblem(error) {
            // Wine cannot be started while a link to a Mac disk cannot be removed. That is reported, and
            // the closing goes on as far as it can without Wine: wait for the programs to end by themselves.
            problems.handler(error)
            switch try await runner.waitForExit(of: bottle, timeout: max(.seconds(1), left())) {
            case .finished(exitStatus: 0): return .closed(remainingProgramsStopped: false)
            default: return .stillRunning
            }
        }
    }

    static func isSecurityProblem(_ error: WineError) -> Bool {
        switch error {
        case .cannotSecure, .unsafeLink, .driveCDoesNotPointHome: return true
        default: return false
        }
    }

    private func closeLoop(_ bottle: Bottle, logs: OperationLogs, mayForce: Bool, problems: DriveProblems,
                           pending: SteamSession?, requested: inout SuspendingClock.Instant?, sawSteam: inout Bool,
                           left: () -> Duration, limit: () -> Duration) async throws -> SteamCloseResult {
        let clock = SuspendingClock()
        /// The programs now, or nil if `tasklist` did not answer and the time is up: that is not a
        /// failure to check but the end of the wait.
        func read() async throws -> [String]? {
            do {
                return try await Self.readProcesses(runner: runner, bottle: bottle, limit: limit(), problems: problems)
            } catch let timeout as TasklistTimedOut {
                if left() <= .zero { return nil }
                throw SteamError.cannotCheckSteam(logFile: timeout.logFile)
            }
        }
        while true {
            // 1. Steam itself.
            guard var names = try await read() else { return try await giveUp(bottle, mayForce: mayForce) }
            if !names.contains("steam.exe"), let pending, pending.startsPending {
                // Started a moment ago by this app: wait for it to show up, or it would start after we are done.
                if !(try await waitForPendingStart(pending, bottle: bottle, within: min(timings.startVisibleWait, left()),
                                                   problems: problems)) {
                    return try await giveUp(bottle, mayForce: mayForce)
                }
                guard let again = try await read() else { return try await giveUp(bottle, mayForce: mayForce) }
                names = again
                requested = nil   // one that shows up now has not been asked yet
            }
            if names.contains("steam.exe") {
                sawSteam = true
                if left() <= .zero { return try await giveUp(bottle, mayForce: mayForce) }
                if requested.map({ $0.duration(to: clock.now) >= timings.shutdownRepeat }) ?? true {
                    if requested != nil {
                        // A repeat: `-shutdown` starts a whole Steam if Steam has just gone, so look again first.
                        guard let fresh = try await read() else { return try await giveUp(bottle, mayForce: mayForce) }
                        if !fresh.contains("steam.exe") { continue }
                    }
                    try await requestShutdown(bottle, logs: logs, limit: limit(), problems: problems)
                    requested = clock.now
                }
                try await Self.pause(min(timings.pollInterval, max(.milliseconds(10), left())))
                continue
            }
            if sawSteam {
                // Gone. Steam restarts itself after updates, so it must stay gone for a moment.
                try await Self.pause(timings.restartGap)
                guard let again = try await read() else { return try await giveUp(bottle, mayForce: mayForce) }
                if again.contains("steam.exe") { requested = nil; continue }   // restarted: ask again
            }
            // 2. The rest of the bottle.
            switch try await runner.waitForExit(of: bottle, timeout: timings.closeGrace) {
            case .finished(exitStatus: 0):
                return .closed(remainingProgramsStopped: false)
            case .timedOut:
                guard let rest = try await read() else { return try await giveUp(bottle, mayForce: mayForce) }
                if rest.contains("steam.exe") { continue }   // it came back
                let matters = Set(rest.filter { !Self.wineBackground.contains($0) && !Self.steamHelpers.contains($0) })
                if !matters.isEmpty && !mayForce { return .programsStillRunning(matters.sorted()) }
                // Only Wine's own background programs left: nothing of Steam is cut short.
                try await stopAndConfirm(bottle, ordinary: rest.allSatisfy { Self.wineBackground.contains($0) })
                return .closed(remainingProgramsStopped: true)
            case .finished(let status): throw WineError.wineserverFailed("it exited with status \(status).")
            case .endedBySignal(let signal): throw WineError.wineserverFailed("it was ended by signal \(signal).")
            }
        }
    }

    /// The time for Steam to close is up. Only a bottle that setup made may be stopped without asking.
    private func giveUp(_ bottle: Bottle, mayForce: Bool) async throws -> SteamCloseResult {
        guard mayForce else { return .stillRunning }
        try await stopAndConfirm(bottle)
        return .closed(remainingProgramsStopped: true)
    }

    // MARK: - The black-window fix

    struct FixContext {
        /// True only in a setup: the bottle was made by it and holds nothing yet.
        let mayForce: Bool
        let closeIfRunning: Bool
        let sessionLive: Bool
        let problems: DriveProblems
        /// True during the repair after an unclean end: the reports say so, and programs of the user that
        /// run in the bottle (a game) do not make closing Steam a failure; they are never stopped.
        var repairing = false
    }

    /// Makes sure that Steam's web helper is replaced by ours. Needs Steam not to run: if it does, it
    /// is closed when `closeIfRunning` (setup), else `steamIsRunning` is thrown. The plan is made again
    /// right before it is carried out, with no wait in between.
    private func ensureFix(_ bottle: Bottle, logs: OperationLogs, report: SteamProgressHandler,
                           context: FixContext) async throws {
        let fix = try fix(for: bottle)
        var startedFirstTime = false
        for _ in 0..<6 {
            try Task.checkCancellation()
            let plan = try fix.plan()
            switch plan {
            case .upToDate, .leaveToSteam:
                return
            case .restoreBackup:
                try fix.perform(plan)
            case .needsFirstStart(let remove):
                if !remove.isEmpty {
                    try await makeSureSteamIsClosed(bottle, logs: logs, context: context)
                    try fix.perform(try fix.plan())
                    continue
                }
                guard !startedFirstTime else { throw SteamError.webHelperFailed("Steam did not download its window helper.") }
                startedFirstTime = true
                try await firstStart(bottle, fix: fix, logs: logs, report: report, context: context)
            case .install(_, _, let repair):
                report(repair || context.repairing ? .repairing : .applyingFixes)
                try await makeSureSteamIsClosed(bottle, logs: logs, context: context)
                try fix.perform(try fix.plan())   // no wait between the two
            }
        }
        throw SteamError.webHelperFailed("the files kept changing.")
    }

    private func makeSureSteamIsClosed(_ bottle: Bottle, logs: OperationLogs, context: FixContext) async throws {
        guard try await steamIsRunning(bottle, problems: context.problems, probeBusy: !context.sessionLive) else { return }
        guard context.closeIfRunning else { throw SteamError.steamIsRunning }
        let result = try await closeSequence(bottle, logs: logs, timeout: timings.setupCloseWait, mayForce: context.mayForce,
                                             probeBusy: false, problems: context.problems, pending: nil)
        if result == .stillRunning { throw SteamError.steamWouldNotClose }
    }

    /// Starts Steam (unless the installer did), waits until its first update has finished, and closes it.
    /// The update has finished when the downloaded file exists and the signature of its folder, Steam's own
    /// folder and `package` (without `*.log` files) has not changed for `quietPeriod`; or when Steam has
    /// ended by itself with the file there. Gives up when nothing changes for `noProgressLimit`.
    ///
    /// Only a setup (`context.mayForce`), which made the bottle, may stop the whole bottle, or cancel the
    /// Steam it started, when this fails or is cancelled. In any other bottle nothing is stopped and
    /// nothing is cancelled, because games that the user started may run there: the programs are left
    /// running, a session keeps their drive links removed, and a failure becomes `programsLeftRunning` so
    /// that the screen can ask. A `close` or `forceQuit` then ends them in the usual way.
    private func firstStart(_ bottle: Bottle, fix: SteamWebHelperFix, logs: OperationLogs,
                            report: SteamProgressHandler, context: FixContext) async throws {
        let idle: SteamProgress = context.repairing ? .repairing : .updating
        report(idle)
        let problems = context.problems
        let clock = SuspendingClock()
        let weStarted = !(try await steamIsRunning(bottle, problems: problems, probeBusy: true))
        var launcherEnded = Flag()
        let updateLog = SteamUpdateLog(steamFolder: SteamPaths.path(bottle, SteamPaths.steamFolder))
        var startTask: Task<Void, Never>?
        let watcher = DriveLinkWatcher.start(bottle, onProblem: problems.handler)
        do {
            try Task.checkCancellation()
            // Only a setup of a new bottle may start Steam again: nobody else can be in a game there.
            let restartable = weStarted && context.mayForce && !context.repairing
            let crashScan = WineCrashScan(url: try logs.main().url)
            var restarts = 0
            func launch() throws {
                let log = try logs.main()
                let runner = self.runner
                let ended = Flag()
                launcherEnded = ended
                // Not a child of the caller: cancelling the caller must not kill Steam in the middle of its
                // update by accident. It is cancelled only by a setup that failed.
                startTask = Task {
                    if let result = try? await runner.run([SteamPaths.windowsSteamExe], in: bottle, timeout: nil,
                                                          log: log, onDriveLinkProblem: problems.handler) {
                        problems.note(result)
                    }
                    ended.set()
                }
            }
            if weStarted { try launch() }
            var last = fix.updateSignature()
            var changedAt = clock.now
            var endedByItself = false
            var shown: SteamUpdateLog.Download?
            /// Stops this bottle's Wine programs, waits until they are gone and starts Steam again in the
            /// same bottle, so that what it has downloaded stays. Gives the error when the limit is reached.
            func startAgain(_ limitError: Error) async throws {
                guard restarts < timings.stuckRestarts else { throw limitError }
                restarts += 1
                await Task.detached { [self] in
                    _ = try? await runner.stop(bottle, timeout: timings.stopWait)
                    _ = try? await runner.waitForExit(of: bottle, timeout: timings.stopWait)
                }.value
                await settleLauncher(startTask, ended: launcherEnded, wait: timings.launcherEndWait)
                try Task.checkCancellation()
                if case .timedOut = try await runner.waitForExit(of: bottle, timeout: timings.stopWait) {
                    throw SteamError.steamWouldNotClose
                }
                try Task.checkCancellation()
                crashScan.clear()
                try launch()
                last = fix.updateSignature()
                changedAt = clock.now
            }
            while true {
                try Task.checkCancellation()
                let download = updateLog.download()
                if download != shown {
                    shown = download
                    // Steam's own figures moving is progress, though no file changes yet.
                    if download != nil { changedAt = clock.now }
                    report(download.map { .downloadingUpdate(doneKB: $0.doneKB, totalKB: $0.totalKB) } ?? idle)
                }
                let signature = fix.updateSignature()
                if signature != last { last = signature; changedAt = clock.now }
                let present = fix.downloadedFileExists()
                // Stuck: nothing changes, no download is under way and no window has started. A slow
                // download never counts, since its figures keep changing. A sign of a crash shortens the
                // wait, also when the file is there (a half-finished update must not be taken as done).
                if restartable, download == nil, !updateLog.windowsStarted() {
                    crashScan.poll()
                    let quiet = changedAt.duration(to: clock.now)
                    let sign = crashScan.seen || updateLog.endedAfterUpdate()
                    if quiet >= timings.stuckAfterUpdate || (sign && quiet >= timings.stuckAfterCrash) {
                        try await startAgain(SteamError.updateTookTooLong)
                        continue
                    }
                }
                if present, changedAt.duration(to: clock.now) >= timings.quietPeriod { break }
                // Without the fix Steam's windows stay black, so it is closed as soon as they are starting.
                if present, download == nil, updateLog.windowsStarted() { break }
                if !weStarted || launcherEnded.isSet, !(try await isBusy(bottle)) {
                    guard present else {
                        if restartable {
                            try await startAgain(SteamError.steamEndedBeforeUpdate(logFile: try logs.main().url))
                            continue
                        }
                        throw SteamError.steamEndedBeforeUpdate(logFile: try logs.main().url)
                    }
                    endedByItself = true
                    break
                }
                if changedAt.duration(to: clock.now) >= timings.noProgressLimit { throw SteamError.updateTookTooLong }
                try await Self.pause(timings.pollInterval)
            }
            let result = try await closeSequence(bottle, logs: logs, timeout: timings.setupCloseWait,
                                                 mayForce: context.mayForce, probeBusy: endedByItself,
                                                 problems: problems, pending: nil)
            switch result {
            case .stillRunning: throw SteamError.steamWouldNotClose
            case .programsStillRunning: if !context.repairing { throw SteamError.steamWouldNotClose }
            default: break
            }
            // Wine's server has confirmed that the bottle is finished. The launcher process should be gone;
            // if it is stuck, it is cancelled after a limited wait instead of holding everything up.
            await settleLauncher(startTask, ended: launcherEnded, wait: timings.launcherEndWait)
        } catch {
            if context.mayForce {
                startTask?.cancel()   // ends the Steam this call started
                await Task.detached { [self] in
                    _ = try? await runner.stop(bottle, timeout: timings.stopWait)
                    _ = try? await runner.waitForExit(of: bottle, timeout: timings.stopWait)
                }.value
                await settleLauncher(startTask, ended: launcherEnded, wait: .zero)
                watcher.cancel()
                _ = await watcher.value
                throw error
            }
            // An existing bottle: leave everything running. A session keeps the drives safe from now on.
            // After a cancellation (a close is waiting) nothing is looked at: a session is made at once, and
            // ends by itself if nothing runs.
            let cancelled = error is CancellationError
            let stillRuns = cancelled ? true : await Task.detached { [self] () -> Bool in
                (try? await isBusy(bottle)) ?? true
            }.value
            if stillRuns, !context.sessionLive {
                _ = try? startSession(bottle, takeOver: true, problems: problems, watch: nil)
            }
            watcher.cancel()
            _ = await watcher.value
            if stillRuns, !cancelled {
                throw SteamError.programsLeftRunning(original: Self.describe(error))
            }
            throw error
        }
        watcher.cancel()
        if let problem = await watcher.value { problems.handler(problem) }
    }

    /// After the bottle has finished: gives the launcher process `wait` to end by itself, then cancels it
    /// (which ends only that one process) and waits for that, a limited time. Runs apart from the caller,
    /// so that the caller's own cancellation cannot cut it short.
    private func settleLauncher(_ task: Task<Void, Never>?, ended: Flag, wait: Duration) async {
        guard let task else { return }
        let clock = SuspendingClock()
        await Task.detached { [runner] in
            let first = clock.now + wait
            while !ended.isSet, clock.now < first { try? await Task.sleep(for: .milliseconds(25)) }
            guard !ended.isSet else { return }
            task.cancel()
            // Ending a process takes at most the runner's grace and give-up times.
            let last = clock.now + runner.terminationGrace + runner.giveUpAfter + .seconds(1)
            while !ended.isSet, clock.now < last { try? await Task.sleep(for: .milliseconds(25)) }
        }.value
    }

    /// After an unclean end of Steam (the note is there) and with no Steam running: puts Steam's own original
    /// back as `steamwebhelper.exe`, so that Steam's checksum check passes, starts Steam once and closes it
    /// politely (as in the first start), puts the fix back through the normal plan and clears the note.
    /// Nothing is stopped; a game that runs in the bottle is left alone. A stop at any step leaves the note
    /// and a good original under one of the names, and the next open repairs again.
    private func repairAfterUncleanEnd(_ bottle: Bottle, logs: OperationLogs, report: SteamProgressHandler,
                                       context plain: FixContext) async throws {
        var context = plain
        context.repairing = true
        report(.repairing)
        let fix = try fix(for: bottle)
        var startSteam = true
        for _ in 0..<6 {
            try Task.checkCancellation()
            let plan = try fix.plan()
            switch plan {
            case .restoreBackup:
                try fix.perform(plan)
                continue
            case .needsFirstStart(let remove):
                if remove.isEmpty { startSteam = false } else { try fix.perform(plan); continue }
            case .upToDate, .leaveToSteam, .install:
                try fix.putOriginalBack()
            }
            break
        }
        // With no original at all, `ensureFix` starts Steam to download it, which is the repair.
        if startSteam { try await firstStart(bottle, fix: fix, logs: logs, report: report, context: context) }
        try await ensureFix(bottle, logs: logs, report: report, context: context)
        try SteamUncleanNote.remove(bottle)
    }

    // MARK: - Open

    /// Opens Windows Steam and returns a session that lasts until all of the bottle's Wine programs
    /// have finished. Before every start the black-window fix is checked; if an update undid it,
    /// `progress` gets `.repairing`; the first time (the file does not exist yet) Steam is started once
    /// to update itself, with `.updating`.
    ///
    /// If Steam already runs in the bottle (for example after Dombay crashed), nothing is set up or
    /// repaired: the drives are protected again and a session takes over. If this app already has a
    /// session, `steam.exe` is started again, which brings Steam's window to the front; no second
    /// session is made (unless that session is just ending, then a new one is). Steam itself is started
    /// in a task that the caller cannot cancel.
    ///
    /// `onDriveLinkProblem` is called at once when a link to a Mac disk could not be removed.
    /// `onFixOutdated` is called once per session if a Steam update has replaced the fix while Steam runs;
    /// nothing is changed then, and the fix is repaired the next time Steam is opened.
    public func open(progress: SteamProgressHandler? = nil,
                     onDriveLinkProblem: DriveLinkProblemHandler? = nil,
                     onFixOutdated: (@Sendable () -> Void)? = nil) async throws -> SteamSession {
        try runner.install.validate()
        try SteamGate.lockInstance(for: bottles)
        let report: SteamProgressHandler = progress ?? { _ in }
        return try await gate.runStartup { [self] in
            try await openBody(report: report, problems: DriveProblems(onDriveLinkProblem), outdated: onFixOutdated)
        }
    }

    private func openBody(report: SteamProgressHandler, problems: DriveProblems,
                          outdated: (@Sendable () -> Void)?) async throws -> SteamSession {
        guard let bottle = try existingBottle(), !SteamPaths.isMarkedUnfinished(bottle),
              try SteamPaths.hasSteamExe(bottle) else { throw SteamError.notSetUp }
        _ = try fix(for: bottle)   // a helper that is missing is told before anything starts
        let logs = OperationLogs(runner)
        defer { logs.finish() }
        // Direct3D 11 is looked at once per open, even if the live session ends and the normal path follows.
        var directX11Done = false
        var directX11Note: String?
        func directX11(_ context: FixContext) async throws {
            guard !directX11Done else { return }
            directX11Done = true
            directX11Note = try await ensureDirectX11(bottle, logs: logs, report: report, context: context)
        }

        if let live = liveSession() {
            if !(try await steamIsRunning(bottle, problems: problems, probeBusy: false)) {
                let context = FixContext(mayForce: false, closeIfRunning: false, sessionLive: true, problems: problems)
                if SteamUncleanNote.exists(bottle), live.unclean.isSet {
                    // The session knows that its Steam did not end cleanly (a force quit, a failure).
                    try await repairAfterUncleanEnd(bottle, logs: logs, report: report, context: context)
                    live.unclean.clear()
                } else {
                    try await ensureFix(bottle, logs: logs, report: report, context: context)
                }
                try await directX11(context)
            }
            if try startSteamAgain(in: live, problems: problems) {
                if let note = directX11Note { SteamStore.append(note, to: live.log) }
                return live
            }
            // The session was just ending: a new one is made below.
        }
        try Task.checkCancellation()
        if try await steamIsRunning(bottle, problems: problems, probeBusy: true) {
            let taken = try startSession(bottle, takeOver: true, problems: problems, watch: nil)
            _ = try startSteamAgain(in: taken, problems: problems)
            return taken
        }
        let context = FixContext(mayForce: false, closeIfRunning: false, sessionLive: false, problems: problems)
        if SteamUncleanNote.exists(bottle) {
            try await repairAfterUncleanEnd(bottle, logs: logs, report: report, context: context)
        } else {
            try await ensureFix(bottle, logs: logs, report: report, context: context)
        }
        try await directX11(context)
        try Task.checkCancellation()
        let fix = try fix(for: bottle)
        let session = try startSession(bottle, takeOver: false, problems: problems,
                                        watch: FixWatch(fix: fix, stamp: fix.targetStamp(), outdated: outdated))
        // So that "Show log" shows it: the note is also the first line of this session's log.
        if let note = directX11Note { SteamStore.append(note, to: session.log) }
        return session
    }

    /// Starts `steam.exe` once more in a live session. A running Steam passes this on to its window
    /// and the new process ends. False if the session is already ending. A failure is kept for the
    /// session's result.
    private func startSteamAgain(in session: SteamSession, problems: DriveProblems) throws -> Bool {
        guard let launched = session.beginRelaunch() else { return false }
        do { try SteamUncleanNote.write(session.bottle) } catch {   // before every start
            session.endRelaunch(launched)
            throw error
        }
        let runner = self.runner, bottle = session.bottle, log = session.log
        Task {
            defer { session.endRelaunch(launched) }
            do {
                let result = try await runner.run([SteamPaths.windowsSteamExe], in: bottle, extraEnvironment: [:],
                                                  timeout: nil, log: log, onDriveLinkProblem: problems.handler,
                                                  launched: launched, insidePrepare: false)
                problems.note(result)
            } catch {
                session.problems.set(error.localizedDescription)
            }
        }
        return true
    }

    struct FixWatch: @unchecked Sendable {
        let fix: SteamWebHelperFix
        let stamp: String
        let outdated: (@Sendable () -> Void)?
    }

    private func startSession(_ bottle: Bottle, takeOver: Bool, problems: DriveProblems,
                              watch: FixWatch?) throws -> SteamSession {
        let log = try runner.newLog()
        let session = SteamSession(bottle: bottle, log: log, takeOver: takeOver)
        // The note is written, and made durable, before Steam starts, in the same step that makes this the
        // current session. Steam is not started if it cannot be written.
        try gate.begin(session) { try SteamUncleanNote.write(bottle) }
        let runner = self.runner, timings = self.timings
        let task = Task.detached { () -> SteamSessionResult in
            let clock = SuspendingClock()
            let started = clock.now
            var exitStatus: Int32?
            var runTime: Duration?
            var problem: String?
            var noticeTask: Task<Void, Never>?
            if let watch, let outdated = watch.outdated {
                noticeTask = Task {
                    var stamp = watch.stamp
                    let early = clock.now + timings.fixCheckEarlyPeriod
                    while !Task.isCancelled {
                        // Often at first (one `lstat` each time), when an update is most likely.
                        try? await Self.pause(clock.now < early ? timings.fixCheckEarlyInterval : timings.fixCheckInterval)
                        if Task.isCancelled { return }
                        let now = watch.fix.targetStamp()
                        guard now != stamp else { continue }
                        stamp = now
                        switch try? watch.fix.plan() {
                        case .upToDate?, nil: continue
                        default: outdated(); return
                        }
                    }
                }
            }
            if !takeOver {
                // No timeout, and never cancelled: cancelling would kill Steam.
                do {
                    let result = try await runner.run(
                        [SteamPaths.windowsSteamExe], in: bottle, extraEnvironment: [:], timeout: nil, log: log,
                        onDriveLinkProblem: problems.handler, launched: session.firstRunLaunched, insidePrepare: false)
                    exitStatus = result.exitStatus
                    problems.note(result)
                } catch {
                    problem = error.localizedDescription
                }
                if problem != nil || exitStatus != 0 { session.unclean.set() }
                runTime = started.duration(to: clock.now)
                session.firstRunEnded.set()
            }
            // Judged by the first `steam.exe` itself: a failure, or gone for good soon after starting.
            var quick = false
            if let runTime, runTime < timings.quickEnd {
                if problem != nil || exitStatus != 0 {
                    quick = true
                } else {
                    // The drives stay watched while looking whether Steam is still there.
                    let watcher = DriveLinkWatcher.start(bottle, onProblem: problems.handler)
                    try? await Self.pause(timings.restartGap)   // Steam may restart itself
                    let names = try? await Self.readProcesses(runner: runner, bottle: bottle,
                                                              limit: timings.commandTimeout, problems: problems)
                    quick = !(names?.contains("steam.exe") ?? false)
                    if quick { session.unclean.set() }
                    watcher.cancel()
                    _ = await watcher.value
                }
            }
            // The first process ending is not the end: Steam restarts itself after updates. Watch the
            // drives until the bottle's Wine server has finished, then look again after `restartGap`.
            // A failure of Wine's own commands does not end this: it is tried again until Wine is
            // confirmed finished, after 30 failures more slowly (Wine may still run, so the protection
            // goes on). Only a confirmed force quit, or a bottle that is gone, ends it otherwise.
            var failures = 0
            var lastEnd = clock.now
            func retryPause() async {
                let wait = failures > 30 ? timings.slowFailureRetry : timings.failureRetry
                let watcher = DriveLinkWatcher.start(bottle, onProblem: problems.handler)
                let until = clock.now + wait
                while clock.now < until, !session.endRequested.isSet {
                    try? await Self.pause(min(.milliseconds(50), max(.milliseconds(1), clock.now.duration(to: until))))
                }
                watcher.cancel()
                _ = await watcher.value
            }
            func cannotGoOn() -> Bool {
                session.endRequested.isSet || lstatMode(bottle.url.standardizedFileURL.path) == nil
            }
            loop: while true {
                do {
                    try await runner.keepDrivesSecure(in: bottle, onProblem: problems.handler)
                } catch let error as WineError where error == problems.first.value {
                    // Already reported to the caller; Wine has finished.
                } catch {
                    problem = problem ?? error.localizedDescription
                    failures += 1
                    if cannotGoOn() { break loop }
                    await retryPause()
                    continue loop
                }
                lastEnd = clock.now
                let watcher = DriveLinkWatcher.start(bottle, onProblem: problems.handler)
                try? await Self.pause(timings.restartGap)
                let again = try? await runner.waitForExit(of: bottle, timeout: timings.busyProbe)
                watcher.cancel()
                _ = await watcher.value
                switch again {
                case .finished(exitStatus: 0)?:
                    failures = 0
                    if session.beginEnding() { break loop }
                case .timedOut?:
                    failures = 0
                default:
                    failures += 1
                    if cannotGoOn() { break loop }
                    await retryPause()
                }
            }
            noticeTask?.cancel()
            // The note goes only if Steam and every program ended by themselves in a normal way: never after a
            // takeover, a stop or force quit, a failure; and never from a session that a newer one replaced.
            if !takeOver, !quick, exitStatus == 0, problem == nil, session.problems.value == nil,
               !session.unclean.isSet, !session.endRequested.isSet {
                self.gate.whileCurrent(session) { try? SteamUncleanNote.remove(bottle) }
            }
            if let watch, !takeOver, !quick, exitStatus == 0, problem == nil, !session.endRequested.isSet {
                // Steam ran with the fix in place and closed by itself: the previous original can go.
                try? watch.fix.confirmWorks()
            }
            let duration = started.duration(to: lastEnd)
            log.finish()
            session.markFinished()
            return SteamSessionResult(
                duration: duration, endedQuickly: !takeOver && quick,
                exitStatus: exitStatus, driveLinkError: problems.first.value,
                problem: problem ?? session.problems.value, logFile: log.url)
        }
        session.attach(task)
        return session
    }
}

/// Keeps the first problem with a link to a Mac disk and tells the caller once.
final class DriveProblems: @unchecked Sendable {
    let first = FirstValue<WineError>()
    private let external: DriveLinkProblemHandler?
    private let lock = NSLock()
    private var told = false

    init(_ external: DriveLinkProblemHandler?) { self.external = external }

    var handler: DriveLinkProblemHandler {
        { [self] problem in
            first.set(problem)
            let tell = lock.withLock { () -> Bool in
                if told { return false }
                told = true
                return true
            }
            if tell { external?(problem) }
        }
    }

    func note(_ result: WineRunResult) { if let problem = result.driveLinkError { handler(problem) } }

    func check() throws { if let problem = first.value { throw problem } }
}

/// The bottle this setup created, if it got that far.
private final class CreatedBottle: @unchecked Sendable {
    var bottle: Bottle?
}

/// The log of one operation's commands, made when first needed and finished at the end.
final class OperationLogs: @unchecked Sendable {
    private let runner: WineRunner
    private var mainLog: WineLog?

    init(_ runner: WineRunner) { self.runner = runner }

    func main() throws -> WineLog {
        if let mainLog { return mainLog }
        let log = try runner.newLog()
        mainLog = log
        return log
    }

    func finish() { mainLog?.finish() }
}
