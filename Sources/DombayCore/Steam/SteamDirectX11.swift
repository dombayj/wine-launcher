import Foundation

extension SteamStore {
    /// Direct3D 11 for Pummel Party (see `DirectX11Setup`). Called while Steam is not running and before
    /// `steam.exe` is started. It is an extra: a failure is written to the log and tried again at the next
    /// open, and never stops Steam. Cancellation, and the problems with links to Mac disks, are not
    /// swallowed: they go on exactly as everywhere else.
    ///
    /// Returns the note that was written to the log if the step failed, so that the caller can add it to the
    /// log of the Steam session too. Where no session watches the drives yet (`sessionLive` is false), the
    /// links to Mac disks are watched during the step, but only if there is something to do.
    func ensureDirectX11(_ bottle: Bottle, logs: OperationLogs, report: SteamProgressHandler,
                         context: FixContext) async throws -> String? {
        guard let setup = directX11 else { return nil }
        var watcher: Task<WineError?, Never>?
        func stopWatching() async -> WineError? {
            guard let running = watcher else { return nil }
            watcher = nil
            running.cancel()
            return await running.value
        }
        do {
            guard try setup.hasWork(in: bottle) else { return nil }
            if !context.sessionLive { watcher = DriveLinkWatcher.start(bottle, onProblem: context.problems.handler) }
            try await setup.ensure(in: bottle, report: report) { settings in
                try await applyRegistry(in: bottle, log: try logs.main(), problems: context.problems,
                                        settings: settings, waitForWine: !context.sessionLive,
                                        saveWait: timings.registrySaveWait)
            }
        } catch is CancellationError {
            _ = await stopWatching()
            throw CancellationError()
        } catch let error as WineError where Self.isSecurityProblem(error) {
            _ = await stopWatching()
            throw error
        } catch {
            if let problem = await stopWatching() { context.problems.handler(problem) }
            if Task.isCancelled { throw CancellationError() }
            let note = "DirectX 11 for Pummel Party could not be set up: \(Self.summary(of: error)) "
                + "Dombay will try again the next time you open Steam.\nReason: \(Self.reason(of: error))"
            if let log = try? logs.main() { Self.append(note, to: log) }
            return note
        }
        if let problem = await stopWatching() { context.problems.handler(problem) }
        return nil
    }

    private static func summary(of error: Error) -> String {
        (error as? DirectX11Error)?.summary ?? "a step failed."
    }

    /// The technical reason, in the error's own words (never Swift's own syntax).
    private static func reason(of error: Error) -> String {
        if let known = error as? DirectX11Error { return known.description }
        if let plain = error as? LocalizedError, let text = plain.errorDescription { return text }
        if let text = error as? CustomStringConvertible { return text.description }
        return error.localizedDescription
    }

    static func append(_ text: String, to log: WineLog) {
        guard let handle = try? log.duplicateHandle() else { return }
        defer { try? handle.close() }
        try? handle.write(contentsOf: Data(("Dombay: " + text + "\n").utf8))
    }
}
