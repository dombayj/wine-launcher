import Foundation
import Observation

/// Closing a store: first the store, then the rest of its bottle. Used for quitting Dombay and for
/// restarting the store. Nothing is forced unless the user chooses Force Quit.
@MainActor @Observable
public final class ClosingModel: Identifiable {
    public enum Purpose: Sendable { case quit, restart }

    public enum State: Equatable, Sendable {
        case closing
        /// It takes long: the user is asked. `programs` is empty if the store itself still runs.
        case asking(programs: [String])
        /// The user chose Keep Waiting.
        case waiting(programs: [String])
        case forcing
        case failed(message: String, afterForcing: Bool)
        /// Everything is closed, but the user must still see this before Dombay quits.
        case macAccess(String)
        case finished
    }

    public enum Outcome: Sendable {
        /// All closed, or the user chose to quit although something still runs.
        case proceed
        /// The user gave up a restart.
        case cancelled
    }

    public let storeName: String
    public let purpose: Purpose
    public private(set) var state: State = .closing

    private let store: any GameStore
    private let timeout: Duration
    private let retryPause: Duration
    /// The warning about the Mac's files on the home screen: what it was at the start, and what it is now.
    private let knownMacAccess: String?
    private let currentMacAccess: @MainActor () -> String?
    private let macAccess = Box<String>()
    private let beforeClosing: @MainActor () async -> Void
    private let completion: @MainActor (Outcome, _ macAccess: String?) -> Void
    private var task: Task<Void, Never>?
    private var isDone = false

    /// - Parameters:
    ///   - beforeClosing: Waited for first: a setup or opening that is being cancelled.
    ///   - completion: Called exactly once.
    init(store: any GameStore, purpose: Purpose, timeout: Duration, retryPause: Duration,
         currentMacAccess: @escaping @MainActor () -> String?,
         beforeClosing: @escaping @MainActor () async -> Void,
         completion: @escaping @MainActor (Outcome, _ macAccess: String?) -> Void) {
        self.store = store
        storeName = store.name
        self.purpose = purpose
        self.timeout = timeout
        self.retryPause = retryPause
        self.currentMacAccess = currentMacAccess
        knownMacAccess = currentMacAccess()
        self.beforeClosing = beforeClosing
        self.completion = completion
    }

    func start() {
        state = .closing
        replaceTask { [self] in
            await beforeClosing()
            await closeUntilFinished()
        }
    }

    // MARK: - What the user can choose

    public func keepWaiting() {
        if case .asking(let programs) = state { state = .waiting(programs: programs) }
    }

    public func forceQuit() {
        guard !isDone, state != .forcing else { return }
        state = .forcing
        replaceTask { [self] in
            do {
                try await store.forceQuit()
                allClosed()
            } catch {
                state = .failed(message: store.failure(for: error).message, afterForcing: true)
            }
        }
    }

    /// After a failure: asks the store to close again, without forcing anything.
    public func tryAgain() {
        guard case .failed = state else { return }
        start()
    }

    /// Quits Dombay although programs may still run. Offered only after Force Quit has failed.
    public func quitAnyway() {
        guard purpose == .quit, case .failed(_, afterForcing: true) = state else { return }
        finish(.proceed)
    }

    /// Gives up a restart. The store keeps running if it has not closed yet.
    public func cancel() {
        guard purpose == .restart, !isDone, state != .forcing else { return }
        task?.cancel()
        finish(.cancelled)
    }

    /// The user has read the last warning.
    public func acknowledge() {
        if case .macAccess = state { finish(.proceed) }
    }

    // MARK: - Work

    /// Runs `work` after the earlier work has been cancelled and has ended, so that two never overlap.
    private func replaceTask(_ work: @escaping @MainActor () async -> Void) {
        let old = task
        old?.cancel()
        task = Task {
            await old?.value
            await work()
        }
    }

    /// Goes on while the user is asked: if the programs end meanwhile, the question goes away.
    private func closeUntilFinished() async {
        let box = macAccess
        while !Task.isCancelled {
            do {
                let result = try await store.close(timeout: timeout, onMacAccess: { box.setIfEmpty($0) })
                if Task.isCancelled { return }
                switch result {
                case .finished: return allClosed()
                case .stillRunning: stillOpen([])
                case .programsStillRunning(let names): stillOpen(names)
                }
                try await Task.sleep(for: retryPause)
            } catch {
                if Task.isCancelled { return }
                state = .failed(message: store.failure(for: error).message, afterForcing: false)
                return
            }
        }
    }

    private func stillOpen(_ programs: [String]) {
        if case .waiting = state { state = .waiting(programs: programs) } else { state = .asking(programs: programs) }
    }

    private func allClosed() {
        if purpose == .quit, let problem = macAccess.value ?? currentMacAccess(), problem != knownMacAccess {
            state = .macAccess(problem)   // it would be lost if Dombay quit now
        } else {
            finish(.proceed)
        }
    }

    private func finish(_ outcome: Outcome) {
        guard !isDone else { return }
        isDone = true
        state = .finished
        completion(outcome, macAccess.value)
    }
}

/// Keeps the first value set, from any thread.
final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    func setIfEmpty(_ value: T) { lock.withLock { if stored == nil { stored = value } } }
    var value: T? { lock.withLock { stored } }
}
