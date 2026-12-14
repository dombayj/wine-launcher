import Foundation

/// Starts one process and waits for it without blocking a thread.
/// Arguments are an array, never a shell string.
final class WineProcess: @unchecked Sendable {
    enum Stop { case cancelled, timedOut }

    struct Outcome {
        let status: Int32
        let endedBySignal: Bool
        let stop: Stop?
    }

    typealias Signal = @Sendable (pid_t, Int32) -> Void

    private let lock = NSLock()
    private let process = Process()
    private let signal: Signal
    private let grace: Duration
    private let giveUp: Duration
    private var continuation: CheckedContinuation<Outcome, Error>?
    private var started = false
    private var finished = false
    private var stop: Stop?
    private var escalation: Task<Void, Never>?

    private init(signal: @escaping Signal, grace: Duration, giveUp: Duration) {
        self.signal = signal
        self.grace = grace
        self.giveUp = giveUp
    }

    /// Runs `executable`. On cancellation, or after `timeout`, sends SIGTERM to
    /// that one process only; if it is still there after `grace`, SIGKILL.
    /// If it is still there `giveUp` after that (a process stuck in the kernel
    /// can ignore even SIGKILL), this throws `processWontStop` and returns.
    static func execute(
        executable: URL, arguments: [String], environment: [String: String],
        workingDirectory: URL? = nil, output: FileHandle, timeout: Duration? = nil,
        grace: Duration = .seconds(3), giveUp: Duration = .seconds(5),
        signal: @escaping Signal = { kill($0, $1) }
    ) async throws -> Outcome {
        let box = WineProcess(signal: signal, grace: grace, giveUp: giveUp)
        box.process.executableURL = executable
        box.process.arguments = arguments
        box.process.environment = environment
        box.process.currentDirectoryURL = workingDirectory
        box.process.standardInput = FileHandle.nullDevice
        box.process.standardOutput = output
        box.process.standardError = output

        let timer = timeout.map { limit in
            Task { try await Task.sleep(for: limit); box.requestStop(.timedOut) }
        }
        defer { timer?.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.start(continuation)
            }
        } onCancel: {
            box.requestStop(.cancelled)
        }
    }

    private func start(_ continuation: CheckedContinuation<Outcome, Error>) {
        lock.lock()
        defer { lock.unlock() }
        self.continuation = continuation
        process.terminationHandler = { [self] process in exited(process) }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil   // breaks the process/handler cycle
            self.continuation = nil
            continuation.resume(throwing: WineError.cannotStart(reason: (error as NSError).localizedDescription))
            return
        }
        started = true
        if stop != nil { terminateLocked() }
    }

    private func exited(_ process: Process) {
        lock.lock()
        finished = true
        let reason = stop
        let waiting = continuation   // nil if we gave up already: never resume twice
        continuation = nil
        escalation?.cancel()
        lock.unlock()
        process.terminationHandler = nil
        waiting?.resume(returning: Outcome(
            status: process.terminationStatus,
            endedBySignal: process.terminationReason == .uncaughtSignal,
            stop: reason))
    }

    private func requestStop(_ reason: Stop) {
        lock.lock()
        defer { lock.unlock() }
        if stop == nil { stop = reason }
        if started && !finished { terminateLocked() }
    }

    /// Call with the lock held.
    private func terminateLocked() {
        let pid = process.processIdentifier
        signal(pid, SIGTERM)
        guard escalation == nil else { return }
        escalation = Task { [self] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled else { return }
            guard isAlive() else { return }
            signal(pid, SIGKILL)
            try? await Task.sleep(for: giveUp)
            guard !Task.isCancelled else { return }
            takeContinuation()?.resume(throwing: WineError.processWontStop)
        }
    }

    private func isAlive() -> Bool { lock.lock(); defer { lock.unlock() }; return !finished }

    private func takeContinuation() -> CheckedContinuation<Outcome, Error>? {
        lock.lock(); defer { lock.unlock() }
        let c = continuation
        continuation = nil
        return c
    }
}
