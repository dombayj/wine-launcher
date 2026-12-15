@testable import DombayUI
import Foundation
import Testing

@MainActor
struct StoreModelTests {
    @Test func firstClickSetsUpThenOpens() async {
        let store = FakeStore()
        let model = makeModel(store)
        #expect(model.phase == .ready(isSetUp: false))
        model.activate()
        #expect(model.isWorking)
        #expect(await eventually { model.phase == .open })
        #expect(store.calls == ["setUp", "open"])
    }

    @Test func laterClicksOnlyOpenAndKeepTheSession() async {
        let store = FakeStore(isSetUp: true)
        let session = FakeSession()
        store.openWork = { _ in session }
        let model = makeModel(store)
        #expect(model.phase == .ready(isSetUp: true))
        model.activate()
        #expect(await eventually { model.phase == .open })
        model.activate()   // brings the window to the front
        #expect(await eventually { model.phase == .open && store.calls.count == 2 })
        #expect(store.calls == ["open", "open"])
        session.end()
        #expect(await eventually { model.phase == .ready(isSetUp: true) })
    }

    @Test func clicksWhileWorkingAreIgnored() async {
        let store = FakeStore()
        store.setUpWork = { _ in try await Task.sleep(for: .milliseconds(100)) }
        let model = makeModel(store)
        model.activate()
        model.activate()
        #expect(!model.canActivate)
        #expect(await eventually { model.phase == .open })
        #expect(store.calls == ["setUp", "open"])
    }

    @Test func stagesAreShownAndSetupCanBeCancelled() async {
        let store = FakeStore()
        store.setUpWork = { events in
            events.stage(StoreStage("One"))
            events.stage(StoreStage("Two"))
            try await Task.sleep(for: .seconds(60))
        }
        let model = makeModel(store)
        model.activate()
        #expect(await eventually { model.phase == .working(StoreStage("Two"), canCancel: true) })
        model.cancelSetup()
        guard case .working(let stage, canCancel: false) = model.phase else { Issue.record("not cancelling"); return }
        #expect(stage.title == "Cancelling…")
        #expect(await eventually { model.phase == .ready(isSetUp: false) })
        #expect(store.calls == ["setUp", "setUp ended"])
    }

    @Test func aSetupThatFinishesAlthoughCancelledIsNotOpened() async {
        let store = FakeStore()
        store.setUpWork = { _ in await Task.detached { try? await Task.sleep(for: .milliseconds(100)) }.value }
        let model = makeModel(store)
        model.activate()
        #expect(await eventually { store.calls == ["setUp"] })
        model.cancelSetup()
        #expect(await eventually { model.phase == .ready(isSetUp: true) })
        #expect(store.calls == ["setUp"])
    }

    @Test func openingCannotBeCancelled() async {
        let store = FakeStore(isSetUp: true)
        store.openWork = { events in
            events.stage(StoreStage("Repairing Steam…"))
            try await Task.sleep(for: .milliseconds(100))
            return FakeSession()
        }
        let model = makeModel(store)
        model.activate()
        #expect(await eventually { model.phase == .working(StoreStage("Repairing Steam…"), canCancel: false) })
        model.cancelSetup()
        #expect(await eventually { model.phase == .open })
    }

    @Test func failureIsShownAndTryAgainWorks() async {
        let store = FakeStore()
        store.setUpWork = { _ in throw FakeError(text: "No internet.") }
        let model = makeModel(store)
        model.activate()
        #expect(await eventually { model.phase == .failed(StoreFailure(title: "Failed", message: "No internet.")) })
        model.refresh()   // coming back to the app does not hide it
        #expect(model.phase == .failed(StoreFailure(title: "Failed", message: "No internet.")))
        store.setUpWork = { _ in }
        model.tryAgain()
        #expect(await eventually { model.phase == .open })
    }

    @Test func missingWineIsSeenAtOnceAndTryAgainOnlyLooks() {
        let store = FakeStore()
        store.lookError = FakeError(text: "No Wine.")
        let model = makeModel(store)
        #expect(model.phase == .failed(StoreFailure(title: "Failed", message: "No Wine.")))
        store.lookError = nil
        model.tryAgain()
        #expect(model.phase == .ready(isSetUp: false))
        #expect(store.calls.isEmpty)
    }

    @Test func aSessionThatEndsBadlyIsAFailure() async {
        let store = FakeStore(isSetUp: true)
        let session = FakeSession()
        store.openWork = { _ in session }
        let model = makeModel(store)
        model.activate()
        #expect(await eventually { model.phase == .open })
        let failure = StoreFailure(title: "Closed", message: "Too soon.")
        session.end(StoreSessionEnd(failure: failure, macAccess: "Link."))
        #expect(await eventually { model.phase == .failed(failure) })
        #expect(model.macAccess == "Link.")
        model.dismissMacAccess()
        #expect(model.macAccess == nil)
    }

    @Test func macAccessIsShownAtOnce() async {
        let store = FakeStore(isSetUp: true)
        let model = makeModel(store)
        model.activate()
        #expect(await eventually { model.phase == .open })
        store.events?.macAccess("Link.")
        #expect(await eventually { model.macAccess == "Link." })
        #expect(model.phase == .open)
    }

    @Test func restartClosesWaitsForTheOldSessionAndOpensANewOne() async {
        let store = FakeStore(isSetUp: true)
        let first = FakeSession()
        store.openWork = { _ in first }
        let model = makeModel(store)
        model.activate()
        #expect(await eventually { model.phase == .open })
        store.events?.needsRestart()
        #expect(await eventually { model.needsRestart })

        store.openWork = { _ in FakeSession() }
        model.restart()
        #expect(await eventually { store.calls == ["open", "close"] && model.isWorking })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(store.calls == ["open", "close"])   // the old session has not ended
        first.end()
        #expect(await eventually { model.phase == .open })
        #expect(store.calls == ["open", "close", "open"])
        #expect(!model.needsRestart)
    }

    @Test func aRestartCanBeGivenUp() async {
        let store = FakeStore(isSetUp: true)
        store.closeResults = [.success(.programsStillRunning(["game.exe"]))]
        let model = makeModel(store)
        model.activate()
        #expect(await eventually { model.phase == .open })
        model.restart()
        #expect(await eventually { model.closing?.state == .asking(programs: ["game.exe"]) })
        model.closing?.cancel()
        #expect(model.closing == nil)
        #expect(model.phase == .open)
        #expect(!store.calls.contains("forceQuit"))
    }
}
