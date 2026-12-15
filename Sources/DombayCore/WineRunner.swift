import Foundation

/// Result of a Wine run. A nonzero exit is a result, not an error.
public struct WineRunResult: Equatable, Sendable {
    public let exitStatus: Int32
    /// True if the process was ended by a signal; then `exitStatus` is the signal number.
    public let endedBySignal: Bool
    public let logFile: URL
    /// What securing the bottle before the start found, including links in
    /// `drive_c` that lead outside (`outsideLinks`), which are not changed.
    public let securityReport: SecurityReport
    /// Set if a link to a Mac disk could not be removed while Wine ran. The
    /// bottle may then still reach Mac files. Never ignore it.
    public let driveLinkError: WineError?
    public var succeeded: Bool { exitStatus == 0 && !endedBySignal && driveLinkError == nil }

    /// The same result with what a later securing found added to the report.
    func adding(_ more: SecurityReport) -> WineRunResult {
        var report = securityReport
        report.removedLinks += more.removedLinks
        report.replacedFolders += more.replacedFolders
        report.leftAlone += more.leftAlone.filter { !report.leftAlone.contains($0) }
        report.outsideLinks = more.outsideLinks   // the newest look at `drive_c`
        return WineRunResult(exitStatus: exitStatus, endedBySignal: endedBySignal, logFile: logFile,
                             securityReport: report, driveLinkError: driveLinkError)
    }
}

public enum WineWaitResult: Equatable, Sendable {
    case finished(exitStatus: Int32)
    case endedBySignal(Int32)
    case timedOut
}

public enum WineStopResult: Equatable, Sendable {
    case stopped
    case nothingWasRunning
}

/// Runs Wine in bottles. Each call starts a separate process; Wine is never linked.
///
/// Cancellation: cancelling the task sends SIGTERM to the one process this call
/// started (`wine`, `wineserver -w`, ...), SIGKILL if it is still there after
/// `terminationGrace`, and then throws `CancellationError`. A timeout does the
/// same. With real Wine this also ends the Windows program that was started
/// directly (seen with Notepad), without a clean exit, so never cancel or time
/// out a run of Steam. Programs started by that program, `wineserver` and
/// Wine's other background processes keep running; use `stop(_:)` for those. If a
/// process ignores even SIGKILL, the call gives up after `giveUpAfter` and
/// throws `processWontStop`.
///
/// Mac disks: Wine recreates links to mounted disks (`d:`, `d::`) shortly after
/// each start (measured 45 to 214 ms) and when a disk is mounted later. `run`
/// removes them while it runs (every 50 ms for the first 3 seconds, then every
/// 250 ms) and once at the end, so a program can see such a drive for up to
/// that long. Programs that outlive the process `run` started need
/// `keepDrivesSecure(in:)`. A removal problem is returned in
/// `WineRunResult.driveLinkError` (or thrown instead of `runTimedOut`), and
/// passed to `onDriveLinkProblem` at once, even if the run is cancelled (then
/// only the callback hears of it, since `CancellationError` is thrown).
public struct WineRunner: Sendable {
    /// `~/Library/Application Support/Dombay/Logs`. Production only.
    public static var productionLogsFolder: URL {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Dombay/Logs", isDirectory: true)
    }

    public let install: WineInstall
    public let logsFolder: URL
    public let terminationGrace: Duration
    public let giveUpAfter: Duration
    /// How long `prepare` waits for `wineserver -w` to return before deciding the bottle is in use.
    /// Real Wine took up to 4.2 seconds for a bottle that was not in use.
    public let inUseCheck: Duration
    /// A log over this many bytes is cut (see `WineLogs`).
    public let logLimit: Int64
    /// How often logs still held open are checked against `logLimit`.
    public let logCheckInterval: Duration
    private let inherited: [String: String]

    /// `inheritedEnvironment`, `logLimit` and `logCheckInterval` are injectable for tests.
    public init(install: WineInstall, logsFolder: URL,
                terminationGrace: Duration = .seconds(3), giveUpAfter: Duration = .seconds(5),
                inUseCheck: Duration = .seconds(10),
                logLimit: Int64 = 50 * 1024 * 1024, logCheckInterval: Duration = .seconds(5),
                inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment) {
        self.install = install
        self.logsFolder = logsFolder
        self.terminationGrace = terminationGrace
        self.giveUpAfter = giveUpAfter
        self.inUseCheck = inUseCheck
        self.logLimit = logLimit
        self.logCheckInterval = logCheckInterval
        self.inherited = inheritedEnvironment
    }

    /// The inherited environment without `WINE*` and `DYLD_*`, MoltenVK told to
    /// log only warnings and errors (`extra` can change that), then `extra`,
    /// and `WINEPREFIX` set to the bottle last, so nothing can override it.
    /// `WINEDLLOVERRIDES` always switches off `winemenubuilder.exe` (which would
    /// write menu entries, file types and icons outside the bottle), added to
    /// whatever `extra` passes; any setting for it in `extra` is dropped.
    func environment(for bottle: Bottle, extra: [String: String] = [:]) -> [String: String] {
        var env = inherited.filter { !$0.key.hasPrefix("WINE") && !$0.key.hasPrefix("DYLD_") }
        env["MVK_CONFIG_LOG_LEVEL"] = "2"
        env.merge(extra) { _, new in new }
        env["WINEDLLOVERRIDES"] = Self.overrides(adding: extra["WINEDLLOVERRIDES"])
        env["WINEPREFIX"] = bottle.url.standardizedFileURL.path
        return env
    }

    static let menuBuilderOff = "winemenubuilder.exe=d"

    /// The caller's overrides (`dll1,dll2=n;dll3=b`) without any entry for
    /// `winemenubuilder`, then ours last.
    static func overrides(adding caller: String?) -> String {
        var kept: [String] = []
        for entry in (caller ?? "").split(separator: ";", omittingEmptySubsequences: true) {
            let parts = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let names = parts[0].split(separator: ",", omittingEmptySubsequences: true).filter {
                let n = $0.trimmingCharacters(in: .whitespaces).lowercased()
                return n != "winemenubuilder" && n != "winemenubuilder.exe"
            }
            if names.isEmpty { continue }
            kept.append(names.joined(separator: ",") + (parts.count > 1 ? "=" + parts[1] : ""))
        }
        return (kept + [menuBuilderOff]).joined(separator: ";")
    }

    private static func lockKey(_ bottle: Bottle) -> String {
        realPath(bottle.url.standardizedFileURL.path) ?? bottle.url.standardizedFileURL.path
    }

    private func check(_ bottle: Bottle) throws {
        try install.validate()
        guard let mode = lstatMode(bottle.url.standardizedFileURL.path), mode & S_IFMT == S_IFDIR else {
            throw WineError.notARealFolder(bottle.name)
        }
    }

    /// Wine builds a bottle that was not set up with `z:` and links to the Mac's
    /// folders, so a run needs real `drive_c` and `dosdevices` folders and a
    /// `c:` link to the bottle's own `drive_c`. Checked before anything starts.
    private func checkPrepared(_ bottle: Bottle) throws {
        let root = bottle.url.standardizedFileURL.path
        func isDir(_ path: String) -> Bool { (lstatMode(path) ?? 0) & S_IFMT == S_IFDIR }
        guard isDir(root + "/drive_c"), isDir(root + "/dosdevices"),
              (lstatMode(root + "/dosdevices/c:") ?? 0) & S_IFMT == S_IFLNK,
              let c = realPath(root + "/dosdevices/c:"), c == realPath(root + "/drive_c")
        else { throw WineError.bottleNotPrepared(bottle.name) }
    }

    /// Wine needs a valid working directory: the bottle's real `drive_c`.
    private func workingDirectory(_ bottle: Bottle) -> URL? {
        guard let real = realPath(bottle.url.standardizedFileURL.path + "/drive_c"),
              (lstatMode(real) ?? 0) & S_IFMT == S_IFDIR else { return nil }
        return URL(fileURLWithPath: real, isDirectory: true)
    }

    /// With no Z: drive, a program given as a Mac path outside the bottle makes
    /// Wine crash, so it is refused. Only the first argument (the program) is
    /// looked at. Paths inside the bottle and `C:\` paths are fine.
    private func checkProgram(_ arguments: [String], _ bottle: Bottle) throws {
        guard let program = arguments.first, program.hasPrefix("/") else { return }
        let path = bottle.url.standardizedFileURL.path
        let root = realPath(path) ?? path
        let real = Self.resolved(program)
        guard real == root || real.hasPrefix(root + "/") else { throw WineError.programOutsideBottle(program) }
    }

    /// Real path of `path`, also if it does not exist: the nearest existing
    /// parent is resolved (so `/var` becomes `/private/var`) and the rest added.
    private static func resolved(_ path: String) -> String {
        var url = URL(fileURLWithPath: path).standardizedFileURL
        var rest: [String] = []
        while realPath(url.path) == nil, url.path != "/" {
            rest.insert(url.lastPathComponent, at: 0)
            url.deleteLastPathComponent()
        }
        return ([realPath(url.path) ?? url.path] + rest).joined(separator: "/")
    }

    // MARK: - Logs

    /// A new log that several runs can share (pass it to `run` and `prepare`).
    /// It counts as one log. Call `finish()` when done.
    public func newLog() throws -> WineLog {
        let logs = WineLogs(folder: logsFolder, limit: logLimit, checkInterval: logCheckInterval)
        logs.prune(keep: 9)   // first, so a full disk does not stop old logs from being cleared
        let log = try logs.create()
        logs.prune()
        return log
    }

    // MARK: - Run

    /// Runs `wine <arguments>` in the bottle and returns when that process exits.
    /// The bottle is secured first. Stdout and stderr go straight to the log
    /// (a new one, or `log` if given, which must not be finished), so a
    /// background process holding the output open does not delay the return.
    /// With `timeout`, the process is ended after it and `runTimedOut` is thrown.
    public func run(_ arguments: [String], in bottle: Bottle,
                    extraEnvironment: [String: String] = [:],
                    timeout: Duration? = nil, log: WineLog? = nil,
                    onDriveLinkProblem: DriveLinkProblemHandler? = nil) async throws -> WineRunResult {
        try await run(arguments, in: bottle, extraEnvironment: extraEnvironment, timeout: timeout, log: log,
                      onDriveLinkProblem: onDriveLinkProblem, launched: nil, insidePrepare: false)
    }

    /// `launched` is set just before Wine is started. `insidePrepare` is only
    /// for `prepare`'s own runs, which are not refused because of its record
    /// in `BottleLocks`; callers outside this file cannot use it.
    func run(_ arguments: [String], in bottle: Bottle, extraEnvironment: [String: String],
             timeout: Duration?, log: WineLog?, onDriveLinkProblem: DriveLinkProblemHandler?,
             launched: Flag?, insidePrepare: Bool) async throws -> WineRunResult {
        try check(bottle)
        try checkPrepared(bottle)
        try checkProgram(arguments, bottle)
        // Registered before any await or launch, released on every exit.
        let key = Self.lockKey(bottle)
        if !insidePrepare {
            guard BottleLocks.acquireRun(key) else { throw WineError.bottleBeingSetUp(bottle.name) }
        }
        defer { if !insidePrepare { BottleLocks.releaseRun(key) } }
        try Task.checkCancellation()
        let security = try BottleSecurity.secure(bottle)
        let target = try log ?? newLog()
        defer { if log == nil { target.finish() } }
        let output = try target.duplicateHandle()   // this run's own copy
        defer { try? output.close() }

        launched?.set()
        let watcher = DriveLinkWatcher.start(bottle, onProblem: onDriveLinkProblem)
        let outcome: WineProcess.Outcome
        do {
            outcome = try await WineProcess.execute(
                executable: install.wine, arguments: arguments,
                environment: environment(for: bottle, extra: extraEnvironment),
                workingDirectory: workingDirectory(bottle), output: output, timeout: timeout,
                grace: terminationGrace, giveUp: giveUpAfter)
        } catch {
            watcher.cancel()
            _ = await watcher.value
            throw error
        }
        watcher.cancel()
        let problem = await watcher.value
        switch outcome.stop {
        case .cancelled: throw CancellationError()
        case .timedOut: throw problem ?? WineError.runTimedOut
        case nil: break
        }
        return WineRunResult(exitStatus: outcome.status, endedBySignal: outcome.endedBySignal,
                             logFile: target.url, securityReport: security, driveLinkError: problem)
    }

    // MARK: - Wait and stop

    /// `wineserver -w` for this bottle only: returns when its Wine processes
    /// have finished, or `.timedOut` (the waiting process is then ended; the
    /// Wine processes are not). A wineserver ended by a signal is reported as
    /// such, not as success.
    public func waitForExit(of bottle: Bottle, timeout: Duration) async throws -> WineWaitResult {
        let outcome = try await server("-w", bottle, timeout: timeout)
        if outcome.stop == .cancelled { throw CancellationError() }
        if outcome.stop == .timedOut { return .timedOut }
        return outcome.endedBySignal ? .endedBySignal(outcome.status) : .finished(exitStatus: outcome.status)
    }

    /// `wineserver -k` for this bottle only: asks its Wine processes to end.
    /// wineserver exits 1 when nothing is running; that is `.nothingWasRunning`.
    /// Nothing is saved or confirmed. Throws `stopTimedOut` after `timeout`.
    @discardableResult
    public func stop(_ bottle: Bottle, timeout: Duration = .seconds(30)) async throws -> WineStopResult {
        let outcome = try await server("-k", bottle, timeout: timeout)
        if outcome.stop == .cancelled { throw CancellationError() }
        if outcome.stop == .timedOut { throw WineError.stopTimedOut }
        if outcome.endedBySignal { throw WineError.wineserverFailed("it was ended by signal \(outcome.status).") }
        switch outcome.status {
        case 0: return .stopped
        case 1: return .nothingWasRunning
        default: throw WineError.wineserverFailed("it exited with status \(outcome.status).")
        }
    }

    /// Keeps removing links to Mac disks from the bottle until its Wine
    /// processes have finished (`wineserver -w`, which must exit with 0), then
    /// once more. For programs that outlive the process `run` started, such as
    /// Steam's games: call it right after starting them. If no Wine process is
    /// running yet it returns at once. Throws the first removal problem (also
    /// passed to `onProblem` at once). Cancelling stops it with
    /// `CancellationError`.
    public func keepDrivesSecure(in bottle: Bottle, onProblem: DriveLinkProblemHandler? = nil) async throws {
        try check(bottle)
        let watcher = DriveLinkWatcher.start(bottle, onProblem: onProblem)
        let outcome: WineProcess.Outcome
        do {
            outcome = try await server("-w", bottle, timeout: nil)
        } catch {
            watcher.cancel()
            _ = await watcher.value
            throw error
        }
        watcher.cancel()
        let problem = await watcher.value
        if outcome.stop == .cancelled { throw CancellationError() }
        if let problem { throw problem }
        if outcome.endedBySignal { throw WineError.wineserverFailed("it was ended by signal \(outcome.status).") }
        if outcome.status != 0 { throw WineError.wineserverFailed("it exited with status \(outcome.status).") }
    }

    private func server(_ flag: String, _ bottle: Bottle, timeout: Duration?) async throws -> WineProcess.Outcome {
        try check(bottle)
        try Task.checkCancellation()
        // wineserver's own output is not logged.
        return try await WineProcess.execute(
            executable: install.wineserver, arguments: [flag],
            environment: environment(for: bottle), workingDirectory: workingDirectory(bottle),
            output: .nullDevice, timeout: timeout, grace: terminationGrace, giveUp: giveUpAfter)
    }

    // MARK: - Prepare

    /// Sets up a new bottle. A bottle that already has Wine programs running
    /// (`wineserver -w` does not return within `inUseCheck`, set when creating the runner), or that another
    /// `prepare` or a `run` in this app is working on, is refused with `bottleInUse` and
    /// never stopped. While `prepare` works, `run` on the bottle is refused too.
    ///
    /// Then, before Wine has run, the bottle gets `drive_c`, `dosdevices` with
    /// only `c:` and private user folders for `userName` (see
    /// `BottleSecurity.seedPrivateLayout`), so Wine does not create `z:` or
    /// links to the Mac's folders. Then `wineboot --init` runs with the Mono and
    /// Gecko prompts off (this step only), then the bottle's Wine processes are
    /// waited for, then the bottle is secured.
    ///
    /// All steps write to one log: `log` if given (not finished), else a new one.
    ///
    /// If anything fails after Wine was started by this call (an error, a
    /// timeout, cancellation, a wineboot that fails, a wineserver that does not
    /// exit with status 0), the bottle's Wine processes are stopped and waited
    /// for (up to `cleanupTimeout` each) and the bottle is secured, even if the
    /// task is cancelled; then the original error is thrown. A wineboot that
    /// exits nonzero is returned as a result after this cleanup. If the cleanup
    /// fails in any step, `bottleNotSafe` is thrown instead: remove that bottle.
    /// If Wine was never started, nothing is stopped.
    public func prepare(_ bottle: Bottle, userName: String = NSUserName(), log: WineLog? = nil,
                        bootTimeout: Duration = .seconds(300), waitTimeout: Duration = .seconds(120),
                        cleanupTimeout: Duration = .seconds(30)) async throws -> WineRunResult {
        try check(bottle)
        if let log, !log.isOpen { throw WineError.logFinished }
        let key = Self.lockKey(bottle)
        guard BottleLocks.acquirePrepare(key) else { throw WineError.bottleInUse(bottle.name) }
        defer { BottleLocks.releasePrepare(key) }
        switch try await waitForExit(of: bottle, timeout: inUseCheck) {
        case .finished(exitStatus: 0): break
        case .timedOut: throw WineError.bottleInUse(bottle.name)
        case .finished(let status): throw WineError.wineserverFailed("it exited with status \(status).")
        case .endedBySignal(let signal): throw WineError.wineserverFailed("it was ended by signal \(signal).")
        }

        try BottleSecurity.seedPrivateLayout(bottle, userName: userName)
        let target = try log ?? newLog()
        defer { if log == nil { target.finish() } }

        let launched = Flag()
        var result: WineRunResult
        do {
            result = try await run(["wineboot", "--init"], in: bottle,
                                   extraEnvironment: ["WINEDLLOVERRIDES": "mscoree,mshtml="],
                                   timeout: bootTimeout, log: target, onDriveLinkProblem: nil,
                                   launched: launched, insidePrepare: true)
            if let problem = result.driveLinkError { throw problem }
            if result.succeeded {
                // The same switch-off as in the environment, kept in the bottle itself.
                result = try await run(
                    ["reg", "add", "HKCU\\Software\\Wine\\DllOverrides", "/v", "winemenubuilder.exe",
                     "/t", "REG_SZ", "/d", "", "/f"],
                    in: bottle, extraEnvironment: [:], timeout: bootTimeout, log: target,
                    onDriveLinkProblem: nil, launched: launched, insidePrepare: true)
                if let problem = result.driveLinkError { throw problem }
            }
            if result.succeeded {
                switch try await waitForExit(of: bottle, timeout: waitTimeout) {
                case .finished(exitStatus: 0): break
                case .finished(let status): throw WineError.wineserverFailed("it exited with status \(status).")
                case .endedBySignal(let signal): throw WineError.wineserverFailed("it was ended by signal \(signal).")
                case .timedOut: throw WineError.waitTimedOut
                }
                result = result.adding(try BottleSecurity.secure(bottle))
            }
        } catch {
            if launched.isSet { try await cleanUp(bottle, timeout: cleanupTimeout) }
            throw error
        }
        if !result.succeeded { try await cleanUp(bottle, timeout: cleanupTimeout) }
        return result
    }

    /// Stops, waits and secures, in a task that is not cancelled even if the
    /// caller was. Every step is tried even if an earlier one failed; if any
    /// failed, `bottleNotSafe` is thrown.
    private func cleanUp(_ bottle: Bottle, timeout: Duration) async throws {
        let safe = await Task.detached { [self] () -> Bool in
            var safe = true
            do { _ = try await stop(bottle, timeout: timeout) } catch { safe = false }
            do {
                if try await waitForExit(of: bottle, timeout: timeout) != .finished(exitStatus: 0) { safe = false }
            } catch { safe = false }
            do { try BottleSecurity.secure(bottle) } catch { safe = false }
            return safe
        }.value
        if !safe { throw WineError.bottleNotSafe(bottle.name) }
    }
}

/// A flag that can be set once from any thread.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    func clear() { lock.lock(); value = false; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

/// What is going on in each bottle of this process, by real path. Any number
/// of runs may share a bottle; `prepare` needs it alone. Each side is refused
/// while the other is active. (Programs left by earlier runs or other apps are
/// found by `prepare`'s `wineserver -w` check instead.)
enum BottleLocks {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var runs: [String: Int] = [:]
    nonisolated(unsafe) private static var preparing: Set<String> = []

    static func acquireRun(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !preparing.contains(key) else { return false }
        runs[key, default: 0] += 1
        return true
    }
    static func releaseRun(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        let left = (runs[key] ?? 1) - 1
        runs[key] = left > 0 ? left : nil
    }
    static func acquirePrepare(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard runs[key] == nil else { return false }
        return preparing.insert(key).inserted
    }
    static func releasePrepare(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        preparing.remove(key)
    }
}
