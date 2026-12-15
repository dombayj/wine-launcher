import Foundation
import Testing
@testable import DombayCore

final class Count: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}

@Suite(.serialized) struct SteamSafetyTests {
    // MARK: Overlapping operations

    @Test func twoSetUpsAtOnceRunOneAfterTheOther() async throws {
        let env = try SteamEnv()
        try env.flag("downloads-webhelper")
        let a = env.store(), b = env.store()   // two objects, one bottle
        async let first: Void = { _ = try await a.setUp() }()
        async let second: Void = { _ = try await b.setUp() }()
        var errors: [SteamError] = []
        do { try await first } catch let e as SteamError { errors.append(e) }
        do { try await second } catch let e as SteamError { errors.append(e) }
        #expect(errors == [.alreadySetUp])          // the second one saw the finished setup
        #expect(env.started(["wineboot", "--init"]) == 1)
        #expect(try a.isSetUp())
    }

    @Test func twoOpensFromTwoObjectsShareOneSession() async throws {
        let env = try SteamEnv()
        _ = try env.readySteam()
        let a = env.store(), b = env.store()
        async let s1 = a.open()
        async let s2 = b.open()
        let (x, y) = try await (s1, s2)
        #expect(x === y)
        #expect(await env.box.wait { env.has("front") || env.started([env.steamExe]) >= 2 })
        await env.endSteam()
        _ = await x.result()
    }

    @Test func aSetUpAndAnOpenAtOnceNeverSeeAHalfDoneBottle() async throws {
        let env = try SteamEnv()
        try env.flag("downloads-webhelper")
        let a = env.store(), b = env.store()
        async let setup: Void = { _ = try await a.setUp() }()
        async let opened = Task { try await b.open() }.result
        try await setup
        if case .success(let session) = await opened {
            // Opened only after the setup was complete: the mark is gone and the fix is in place.
            #expect(try b.isSetUp())
            #expect(env.read(try env.bottle(), "steamwebhelper.exe") == env.padded(4000))
            await env.endSteam()
            _ = await session.result()
        } else if case .failure(let error) = await opened {
            #expect(error as? SteamError == .notSetUp)   // it came first
        }
        #expect(env.running().isEmpty || env.running() == ["steam.exe"])
    }

    @Test func closeWhileSetUpWaitsForTheInstallerCancelsItAndLeavesNothing() async throws {
        let env = try SteamEnv()
        try env.flag("installer-hangs")
        let store = env.store()
        let setup = Task { try await store.setUp() }
        #expect(await env.box.wait { env.started(["C:\\SteamSetup.exe"]) == 1 })
        let result = try await store.close(timeout: .seconds(10))     // no deadlock
        await #expect(throws: CancellationError.self) { try await setup.value }
        #expect(result == .nothingWasRunning)
        #expect(try env.bottles.list().isEmpty)                       // the unfinished bottle is gone
        try await Task.sleep(for: .milliseconds(800))
        #expect(try env.bottles.list().isEmpty && env.running().isEmpty)   // and nothing comes back later
    }

    @Test func forceQuitWhileSetUpDoesTheSame() async throws {
        let env = try SteamEnv()
        try env.flag("installer-hangs")
        let store = env.store()
        let setup = Task { try await store.setUp() }
        #expect(await env.box.wait { env.started(["C:\\SteamSetup.exe"]) == 1 })
        _ = try await store.forceQuit()
        await #expect(throws: CancellationError.self) { try await setup.value }
        #expect(try env.bottles.list().isEmpty)
    }

    @Test func closeWhileOpenIsInItsFirstStartStopsItAndStartsNothingLater() async throws {
        let env = try SteamEnv()
        _ = try env.installedSteam()
        let store = env.store()
        let opening = Task { try await store.open() }   // Steam runs, but never downloads the helper
        #expect(await env.box.wait { env.started([env.steamExe]) == 1 })
        let result = try await store.close(timeout: .seconds(10))
        await #expect(throws: CancellationError.self) { try await opening.value }
        #expect(result == .nothingWasRunning || result == .closed(remainingProgramsStopped: false)
                || result == .closed(remainingProgramsStopped: true))
        #expect(env.running().isEmpty)
        let starts = env.started([env.steamExe])
        try await Task.sleep(for: .milliseconds(800))
        #expect(env.started([env.steamExe]) == starts && env.running().isEmpty)
    }

    /// A start that was already waiting for its turn when the close came never starts anything.
    @Test func aStartQueuedBeforeACloseIsCancelled() async throws {
        let env = try SteamEnv()
        _ = try env.installedSteam()
        let store = env.store()
        let first = Task { try await store.open() }    // holds the turn: its Steam never downloads the helper
        #expect(await env.box.wait { env.started([env.steamExe]) == 1 })
        let queued = Task { try await store.open() }
        try await Task.sleep(for: .milliseconds(500))  // let it get in the queue
        _ = try await store.close(timeout: .seconds(10))
        await #expect(throws: CancellationError.self) { try await first.value }
        await #expect(throws: CancellationError.self) { try await queued.value }
        try await Task.sleep(for: .milliseconds(800))
        #expect(env.started([env.steamExe]) == 1)
        #expect(env.running().isEmpty)
    }

    /// A start asked for during a close runs after it (or just before it). Nothing gets lost: the
    /// Steam it opens can be closed again.
    @Test func aStartDuringACloseLeavesASteamThatCanBeClosed() async throws {
        let env = try SteamEnv()
        _ = try env.readySteam()
        let store = env.store()
        let session = try await store.open()
        #expect(await env.box.wait { env.running() == ["steam.exe"] })
        async let closing = store.close(timeout: .seconds(20))
        let reopened = Task { try await store.open() }
        _ = try await closing
        let second = await reopened.result
        // Closed before waiting for the sessions: they last as long as a Steam runs in the bottle.
        let again = try await store.close(timeout: .seconds(20))
        #expect(again == .nothingWasRunning || again == .closed(remainingProgramsStopped: false))
        #expect(env.running().isEmpty)
        _ = await session.result()
        if case .success(let other) = second { _ = await other.result() }
    }

    /// Opening an open Steam starts `steam.exe` again in the background. One that is slow must not
    /// become a new Steam after the close has answered.
    @Test func closeWaitsForASlowSecondStart() async throws {
        let env = try SteamEnv()
        _ = try env.readySteam()
        let store = env.store()
        let session = try await store.open()
        #expect(await env.box.wait { env.running() == ["steam.exe"] })
        try env.flag("slow-start")
        _ = try await store.open()
        let result = try await store.close(timeout: .seconds(20))
        #expect(result == .closed(remainingProgramsStopped: false))
        #expect(!session.startsPending)
        try await Task.sleep(for: .seconds(5))
        #expect(env.running().isEmpty)
        env.killAll()   // so that a failure does not wait for the fake's own end
        _ = await session.result()
    }

    @Test func forceQuitAlsoEndsASlowSecondStart() async throws {
        let env = try SteamEnv()
        _ = try env.readySteam()
        let store = env.store()
        let session = try await store.open()
        #expect(await env.box.wait { env.running() == ["steam.exe"] })
        try env.flag("slow-start")
        _ = try await store.open()
        try await store.forceQuit()
        #expect(!session.startsPending)
        try await Task.sleep(for: .seconds(5))
        #expect(env.running().isEmpty)
        env.killAll()
        _ = await session.result()
    }

    // MARK: Cancelling at each step

    @Test func cancellingTheDownloadIsACancellationAndCreatesNothing() async throws {
        let env = try SteamEnv()
        let inside = Flag()
        let store = env.store(downloader: { _ in
            inside.set()
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        })
        let task = Task { try await store.setUp() }
        #expect(await env.box.wait { inside.isSet })
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try env.bottles.list().isEmpty && env.calls().isEmpty)
    }

    @Test func aDownloadThatFailsBecauseOfCancellationIsStillACancellation() async throws {
        let env = try SteamEnv()
        let store = env.store(downloader: { _ in throw URLError(.cancelled) })
        await #expect(throws: CancellationError.self) { try await store.setUp() }
    }

    @Test func cancellingWhileThePrepareRunsRemovesTheBottle() async throws {
        let env = try SteamEnv()
        try env.flag("wineboot-hangs")
        let store = env.store()
        let task = Task { try await store.setUp() }
        #expect(await env.box.wait { env.started(["wineboot", "--init"]) == 1 })
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try env.bottles.list().isEmpty)
        #expect(env.running().isEmpty)
    }

    @Test func cancellingDuringTheFirstStartStopsSteamAndRemovesTheBottle() async throws {
        let env = try SteamEnv()   // Steam runs but never finishes its update
        let store = env.store()
        let task = Task { try await store.setUp() }
        #expect(await env.box.wait { env.started([env.steamExe]) == 1 })
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try env.bottles.list().isEmpty)
        #expect(env.running().isEmpty)
        try await Task.sleep(for: .milliseconds(600))
        #expect(env.started([env.steamExe]) == 1)
        #expect(try env.bottles.list().isEmpty)   // nothing reappears
    }

    // MARK: Two copies of Dombay

    @Test func aSecondCopyOfDombayIsRefusedByTheLockFile() async throws {
        let env = try SteamEnv()
        _ = try env.readySteam()
        let other = Darwin.open(env.box.root.appendingPathComponent(".dombay.lock").path, O_RDWR | O_CREAT, 0o600)
        #expect(other >= 0 && flock(other, LOCK_EX | LOCK_NB) == 0)   // "the other Dombay"
        defer { close(other) }
        let store = env.store()
        await #expect(throws: SteamError.anotherDombayRunning) { try await store.setUp() }
        await #expect(throws: SteamError.anotherDombayRunning) { try await store.open() }
        await #expect(throws: SteamError.anotherDombayRunning) { try await store.close(timeout: .seconds(1)) }
        await #expect(throws: SteamError.anotherDombayRunning) { try await store.forceQuit() }
        #expect(env.calls().isEmpty)
    }

    @Test func theLockFileIsNotInheritedByWinePrograms() async throws {
        let env = try SteamEnv()
        _ = try env.readySteam()
        let store = env.store()
        _ = try await store.close(timeout: .seconds(1))
        let fd = try #require(SteamGate.instanceLockDescriptor(for: env.bottles))
        #expect(fcntl(fd, F_GETFD) & FD_CLOEXEC != 0)
    }

    // MARK: Interrupted setups, saves

    private func markedBottle(_ env: SteamEnv) throws -> Bottle {
        let b = try env.bottle()
        try Data().write(to: b.url.appendingPathComponent(SteamPaths.unfinishedMarker))
        return b
    }

    @Test func anInterruptedSetUpIsNotSetUpAndIsReplacedByTheNextOne() async throws {
        let env = try SteamEnv()
        try env.flag("steam-exits-now")        // the first start fails after steam.exe was installed
        env.makeTrashFail()                    // and the clean-up fails too, so the bottle stays
        await #expect(throws: SteamError.self) { try await env.store().setUp() }
        let left = try #require(try env.bottles.list().first)
        #expect(SteamPaths.isMarkedUnfinished(left))
        #expect(env.box.exists(left.url.appendingPathComponent("drive_c/Program Files (x86)/Steam/steam.exe")))
        #expect(try env.store().isSetUp() == false)
        await #expect(throws: SteamError.notSetUp) { try await env.store().open() }
        // The next setup replaces it.
        env.unflag("steam-exits-now")
        try env.flag("downloads-webhelper")
        env.makeTrashWork()
        let result = try await env.store().setUp()
        #expect(!SteamPaths.isMarkedUnfinished(result.bottle))
        #expect(try env.store().isSetUp())
    }

    @Test func theMarkIsRemovedOnlyAtTheVeryEnd() async throws {
        let env = try SteamEnv()
        try env.flag("downloads-webhelper")
        let seenMarked = Flag()
        let bottle = env.box.root.appendingPathComponent("Bottles/Steam")
        let store = env.store(hook: { step in
            if step == .helperPlaced, SteamPaths.isMarkedUnfinished(Bottle(name: "Steam", url: bottle)) { seenMarked.set() }
        })
        let result = try await store.setUp()
        #expect(seenMarked.isSet)   // still marked after the last file step of the fix
        #expect(!SteamPaths.isMarkedUnfinished(result.bottle))
    }

    @Test func savesInTheUserFoldersStopASetUpFromReplacingTheBottle() async throws {
        for relative in ["Documents/My Games/Binding of Isaac/save1.dat", "Saved Games/x/y.sav", "AppData/Roaming/Isaac/o.dat"] {
            let env = try SteamEnv()
            let b = try markedBottle(env)
            let file = b.url.appendingPathComponent("drive_c/users/tester/" + relative)
            try env.box.dir(file.deletingLastPathComponent())
            try Data("save".utf8).write(to: file)
            await #expect(throws: SteamError.bottleHasData("Steam")) { try await env.store().setUp() }
            #expect(env.box.exists(file) && env.trashedNames.isEmpty)
        }
    }

    @Test func whatWineAndSteamMakeThemselvesIsNotTakenForSaves() async throws {
        let env = try SteamEnv()
        let b = try markedBottle(env)
        let own = b.url.appendingPathComponent("drive_c/users/tester/AppData/Local/Steam/htmlcache")
        try env.box.dir(own)
        try Data("cache".utf8).write(to: own.appendingPathComponent("data_1"))
        try env.box.dir(b.url.appendingPathComponent("drive_c/users/tester/Documents/Empty folder"))
        try env.flag("downloads-webhelper")
        _ = try await env.store().setUp()
        #expect(env.trashedNames == ["Steam"])
    }

    @Test func aFolderThatCannotBeReadCountsAsHoldingData() async throws {
        let env = try SteamEnv()
        let b = try markedBottle(env)
        let docs = b.url.appendingPathComponent("drive_c/users/tester/Documents")
        try env.box.dir(docs)
        chmod(docs.path, 0o000)
        defer { chmod(docs.path, 0o755) }
        await #expect(throws: SteamError.bottleHasData("Steam")) { try await env.store().setUp() }
        #expect(env.trashedNames.isEmpty)
    }

    @Test func steamInAnotherFolderGivesOneMessageEverywhere() async throws {
        let env = try SteamEnv()
        try env.flag("installer-other-folder")
        let expected = SteamError.steamNotFound(expected: env.steamExe)
        await #expect(throws: expected) { try await env.store().setUp() }
        // A leftover bottle without the mark that holds a Steam in another folder: the same message.
        let env2 = try SteamEnv()
        let b = try env2.bottle()
        try env2.box.dir(b.url.appendingPathComponent("drive_c/Games/Steam"))
        try Data("x".utf8).write(to: b.url.appendingPathComponent("drive_c/Games/Steam/steam.exe"))
        await #expect(throws: SteamError.steamNotFound(expected: env2.steamExe)) { try await env2.store().setUp() }
        #expect(env2.trashedNames.isEmpty)
    }

    // MARK: Drive links

    @Test func linksMadeDuringTheFirstStartAreRemovedAndTheProofThatTheyWereMade() async throws {
        let env = try SteamEnv()
        try env.flag("downloads-webhelper")
        try env.flag("links-drive")
        let result = try await env.store().setUp()
        #expect(env.has("link-made"))
        #expect(!env.box.isLink(result.bottle.url.appendingPathComponent("dosdevices/d:")))
    }

    @Test func aLinkThatCannotBeRemovedDuringSetUpFailsTheSetUpAndIsPassedOn() async throws {
        let env = try SteamEnv()
        try env.flag("downloads-webhelper")
        try env.flag("locks-drive")
        let problems = Problems()
        await #expect(throws: (any Error).self) { try await env.store().setUp(onDriveLinkProblem: { problems.add($0) }) }
        #expect(!problems.all.isEmpty)
    }

    // MARK: Steam's first update

    @Test func aWindowHelperThatSteamEmptiedIsLeftForSteamToRepairWhenOpening() async throws {
        let env = try SteamEnv()
        let b = try env.installedSteam(webhelper: Data(), real: env.original)
        let steps = Steps()
        let session = try await env.store().open { steps.add($0) }
        #expect(steps.all.isEmpty)
        #expect(env.read(b, "steamwebhelper_real.exe") == env.original)
        await env.endSteam()
        _ = await session.result()
    }

    @Test func anUpdateWhileSteamRunsIsReportedOnceAndNothingIsChanged() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        let told = Count()
        let session = try await env.store().open(onFixOutdated: { told.add() })
        #expect(await env.box.wait { env.running() == ["steam.exe"] })
        let target = env.webHelperFolder(b).appendingPathComponent("steamwebhelper.exe")
        try env.newOriginal.write(to: target)    // "Steam" replaces the file
        #expect(await env.box.wait { told.value == 1 })
        try env.original.write(to: target)       // and again: no second notice
        try await Task.sleep(for: .milliseconds(800))
        #expect(told.value == 1)
        #expect(env.read(b, "steamwebhelper.exe") == env.original)   // untouched by us
        await env.endSteam()
        _ = await session.result()
    }

    @Test func logFilesDoNotKeepTheFirstUpdateFromEnding() async throws {
        let env = try SteamEnv()
        let b = try env.installedSteam()
        try env.flag("downloads-webhelper")
        let writer = Task {
            // debug.log keeps changing the whole time.
            while !Task.isCancelled {
                try? Data("line".utf8).write(to: env.webHelperFolder(b).appendingPathComponent("debug.log"))
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        defer { writer.cancel() }
        let session = try await env.store().open()
        #expect(env.read(b, "steamwebhelper.exe") == env.padded(4000))
        await env.endSteam()
        _ = await session.result()
    }

    // MARK: Sessions

    @Test func aFirstSteamThatRestartsQuicklyWithExitStatusZeroIsNotAFailedStart() async throws {
        let env = try SteamEnv()
        _ = try env.readySteam()
        try env.flag("restart-overlap")
        let session = try await env.store().open()
        #expect(await env.box.wait { env.has("restarted") })
        // The user closes Steam only after the session has looked whether the restarted one is there.
        _ = await env.box.wait { env.calls(includingTasklist: true).contains { $0.first == "tasklist" } }
        try await Task.sleep(for: .milliseconds(500))
        await env.endSteam()
        let result = await session.result()
        #expect(result.exitStatus == 0 && !result.endedQuickly)
    }

    @Test func aSteamThatFailsAtOnceIsAFailedStartWithItsStatus() async throws {
        let env = try SteamEnv()
        _ = try env.readySteam()
        try env.flag("steam-fails")
        let result = await (try await env.store().open()).result()
        #expect(result.endedQuickly && result.exitStatus == 3)
    }

    @Test func anErrorOfWinesWaitingDoesNotEndTheProtection() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        let session = try await env.store().open()
        #expect(await env.box.wait { env.running() == ["steam.exe"] })
        try "2".write(to: try env.flagURL("w-fails"), atomically: true, encoding: .utf8)   // the next two waits fail
        await env.endSteam()
        // While Wine's wait fails and is tried again, a link that appears is still removed.
        #expect(await env.box.wait { env.box.text(env.state().appendingPathComponent("w-fails")).hasPrefix("1") })
        try env.box.link(b.url.appendingPathComponent("dosdevices/d:"), to: "/")
        #expect(await env.box.wait { !env.box.isLink(b.url.appendingPathComponent("dosdevices/d:")) })
        let result = await session.result()
        #expect(session.isFinished && result.problem != nil)
        #expect(env.running().isEmpty)
    }

    @Test func theRealDownloaderReportsAnythingButHTTPAsAFailure() async throws {
        // A file URL goes through the real code and never touches the network.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dombay-\(UUID().uuidString).exe")
        try Data("MZ".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        await #expect {
            try await SteamStore.urlSessionDownloader(file)
        } throws: { error in
            if case SteamError.downloadFailed = error { return true } else { return false }
        }
    }
}
