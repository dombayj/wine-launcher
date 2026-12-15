@testable import DombayUI
import Foundation

struct FakeError: Error, LocalizedError {
    let text: String
    var errorDescription: String? { text }
}

final class FakeSession: StoreSession, @unchecked Sendable {
    private let lock = NSLock()
    private var ended: StoreSessionEnd?
    private var waiters: [CheckedContinuation<StoreSessionEnd, Never>] = []

    func end(_ end: StoreSessionEnd = StoreSessionEnd()) {
        let waiting = lock.withLock { ended = end; defer { waiters = [] }; return waiters }
        waiting.forEach { $0.resume(returning: end) }
    }

    func waitForEnd() async -> StoreSessionEnd {
        await withCheckedContinuation { continuation in
            let now = lock.withLock { () -> StoreSessionEnd? in
                if ended == nil { waiters.append(continuation) }
                return ended
            }
            if let now { continuation.resume(returning: now) }
        }
    }
}

/// A store without Wine. `calls` lists what was asked of it, in order.
final class FakeStore: GameStore, @unchecked Sendable {
    let name = "Steam"
    private let lock = NSLock()
    private var _calls: [String] = []
    private var _setUp = false
    private var _lookError: FakeError?
    private var _events: StoreEvents?
    private var _closeResults: [Result<StoreCloseResult, FakeError>] = []

    /// Set before use.
    var setUpWork: @Sendable (StoreEvents) async throws -> Void = { _ in }
    var openWork: @Sendable (StoreEvents) async throws -> FakeSession = { _ in FakeSession() }
    var forceWork: @Sendable () async throws -> Void = {}
    var closeMacAccess: String?

    init(isSetUp: Bool = false) { _setUp = isSetUp }

    var calls: [String] { lock.withLock { _calls } }
    var events: StoreEvents? { lock.withLock { _events } }
    var lookError: FakeError? {
        get { lock.withLock { _lookError } }
        set { lock.withLock { _lookError = newValue } }
    }
    /// The answers of `close`, in order; the last one is repeated. Empty: finished.
    var closeResults: [Result<StoreCloseResult, FakeError>] {
        get { lock.withLock { _closeResults } }
        set { lock.withLock { _closeResults = newValue } }
    }
    private func note(_ call: String) { lock.withLock { _calls.append(call) } }

    func isSetUp() throws -> Bool {
        if let lookError { throw lookError }
        return lock.withLock { _setUp }
    }

    func setUp(events: StoreEvents) async throws {
        note("setUp")
        do { try await setUpWork(events) } catch { note("setUp ended"); throw error }
        lock.withLock { _setUp = true }
    }

    func open(events: StoreEvents) async throws -> any StoreSession {
        note("open")
        lock.withLock { _events = events }
        return try await openWork(events)
    }

    func close(timeout: Duration, onMacAccess: @escaping @Sendable (String) -> Void) async throws -> StoreCloseResult {
        note("close")
        if let closeMacAccess { onMacAccess(closeMacAccess) }
        let result = lock.withLock {
            _closeResults.count > 1 ? _closeResults.removeFirst() : _closeResults.first ?? .success(.finished)
        }
        return try result.get()
    }

    func forceQuit() async throws {
        note("forceQuit")
        try await forceWork()
    }

    func failure(for error: any Error) -> StoreFailure {
        StoreFailure(title: "Failed", message: error.localizedDescription)
    }
}

/// Waits until `condition` is true, for at most 5 seconds.
@MainActor
func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<500 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

@MainActor
func makeModel(_ store: FakeStore) -> StoreModel {
    StoreModel(store: store, closeTimeout: .milliseconds(10), closeRetryPause: .milliseconds(10))
}
