@testable import DombayUI
import Foundation
import Testing

@MainActor
struct ClosingTests {
    private final class Count { var value = 0 }

    /// Holds a piece of work until the test lets it go.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func open() {
            let list = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                isOpen = true
                defer { waiting = [] }
                return waiting
            }
            list.forEach { $0.resume() }
        }
        func wait() async {
            await withCheckedContinuation { next in
                let now = lock.withLock { () -> Bool in
                    if isOpen { return true }
                    waiting.append(next)
                    return false
                }
                if now { next.resume() }
            }
        }
    }

    private func home(_ store: FakeStore) -> (HomeModel, StoreModel) {
        let model = makeModel(store)
        return (HomeModel(stores: [model], logs: LogModel(folder: URL(fileURLWithPath: "/nonexistent"))), model)
    }

    @Test func quitsOnlyAfterClosingHasFinished() async {
        let store = FakeStore(isSetUp: true)
        store.closeResults = [.success(.stillRunning)]
        let (home, model) = home(store), done = Count()
        home.closeForQuitting { done.value += 1 }
        home.closeForQuitting { done.value += 1 }   // Quit chosen twice
        #expect(await eventually { home.quitting?.state == .asking(programs: []) })
        #expect(done.value == 0)
        #expect(!model.canActivate)
        store.closeResults = [.success(.finished)]
        #expect(await eventually { done.value == 1 })   // the question goes away by itself
        #expect(!store.calls.contains("forceQuit"))
        model.activate()
        #expect(!model.isWorking)   // nothing starts after closing
    }

    @Test func keepWaitingDoesNotAskAgainAndForcesNothing() async {
        let store = FakeStore(isSetUp: true)
        store.closeResults = [.success(.stillRunning)]
        let (home, _) = home(store), done = Count()
        home.closeForQuitting { done.value += 1 }
        #expect(await eventually { home.quitting?.state == .asking(programs: []) })
        home.quitting?.keepWaiting()
        store.closeResults = [.success(.programsStillRunning(["game.exe"]))]
        #expect(await eventually { home.quitting?.state == .waiting(programs: ["game.exe"]) })
        try? await Task.sleep(for: .milliseconds(80))
        #expect(home.quitting?.state == .waiting(programs: ["game.exe"]))
        #expect(done.value == 0)
        #expect(!store.calls.contains("forceQuit"))
        store.closeResults = [.success(.finished)]
        #expect(await eventually { done.value == 1 })
    }

    @Test func forceQuitOnlyWhenChosen() async {
        let store = FakeStore(isSetUp: true)
        store.closeResults = [.success(.programsStillRunning(["game.exe"]))]
        let (home, _) = home(store), done = Count()
        home.closeForQuitting { done.value += 1 }
        #expect(await eventually { home.quitting?.state == .asking(programs: ["game.exe"]) })
        home.quitting?.forceQuit()
        #expect(await eventually { done.value == 1 })
        #expect(store.calls.last == "forceQuit")
        #expect(store.calls.filter { $0 == "forceQuit" }.count == 1)
    }

    @Test func quitAnywayNeedsAFailedForceQuit() async {
        let store = FakeStore(isSetUp: true)
        store.closeResults = [.failure(FakeError(text: "Cannot check."))]
        store.forceWork = { throw FakeError(text: "Stuck.") }
        let (home, _) = home(store), done = Count()
        home.closeForQuitting { done.value += 1 }
        #expect(await eventually { home.quitting?.state == .failed(message: "Cannot check.", afterForcing: false) })
        home.quitting?.quitAnyway()
        #expect(done.value == 0)
        home.quitting?.forceQuit()
        #expect(await eventually { home.quitting?.state == .failed(message: "Stuck.", afterForcing: true) })
        #expect(done.value == 0)
        home.quitting?.quitAnyway()
        #expect(done.value == 1)
    }

    @Test func tryAgainAfterAFailedClose() async {
        let store = FakeStore(isSetUp: true)
        store.closeResults = [.failure(FakeError(text: "Cannot check.")), .success(.finished)]
        let (home, _) = home(store), done = Count()
        home.closeForQuitting { done.value += 1 }
        #expect(await eventually { home.quitting?.state == .failed(message: "Cannot check.", afterForcing: false) })
        home.quitting?.tryAgain()
        #expect(await eventually { done.value == 1 })
        #expect(store.calls == ["close", "close"])
    }

    @Test func quittingDuringSetupCancelsItFirst() async {
        let store = FakeStore()
        store.setUpWork = { _ in try await Task.sleep(for: .seconds(60)) }
        let (home, model) = home(store), done = Count()
        model.activate()
        #expect(await eventually { store.calls == ["setUp"] })
        home.closeForQuitting { done.value += 1 }
        #expect(await eventually { done.value == 1 })
        #expect(store.calls == ["setUp", "setUp ended", "close"])   // and no "open"
    }

    @Test func quittingWhileOpeningClosesWhatStillOpened() async {
        let store = FakeStore(isSetUp: true)
        let gate = Gate()
        store.openWork = { _ in
            await Task.detached { await gate.wait() }.value   // cannot be cancelled; ends when the test says so
            return FakeSession()
        }
        let (home, model) = home(store), done = Count()
        model.activate()
        #expect(await eventually { store.calls == ["open"] })
        home.closeForQuitting { done.value += 1 }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(store.calls == ["open"] && done.value == 0)   // still opening: nothing closed yet
        gate.open()
        #expect(await eventually { done.value == 1 })
        #expect(store.calls == ["open", "close"])
    }

    @Test func quittingDuringARestartTakesOver() async {
        let store = FakeStore(isSetUp: true)
        store.closeResults = [.success(.stillRunning)]
        let (home, model) = home(store), done = Count()
        model.activate()
        #expect(await eventually { model.phase == .open })
        model.restart()
        #expect(await eventually { model.closing?.state == .asking(programs: []) })
        home.closeForQuitting { done.value += 1 }
        #expect(home.quitting?.purpose == .quit)
        store.closeResults = [.success(.finished)]
        #expect(await eventually { done.value == 1 })
        #expect(store.calls.filter { $0 == "open" }.count == 1)
    }

    @Test func quittingWhileARestartIsForcingStillWorks() async {
        let store = FakeStore(isSetUp: true)
        store.closeResults = [.success(.stillRunning)]
        store.forceWork = { try? await Task.sleep(for: .milliseconds(100)) }
        let (home, model) = home(store), done = Count()
        model.restart()
        #expect(await eventually { model.closing?.state == .asking(programs: []) })
        model.closing?.forceQuit()
        home.closeForQuitting { done.value += 1 }
        #expect(await eventually { store.calls.contains("forceQuit") })
        try? await Task.sleep(for: .milliseconds(200))
        #expect(home.quitting?.purpose == .quit)   // the end of the restart did not remove it
        store.closeResults = [.success(.finished)]
        #expect(await eventually { done.value == 1 })
        #expect(!store.calls.contains("open"))
    }

    @Test func aMacAccessProblemWhileQuittingIsShownBeforeTheEnd() async {
        let store = FakeStore(isSetUp: true)
        store.closeMacAccess = "Link."
        let (home, _) = home(store), done = Count()
        home.closeForQuitting { done.value += 1 }
        #expect(await eventually { home.quitting?.state == .macAccess("Link.") })
        #expect(done.value == 0)
        home.quitting?.acknowledge()
        #expect(done.value == 1)
    }
}
