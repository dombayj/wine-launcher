import Foundation
import Observation

/// One store on the home screen: what it shows and what clicking it does.
@MainActor @Observable
public final class StoreModel: Identifiable {
    public enum Phase: Equatable, Sendable {
        case ready(isSetUp: Bool)
        case working(StoreStage, canCancel: Bool)
        case open
        case failed(StoreFailure)
    }

    public let name: String
    public private(set) var phase: Phase = .ready(isSetUp: false)
    /// Windows programs may be able to reach the Mac's files; the text says why. Stays until dismissed.
    public private(set) var macAccess: String?
    /// The store updated itself while open, and has to be restarted.
    public private(set) var needsRestart = false
    /// Set while the store is being closed, for a restart or because Dombay quits.
    public private(set) var closing: ClosingModel?

    private let store: any GameStore
    private let closeTimeout: Duration
    private let closeRetryPause: Duration
    private var attempt: Task<Void, Never>?
    private var attemptID = 0
    private var session: (any StoreSession)?
    private var isQuitting = false
    private var closingID = 0
    /// The failure was found by looking, not by a click.
    private var failedWhileLooking = false
    private var activity: (any NSObjectProtocol)?

    public init(store: any GameStore, closeTimeout: Duration = .seconds(30), closeRetryPause: Duration = .seconds(1)) {
        self.store = store
        name = store.name
        self.closeTimeout = closeTimeout
        self.closeRetryPause = closeRetryPause
        refresh()
    }

    public var isWorking: Bool { if case .working = phase { true } else { false } }
    /// False while a click on the store would do nothing.
    public var canActivate: Bool { !isWorking && closing == nil && !isQuitting }

    /// Looks again whether the store can be used, while nothing is going on.
    public func refresh() {
        guard canActivate, session == nil else { return }
        if case .failed = phase, !failedWhileLooking { return }   // stays until the user tries again
        showIdle()
    }

    private func showIdle() {
        do {
            phase = .ready(isSetUp: try store.isSetUp())
            failedWhileLooking = false
        } catch {
            phase = .failed(store.failure(for: error))
            failedWhileLooking = true
        }
    }

    // MARK: - Opening

    /// Try Again. If the failure was found before any click, it only looks again and starts nothing.
    public func tryAgain() {
        if failedWhileLooking { refresh() } else { activate() }
    }

    /// The click on the store: sets it up if needed, then opens it or brings it to the front.
    public func activate() { activate(afterEndOf: nil) }

    private func activate(afterEndOf old: (any StoreSession)?) {
        guard canActivate else { return }
        attemptID += 1
        let id = attemptID
        set(.working(StoreStage("Opening \(name)…"), canCancel: false))
        attempt = Task {
            // After a restart: only a new session looks for later updates of the store again.
            _ = await old?.waitForEnd()
            await run(id)
        }
    }

    public func cancelSetup() {
        guard case .working(_, canCancel: true) = phase else { return }
        set(.working(StoreStage("Cancelling…", detail: "The unfinished setup is being removed."), canCancel: false))
        attemptID += 1   // later stages of this setup are not shown any more
        attempt?.cancel()
    }

    private func run(_ id: Int) async {
        do {
            if try !store.isSetUp() {
                set(.working(StoreStage("Setting up \(name)…"), canCancel: true))
                try await store.setUp(events: events(id, canCancel: true))
                try Task.checkCancellation()
                set(.working(StoreStage("Opening \(name)…"), canCancel: false))
            }
            try Task.checkCancellation()
            let opened = try await store.open(events: events(id, canCancel: false))
            if session !== opened {
                session = opened
                needsRestart = false
                watch(opened)
            }
            set(.open)
        } catch is CancellationError {
            if session == nil { showIdle() } else { phase = .open }
            updateActivity()
        } catch {
            set(.failed(store.failure(for: error)))
        }
        attempt = nil
    }

    private func events(_ id: Int, canCancel: Bool) -> StoreEvents {
        // The main queue keeps the order of the calls.
        StoreEvents(
            stage: { [weak self] stage in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.attemptID == id, self.isWorking else { return }
                        self.set(.working(stage, canCancel: canCancel))
                    }
                }
            },
            macAccess: { [weak self] text in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.macAccess = text } }
            },
            needsRestart: { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.needsRestart = true } }
            })
    }

    private func watch(_ watched: any StoreSession) {
        Task {
            let end = await watched.waitForEnd()
            guard session === watched else { return }
            session = nil
            needsRestart = false
            if let problem = end.macAccess { macAccess = problem }
            // While something else is going on, that decides what is shown.
            guard phase == .open else { return updateActivity() }
            if let failure = end.failure, closing == nil { set(.failed(failure)) } else { showIdle() }
            updateActivity()
        }
    }

    public func dismissMacAccess() { macAccess = nil }

    // MARK: - Closing

    /// For the button in the "Steam has updated itself" notice. Closes the store and opens it again.
    public func restart() {
        guard canActivate else { return }
        startClosing(.restart) { [weak self] outcome in
            guard let self else { return }
            if session == nil { showIdle() }
            if outcome == .proceed { activate(afterEndOf: session) }
        }
    }

    /// For quitting Dombay. A setup or opening that is going on is cancelled first. `done` is called once,
    /// when Dombay may quit; after this call the store cannot be opened any more.
    public func closeForQuitting(done: @escaping @MainActor () -> Void) {
        guard !isQuitting else { return }
        isQuitting = true
        closing?.cancel()   // a restart that was going on
        startClosing(.quit) { _ in done() }
    }

    private func startClosing(_ purpose: ClosingModel.Purpose,
                              then: @escaping @MainActor (ClosingModel.Outcome) -> Void) {
        let pending = attempt
        attemptID += 1
        pending?.cancel()
        closingID += 1
        let id = closingID
        let model = ClosingModel(
            store: store, purpose: purpose, timeout: closeTimeout, retryPause: closeRetryPause,
            currentMacAccess: { [weak self] in self?.macAccess }, beforeClosing: { await pending?.value },
            completion: { [weak self] outcome, problem in
                guard let self else { return }
                if closingID == id { closing = nil }
                if let problem { macAccess = problem }
                then(outcome)
            })
        closing = model
        model.start()
    }

    // MARK: - Staying awake

    private func set(_ new: Phase) {
        failedWhileLooking = false
        phase = new
        updateActivity()
    }

    /// While the store works or runs, macOS must not slow Dombay down in the background: it keeps removing
    /// links to the Mac's disks. The Mac may still go to sleep.
    private func updateActivity() {
        let needed = isWorking || session != nil
        if needed, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                             reason: "\(name) is running")
        } else if !needed, let running = activity {
            ProcessInfo.processInfo.endActivity(running)
            activity = nil
        }
    }
}
