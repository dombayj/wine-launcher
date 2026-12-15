import Foundation

/// One per Steam bottle in this process, shared by all `SteamStore` objects that use it. Set up and open
/// run one at a time and are cancelled by close and force quit, which run alone. Also holds the session.
final class SteamGate: @unchecked Sendable {
    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var gates: [String: SteamGate] = [:]
    nonisolated(unsafe) private static var instanceLocks: [String: Int32] = [:]

    static func gate(for bottles: BottleManager) -> SteamGate {
        let key = bottles.bottlesFolder.standardizedFileURL.path
        return registryLock.withLock {
            if let gate = gates[key] { return gate }
            let gate = SteamGate()
            gates[key] = gate
            return gate
        }
    }

    /// A second copy of Dombay must not look after the same bottles. The lock file lies beside the bottles
    /// folder; the descriptor is made close-on-exec so that no Wine program inherits it, and is kept for the
    /// life of this process (the lock goes with it, also after a crash).
    static func lockInstance(for bottles: BottleManager) throws {
        let folder = bottles.bottlesFolder.standardizedFileURL.deletingLastPathComponent()
        let path = folder.appendingPathComponent(".dombay.lock").path
        try registryLock.withLock {
            if instanceLocks[path] != nil { return }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw SteamError.anotherDombayRunning }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                close(fd)
                throw SteamError.anotherDombayRunning
            }
            instanceLocks[path] = fd
        }
    }

    /// The descriptor that holds the lock file (for tests).
    static func instanceLockDescriptor(for bottles: BottleManager) -> Int32? {
        let folder = bottles.bottlesFolder.standardizedFileURL.deletingLastPathComponent()
        return registryLock.withLock { instanceLocks[folder.appendingPathComponent(".dombay.lock").path] }
    }

    private let lock = NSLock()
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var cancelStartup: (@Sendable () -> Void)?
    private var epoch = 0
    var session: SteamSession? {
        get { lock.withLock { _session } }
        set { lock.withLock { _session = newValue } }
    }
    private var _session: SteamSession?

    /// Writes the note for an unclean end and makes `session` the current one, in one step, so that the
    /// end of an older session can never remove the note of a newer one.
    func begin(_ session: SteamSession, writeNote: () throws -> Void) throws {
        try lock.withLock {
            try writeNote()
            _session = session
        }
    }

    /// Runs `action` only if `session` is still the current one, under the same lock as `begin`.
    func whileCurrent(_ session: SteamSession, _ action: () -> Void) {
        lock.withLock { if _session === session { action() } }
    }

    /// Waits for the turn. `first` runs under the lock, in the same step that takes the turn or the
    /// place in the queue, so nothing can get in between.
    private func acquire(first: () -> Void = {}) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now = lock.withLock { () -> Bool in
                first()
                if !held { held = true; return true }
                waiters.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }

    private func release() {
        let next = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            if waiters.isEmpty { held = false; return nil }
            return waiters.removeFirst()
        }
        next?.resume()
    }

    /// Set up and open. The body runs in its own task, which close and force quit can cancel; the
    /// caller's cancellation is passed on to it. Throws `CancellationError` if close or force quit
    /// was called while this waited for its turn.
    func runStartup<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
        let asked = lock.withLock { epoch }
        await acquire()
        defer { release() }
        // One step under the lock: a close that comes later finds the cancel handler, and one that came
        // earlier is seen in the epoch. There is no moment in between.
        let task: Task<T, Error>? = lock.withLock {
            guard epoch == asked, !Task.isCancelled else { return nil }
            let task = Task { try await body() }
            cancelStartup = { task.cancel() }
            return task
        }
        guard let task else { throw CancellationError() }
        defer { lock.withLock { cancelStartup = nil } }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// Close and force quit: cancel what is starting or waiting to start, wait for it to end, then run alone.
    func runExclusive<T>(_ body: () async throws -> T) async throws -> T {
        // One step: a start that asks after this is behind the close in the queue, never ahead of it.
        // (`cancelStartup` only cancels a task, which is safe under the lock.)
        await acquire {
            epoch += 1
            cancelStartup?()
        }
        defer { release() }
        return try await body()
    }
}
