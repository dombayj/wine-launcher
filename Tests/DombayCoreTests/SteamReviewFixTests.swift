import Foundation
import Testing
@testable import DombayCore

/// Tests for the problems found in the second review of the Steam code. Each one is written to fail
/// without its fix.
private func serverKills(_ env: SteamEnv) -> [[String]] { env.calls().filter { $0.first == "SERVER" } }

private func driveLink(_ b: Bottle) -> URL { b.url.appendingPathComponent("dosdevices/d:") }

/// 1. Nothing is stopped in a bottle that setup did not make.
@Suite(.serialized) struct SteamExistingBottleTests {
    private func expectLeftRunning(_ error: Error) {
        guard let steamError = error as? SteamError, case .programsLeftRunning = steamError else {
            Issue.record("expected programsLeftRunning, got \(error)")
            return
        }
    }

    @Test func aFirstStartThatFailsLeavesAGameAndTheStartedSteamRunningAndKeepsTheDrivesSafe() async throws {
        let env = try SteamEnv()
        let b = try env.installedSteam()   // Steam never downloads its helper
        try await env.startFake("game.sh", in: b)
        var t = env.timings
        t.noProgressLimit = .seconds(1)
        let store = env.store(timings: t)
        do {
            _ = try await store.open()
            Issue.record("open should have failed")
        } catch { expectLeftRunning(error) }
        #expect(env.running().contains("game.exe"))
        #expect(env.running().contains("steam.exe"))   // cancelling would have killed the Steam it started
        #expect(serverKills(env).isEmpty)
        // A session protects the drives for as long as they run.
        try env.box.link(driveLink(b), to: "/")
        #expect(await env.box.wait { !env.box.isLink(driveLink(b)) })
        // The screen can ask: close ends Steam politely and names the game; Force Quit stops it.
        let result = try await store.close(timeout: .seconds(10))
        #expect(result == .programsStillRunning(["game.exe"]))
        #expect(env.running() == ["game.exe"])
        #expect(serverKills(env).isEmpty)
        try env.box.link(driveLink(b), to: "/")
        #expect(await env.box.wait { !env.box.isLink(driveLink(b)) })
        _ = try await store.forceQuit()
        #expect(env.running().isEmpty)
    }

    @Test func aFirstStartThatEndsWithAGameStillRunningLeavesIt() async throws {
        let env = try SteamEnv()
        let b = try env.installedSteam()
        try env.flag("downloads-webhelper")
        try await env.startFake("game.sh", in: b)
        let store = env.store()
        do {
            _ = try await store.open()
            Issue.record("open should have failed")
        } catch { expectLeftRunning(error) }
        #expect(env.running() == ["game.exe"])   // Steam closed itself, the game was not touched
        #expect(serverKills(env).isEmpty)
        _ = try await store.forceQuit()
        #expect(env.running().isEmpty)
    }

    @Test func aSteamThatWillNotCloseAtTheEndOfTheFirstUpdateIsNotStopped() async throws {
        let env = try SteamEnv()
        _ = try env.installedSteam()
        try env.flag("downloads-webhelper")
        try env.flag("ignore-shutdown")
        var t = env.timings
        t.setupCloseWait = .seconds(2)
        let store = env.store(timings: t)
        do {
            _ = try await store.open()
            Issue.record("open should have failed")
        } catch { expectLeftRunning(error) }
        #expect(env.running() == ["steam.exe"])
        #expect(serverKills(env).isEmpty)
        _ = try await store.forceQuit()
        #expect(env.running().isEmpty)
    }

    @Test func aCloseDuringTheFirstStartAsksSteamPolitelyAndLeavesTheGameForTheUserToDecide() async throws {
        let env = try SteamEnv()
        let b = try env.installedSteam()
        try await env.startFake("game.sh", in: b)
        let store = env.store()
        let opening = Task { try await store.open() }
        #expect(await env.box.wait { env.started([env.steamExe]) == 1 })
        let result = try await store.close(timeout: .seconds(10))
        await #expect(throws: CancellationError.self) { try await opening.value }
        #expect(result == .programsStillRunning(["game.exe"]))
        #expect(env.running() == ["game.exe"])
        #expect(serverKills(env).isEmpty)
        // The drives of what is left are still watched.
        try env.box.link(driveLink(b), to: "/")
        #expect(await env.box.wait { !env.box.isLink(driveLink(b)) })
        _ = try await store.forceQuit()
        #expect(env.running().isEmpty)
    }

    @Test func aCloseDuringTheFirstStartThatCannotEndSteamReturnsStillRunningAndForceQuitStopsAll() async throws {
        let env = try SteamEnv()
        _ = try env.installedSteam()
        try env.flag("ignore-shutdown")
        let store = env.store()
        let opening = Task { try await store.open() }
        #expect(await env.box.wait { env.started([env.steamExe]) == 1 })
        let result = try await store.close(timeout: .seconds(2))
        await #expect(throws: CancellationError.self) { try await opening.value }
        #expect(result == .stillRunning)
        #expect(env.running() == ["steam.exe"])
        #expect(serverKills(env).isEmpty)
        _ = try await store.forceQuit()
        #expect(env.running().isEmpty)
    }

    @Test func aSetUpStillStopsItsOwnBottleWhenTheFirstStartFails() async throws {
        let env = try SteamEnv()   // Steam never downloads: the update never finishes
        var t = env.timings
        t.noProgressLimit = .seconds(1)
        await #expect(throws: SteamError.updateTookTooLong) { try await env.store(timings: t).setUp() }
        #expect(env.running().isEmpty)
        #expect(!serverKills(env).isEmpty)
        #expect(try env.bottles.list().isEmpty)
    }
}

/// 2. A broken Steam file is never taken for Steam's original.
@Suite struct SteamBrokenOriginalTests {
    @Test func theCheckForACompleteProgram() {
        let good = [UInt8](SteamEnv.program(size: 600, fill: 7))
        #expect(SteamWebHelperFix.isValidProgram(good))
        #expect(!SteamWebHelperFix.isValidProgram([]))
        #expect(!SteamWebHelperFix.isValidProgram([UInt8](repeating: 0, count: 600)))
        #expect(!SteamWebHelperFix.isValidProgram(Array(good[0..<63])))
        #expect(!SteamWebHelperFix.isValidProgram(Array(good[0..<0x60])))      // cut inside the headers
        #expect(!SteamWebHelperFix.isValidProgram(Array(good[0..<599])))       // one byte of section data missing
        var noMZ = good; noMZ[1] = 0x00
        #expect(!SteamWebHelperFix.isValidProgram(noMZ))
        var noPE = good; noPE[0x41] = 0x00
        #expect(!SteamWebHelperFix.isValidProgram(noPE))
        var farHeader = good; farHeader[0x3C] = 0xFF; farHeader[0x3D] = 0xFF; farHeader[0x3E] = 0xFF; farHeader[0x3F] = 0xFF
        #expect(!SteamWebHelperFix.isValidProgram(farHeader))                  // header offset beyond the file
        var noSections = good; noSections[0x46] = 0
        #expect(!SteamWebHelperFix.isValidProgram(noSections))
        var manySections = good; manySections[0x46] = 0xFF; manySections[0x47] = 0xFF
        #expect(!SteamWebHelperFix.isValidProgram(manySections))               // table beyond the file
        var hugeData = good
        for i in 0..<4 { hugeData[0x58 + 16 + i] = 0xFF }                      // raw size 4 GiB - 1
        #expect(!SteamWebHelperFix.isValidProgram(hugeData))
        var hugePointer = good
        for i in 0..<4 { hugePointer[0x58 + 20 + i] = 0xFF }
        #expect(!SteamWebHelperFix.isValidProgram(hugePointer))
    }

    @Test func aZeroFilledOrTruncatedNewFileNeverReplacesAGoodOriginal() throws {
        let cut = SteamEnv.program(size: 5000, fill: 0x4E).prefix(4900)
        for (name, bad) in [("zeros", Data(repeating: 0, count: 5000)), ("partial", Data(repeating: 0x4E, count: 900)),
                            ("cut", Data(cut))] {
            let env = try SteamEnv()
            let b = try env.installedSteam(webhelper: bad, real: env.original)
            let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
            #expect(try fix.plan() == .leaveToSteam, "\(name)")
            try fix.perform(try fix.plan())
            #expect(env.read(b, "steamwebhelper_real.exe") == env.original, "\(name)")
            #expect(env.read(b, "steamwebhelper.exe") == bad, "\(name)")   // left for Steam to repair
        }
    }

    @Test func aBrokenNewFileWithNoGoodOriginalIsRefusedAndNothingChanges() throws {
        for bad in [Data(repeating: 0, count: 5000), Data(SteamEnv.program(size: 5000, fill: 1).prefix(4000))] {
            let env = try SteamEnv()
            let b = try env.installedSteam(webhelper: bad)
            let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
            #expect(throws: SteamError.self) { try fix.plan() }
            #expect(env.read(b, "steamwebhelper.exe") == bad)
            #expect(env.read(b, "steamwebhelper_real.exe") == nil)
        }
    }

    @Test func aBrokenNewFileIsNotKeptWhileAGoodBackupIsTheOnlyOriginal() throws {
        let env = try SteamEnv()
        let b = try env.installedSteam(webhelper: Data(repeating: 0, count: 5000))
        try env.original.write(to: env.webHelperFolder(b).appendingPathComponent("steamwebhelper_real.exe.dombay-old"))
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        #expect(try fix.plan() == .leaveToSteam)
        try fix.perform(.leaveToSteam)
        #expect(env.read(b, "steamwebhelper_real.exe.dombay-old") == env.original)
    }

    @Test func aDamagedRealFileIsReplacedByAGoodBackupAndNeverTheOtherWayRound() throws {
        let env = try SteamEnv()
        let b = try env.installedSteam(webhelper: env.padded(4000), real: Data(repeating: 0, count: 4000))
        try env.original.write(to: env.webHelperFolder(b).appendingPathComponent("steamwebhelper_real.exe.dombay-old"))
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        #expect(try fix.plan() == .restoreBackup(size: 4000))
        try fix.perform(try fix.plan())
        #expect(env.read(b, "steamwebhelper_real.exe") == env.original)
        // Without any good copy a damaged one is reported, not used.
        let env2 = try SteamEnv()
        let b2 = try env2.installedSteam(webhelper: env2.padded(4000), real: Data(repeating: 0, count: 4000))
        let fix2 = SteamWebHelperFix(bottle: b2, helper: env2.helperData, afterStep: nil)
        #expect(throws: SteamError.self) { try fix2.plan() }
    }

    @Test func aPartlyDownloadedFileDoesNotCountAsTheDownloadedFile() throws {
        let env = try SteamEnv()
        let b = try env.installedSteam(webhelper: Data(SteamEnv.program(size: 4000, fill: 9).prefix(1000)))
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        #expect(!fix.downloadedFileExists())       // bigger than our helper, but not complete
        try env.original.write(to: env.webHelperFolder(b).appendingPathComponent("steamwebhelper.exe"))
        #expect(fix.downloadedFileExists())
    }

    @Test func thePreviousOriginalStaysUntilSteamHasRunWithTheNewOne() async throws {
        let env = try SteamEnv()
        let b = try env.installedSteam(webhelper: env.newOriginal, real: env.original)
        let session = try await env.store().open()
        #expect(env.read(b, "steamwebhelper_real.exe") == env.newOriginal)
        #expect(env.read(b, "steamwebhelper_real.exe.dombay-old") == env.original)
        try await Task.sleep(for: .milliseconds(1200))   // longer than `quickEnd`
        #expect(env.read(b, "steamwebhelper_real.exe.dombay-old") == env.original)   // Steam still runs
        await env.endSteam()
        let result = await session.result()
        #expect(result.exitStatus == 0 && !result.endedQuickly)
        #expect(env.read(b, "steamwebhelper_real.exe.dombay-old") == nil)   // it ran: the old one can go
        #expect(env.read(b, "steamwebhelper_real.exe") == env.newOriginal)
    }

    @Test func aSteamThatFailsAtOnceKeepsThePreviousOriginal() async throws {
        let env = try SteamEnv()
        let b = try env.installedSteam(webhelper: env.newOriginal, real: env.original)
        try env.flag("steam-fails")
        let result = await (try await env.store().open()).result()
        #expect(result.endedQuickly)
        #expect(env.read(b, "steamwebhelper_real.exe.dombay-old") == env.original)
    }

    @Test func aSecondUpdateBeforeSteamHasRunKeepsAGoodOriginalToo() throws {
        let env = try SteamEnv()
        let third = SteamEnv.program(size: 6000, fill: 0x33)
        let b = try env.installedSteam(webhelper: third, real: env.newOriginal)
        try env.original.write(to: env.webHelperFolder(b).appendingPathComponent("steamwebhelper_real.exe.dombay-old"))
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        try fix.perform(try fix.plan())
        #expect(env.read(b, "steamwebhelper_real.exe") == third)
        #expect(env.read(b, "steamwebhelper_real.exe.dombay-old") == env.newOriginal)
    }
}

/// 3. `tasklist` near the deadline.
@Suite(.serialized) struct SteamTasklistDeadlineTests {
    @Test func aSlowTasklistNearTheDeadlineStillGetsItsTimeAndTheAnswerIsStillRunning() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try env.flag("ignore-shutdown")
        try "1.5".write(to: try env.flagURL("tasklist-slow"), atomically: true, encoding: .utf8)
        try await env.startFake("steam.sh", in: b)
        var t = env.timings
        t.tasklistMinimum = .seconds(20)
        let result = try await env.store(timings: t).close(timeout: .milliseconds(500))
        #expect(result == .stillRunning)
        #expect(env.running() == ["steam.exe"])
        #expect(env.has("tasklist-done"))   // the reading near the deadline was allowed to finish, not cut after 1 s
    }

    @Test func aTasklistThatTimesOutAfterTheDeadlineIsTimeUpNotAFailureToCheck() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try env.flag("ignore-shutdown")
        try "3".write(to: try env.flagURL("tasklist-slow"), atomically: true, encoding: .utf8)
        try await env.startFake("steam.sh", in: b)
        var t = env.timings
        t.tasklistMinimum = .milliseconds(500)
        let result = try await env.store(timings: t).close(timeout: .milliseconds(300))
        #expect(result == .stillRunning)
        #expect(serverKills(env).isEmpty)
    }

    @Test func aTasklistThatTimesOutBeforeTheDeadlineIsStillAFailureToCheck() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try env.flag("ignore-shutdown")
        try "3".write(to: try env.flagURL("tasklist-slow"), atomically: true, encoding: .utf8)
        try await env.startFake("steam.sh", in: b)
        var t = env.timings
        t.tasklistMinimum = .milliseconds(500)
        t.commandTimeout = .milliseconds(500)
        await #expect(throws: SteamError.self) { try await env.store(timings: t).close(timeout: .seconds(30)) }
        #expect(serverKills(env).isEmpty)
    }

    @Test func setUpsPlannedStopHappensWhenTasklistTimesOutAtTheDeadline() async throws {
        let env = try SteamEnv()
        try env.flag("downloads-webhelper")
        try env.flag("ignore-shutdown")
        try "1.5".write(to: try env.flagURL("tasklist-slow"), atomically: true, encoding: .utf8)
        var t = env.timings
        t.setupCloseWait = .milliseconds(300)
        t.tasklistMinimum = .milliseconds(500)   // shorter than `tasklist` takes
        let result = try await env.store(timings: t).setUp()
        #expect(env.running().isEmpty)
        #expect(!serverKills(env).isEmpty)       // the planned stop of a bottle this setup made
        #expect(try env.store(timings: t).isSetUp())
        _ = result
    }
}

/// 4. A stuck launcher process cannot hold everything up.
@Suite(.serialized) struct SteamStuckLauncherTests {
    @Test func aWineProcessThatStaysAfterTheBottleHasFinishedIsCancelledAfterALimitedWait() async throws {
        let env = try SteamEnv()
        try env.flag("downloads-webhelper")
        try env.flag("stuck-launcher")   // the launcher process stays for 45 s after Steam has gone
        var t = env.timings
        t.launcherEndWait = .seconds(1)
        let begin = ContinuousClock.now
        let result = try await env.store(timings: t).setUp()
        #expect(begin.duration(to: .now) < .seconds(25))   // not the 45 s of the stuck process
        #expect(try env.store(timings: t).isSetUp())
        let pid = try #require(Int32(env.box.text(env.state().appendingPathComponent("stuck-pid"))
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(await env.box.processIsGone(pid))
        _ = result
    }

    @Test func forceQuitDuringASetUpWithAStuckLauncherReturnsInTime() async throws {
        let env = try SteamEnv()
        try env.flag("downloads-webhelper")
        try env.flag("stuck-launcher")
        let store = env.store()
        let setup = Task { try await store.setUp() }
        #expect(await env.box.wait { env.started([env.steamExe]) == 1 })
        let begin = ContinuousClock.now
        _ = try await store.forceQuit()
        #expect(begin.duration(to: .now) < .seconds(30))
        _ = await setup.result
        #expect(env.running().isEmpty)
    }
}

/// 5. Drive links stay protected.
@Suite(.serialized) struct SteamDriveWatchTests {
    @Test func linksAreRemovedDuringTheFirstStartOfASetUp() async throws {
        let env = try SteamEnv()
        try env.flag("downloads-webhelper")
        try env.flag("links-drive-watch")   // the fake Steam makes a link, waits a second, and notes if it is still there
        _ = try await env.store().setUp()
        #expect(!env.has("link-survived"))
    }

    @Test func linksAreRemovedDuringTheFirstStartOfAnOpen() async throws {
        let env = try SteamEnv()
        _ = try env.installedSteam()
        try env.flag("downloads-webhelper")
        try env.flag("links-drive-watch")
        let session = try await env.store().open()
        #expect(!env.has("link-survived"))
        await env.endSteam()
        _ = await session.result()
    }

    @Test func linksAreRemovedWhileAFailedSetUpIsCleanedUp() async throws {
        let env = try SteamEnv()
        try env.flag("installer-cancel")   // the installer fails, so the setup is cleaned up
        try env.flag("k-link-check")       // wineserver -k makes a link, waits a second, and notes if it is still there
        _ = try? await env.store().setUp()
        #expect(env.has("link-survived") == false)
    }

    @Test func aCloseWithNoSessionWatchesTheDrivesDuringTheGraceAndAfterAnswering() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try await env.startFake("game.sh", in: b)
        var t = env.timings
        t.busyProbe = .seconds(2)    // the look at whether anything runs: 0 to 2 s
        t.closeGrace = .seconds(3)   // then the grace period: 2 to 5 s
        let store = env.store(timings: t)
        let done = Flag()
        let closing = Task { () -> SteamCloseResult in
            defer { done.set() }
            return try await store.close(timeout: .seconds(20))
        }
        try await Task.sleep(for: .milliseconds(500))   // while it is looked at whether anything runs
        try env.box.link(driveLink(b), to: "/")
        #expect(await env.box.wait { !env.box.isLink(driveLink(b)) })
        try await Task.sleep(for: .milliseconds(3000))  // in the grace period
        #expect(!done.isSet)
        try env.box.link(driveLink(b), to: "/")
        #expect(await env.box.wait { !env.box.isLink(driveLink(b)) })
        #expect(!done.isSet)                             // removed while the close was still waiting
        let result = try await closing.value
        #expect(result == .programsStillRunning(["game.exe"]))
        // The game still runs, so the links stay watched after the answer.
        try env.box.link(driveLink(b), to: "/")
        #expect(await env.box.wait { !env.box.isLink(driveLink(b)) })
        env.killAll()
    }

    @Test func aStillRunningAnswerLeavesTheDrivesWatched() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try env.flag("ignore-shutdown")
        try await env.startFake("steam.sh", in: b)
        let store = env.store()
        let result = try await store.close(timeout: .seconds(1))
        #expect(result == .stillRunning)
        try env.box.link(driveLink(b), to: "/")
        #expect(await env.box.wait { !env.box.isLink(driveLink(b)) })
        _ = try await store.forceQuit()
    }

    @Test func linksAreRemovedWhileASessionChecksWhetherSteamIsStillThere() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try env.flag("steam-exits-now")   // `steam.exe` ends at once: the session looks again after `restartGap`
        var t = env.timings
        t.restartGap = .seconds(3)
        let session = try await env.store(timings: t).open()
        #expect(await env.box.wait { env.started([env.steamExe]) == 1 })
        try await Task.sleep(for: .milliseconds(600))
        let planted = ContinuousClock.now
        try env.box.link(driveLink(b), to: "/")
        #expect(await env.box.wait { !env.box.isLink(driveLink(b)) })
        #expect(planted.duration(to: .now) < .milliseconds(1500))   // not only after the look at `tasklist`
        _ = await session.result()
    }

    @Test func aSessionKeepsGoingAfterThirtyFailuresOfWinesWait() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        var t = env.timings
        t.failureRetry = .milliseconds(5)
        t.slowFailureRetry = .milliseconds(200)
        let session = try await env.store(timings: t).open()
        #expect(await env.box.wait { env.running() == ["steam.exe"] })
        try await Task.sleep(for: .milliseconds(1200))   // longer than `quickEnd`
        try "40".write(to: try env.flagURL("w-fails"), atomically: true, encoding: .utf8)   // the next 40 waits fail
        await env.endSteam()
        func remaining() -> Int { Int(env.box.text(env.state().appendingPathComponent("w-fails"))
            .trimmingCharacters(in: .whitespacesAndNewlines)) ?? 99 }
        #expect(await env.box.wait { remaining() <= 5 })   // past the thirtieth failure, with Wine still failing
        #expect(!session.isFinished)                       // it used to give up here
        try env.box.link(driveLink(b), to: "/")
        #expect(await env.box.wait { !env.box.isLink(driveLink(b)) })
        let result = await session.result()
        #expect(result.problem != nil)
        #expect(env.running().isEmpty)
    }

    @Test func aForceQuitEndsASessionThatWineCannotAnswer() async throws {
        let env = try SteamEnv()
        _ = try env.readySteam()
        var t = env.timings
        t.failureRetry = .milliseconds(5)
        t.slowFailureRetry = .seconds(60)   // in its long pause when the force quit comes
        let store = env.store(timings: t)
        let session = try await store.open()
        #expect(await env.box.wait { env.running() == ["steam.exe"] })
        try await Task.sleep(for: .milliseconds(1200))   // longer than `quickEnd`
        try "31".write(to: try env.flagURL("w-fails"), atomically: true, encoding: .utf8)
        await env.endSteam()
        #expect(await env.box.wait { env.box.text(env.state().appendingPathComponent("w-fails")).hasPrefix("0") })
        try await Task.sleep(for: .milliseconds(300))
        #expect(!session.isFinished)
        _ = try await store.forceQuit()
        let finished = Flag()
        Task { _ = await session.result(); finished.set() }
        #expect(await env.box.wait { finished.isSet })
        #expect(session.isFinished)
    }
}

/// 6, 7. The helper test and the program names.
@Suite(.serialized) struct SteamSmallFixTests {
    @Test func aHelperAboveOneMebibyteIsNotAcceptedBecauseItWouldNotBeRecognisedLater() async throws {
        let big = Data("MZ".utf8) + SteamWebHelperFix.marker + Data(repeating: 0x41, count: 1_100_000)
        #expect(!SteamWebHelperFix.isAcceptableHelper(big, known: []))
        #expect(!SteamWebHelperFix.isOurs([UInt8](big), known: []))
        let env = try SteamEnv()
        try big.write(to: env.helperURL)
        _ = try env.installedSteam(webhelper: env.original)
        await #expect(throws: SteamError.helperInvalid(path: env.helperURL.path)) { try await env.store().open() }
        #expect(env.calls().isEmpty)
    }

    @Test func theTwoTestsAgreeOnEveryKindOfFile() {
        let marker = SteamWebHelperFix.marker
        let samples: [Data] = [
            Data(), Data(repeating: 0, count: 100), marker, Data("MZ".utf8) + marker,
            Data("MZ".utf8) + marker + Data(repeating: 0, count: 5000),
            Data("MZ".utf8) + marker + Data(repeating: 0x41, count: 1_048_000),
            Data("MZ".utf8) + marker + Data(repeating: 0x41, count: 1_048_600),
            Data("MZ".utf8) + marker + Data(repeating: 0x41, count: 1_100_000) + Data(repeating: 0, count: 100),
            Data(repeating: 0x41, count: 1000),
        ]
        for sample in samples {
            #expect(SteamWebHelperFix.isAcceptableHelper(sample, known: [])
                    == SteamWebHelperFix.isOurs([UInt8](sample), known: []), "\(sample.count) bytes")
        }
    }

    @Test func aProgramNameThatIsNotValidUTF8DoesNotSpoilTheReading() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try await env.startFake("game.sh", in: b)
        let procs = env.state().appendingPathComponent("procs")
        let file = try #require(try env.fm.contentsOfDirectory(atPath: procs.path).first)
        try Data([0x50, 0x6F, 0x6B, 0x82, 0x2E, 0x65, 0x78, 0x65, 0x0A]).write(to: procs.appendingPathComponent(file))
        let result = try await env.store().close(timeout: .seconds(10))
        guard case .programsStillRunning(let names) = result else {
            Issue.record("unexpected result \(result)")
            return
        }
        #expect(names.count == 1 && names[0].hasSuffix(".exe") && names[0].hasPrefix("pok"))
        env.killAll()
    }
}

/// 8. The gate: a close never gets lost between the check and the cancel handler.
@Suite(.serialized) struct SteamGateRaceTests {
    @Test func aCloseThatArrivesWhileAStartupBeginsAlwaysCancelsIt() async throws {
        let gate = SteamGate()
        for round in 0..<400 {
            let body = Task { try await gate.runStartup { try await Task.sleep(for: .seconds(2)) } }
            for _ in 0..<(round % 9) { await Task.yield() }
            let closed = Flag()
            let closing = Task { try await gate.runExclusive { closed.set() } }
            var waited = 0
            while !closed.isSet, waited < 100 { try await Task.sleep(for: .milliseconds(10)); waited += 1 }
            let inTime = closed.isSet
            #expect(inTime, "round \(round): the close had to wait for the whole startup")
            body.cancel()
            _ = try await closing.value
            _ = await body.result
            if !inTime { return }
        }
    }
}

/// 9. Force quit does not wait on a slow `tasklist`.
@Suite(.serialized) struct SteamForceQuitTests {
    @Test func forceQuitStopsAfterTheVisibleWaitEvenIfTasklistIsSlow() async throws {
        let env = try SteamEnv()
        _ = try env.readySteam()
        var t = env.timings
        t.startVisibleWait = .seconds(1)
        let store = env.store(timings: t)
        let session = try await store.open()
        #expect(await env.box.wait { env.running() == ["steam.exe"] })
        try env.flag("slow-start")
        _ = try await store.open()   // a second start, slow to show up
        try "8".write(to: try env.flagURL("tasklist-slow"), atomically: true, encoding: .utf8)
        let begin = ContinuousClock.now
        let quit = Task { try await store.forceQuit() }
        #expect(await env.box.wait { !serverKills(env).isEmpty || begin.duration(to: .now) > .seconds(7) })
        let waited = begin.duration(to: .now)
        #expect(waited < .seconds(5))    // not the 8 s of one `tasklist`, let alone the command timeout
        env.unflag("tasklist-slow")
        _ = try await quit.value
        env.killAll()
        _ = await session.result()
    }

    @Test func aSteamThatStartsBetweenTheStopAndTheCheckIsStoppedByAnotherRound() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try await env.startFake("game.sh", in: b)
        try env.flag("k-starts-steam")   // right after the first stop, a Steam that was on its way starts
        var t = env.timings
        t.stopWait = .seconds(6)
        let result = try await env.store(timings: t).forceQuit()
        #expect(result == .stopped)
        #expect(env.running().isEmpty)
        #expect(serverKills(env).count == 2)
    }

    @Test func forceQuitStillSaysSoWhenNothingCanEndTheProgramsAndStaysWithinItsTime() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try await env.startFake("game.sh", in: b)
        // A wineserver that claims success but leaves the program there.
        try env.box.fakeWine(SteamEnv.wine(env.base.path), server: "case \"$1\" in -k) exit 0 ;; -w) sleep 30; exit 0 ;; esac; exit 0")
        var t = env.timings
        t.stopWait = .seconds(3)
        let begin = ContinuousClock.now
        await #expect(throws: SteamError.stillRunningAfterStop) { try await env.store(timings: t).forceQuit() }
        #expect(begin.duration(to: .now) < .seconds(8))
        env.killAll()
    }
}

/// 10. Unreadable folders count as holding data.
@Suite(.serialized) struct SteamUnreadableDataTests {
    private func traces(_ build: (SteamEnv, Bottle) throws -> [String]) throws -> Bool {
        let env = try SteamEnv()
        let b = try env.bottle()
        let locked = try build(env, b)
        defer { for path in locked { chmod(path, 0o755) } }
        for path in locked { chmod(path, 0o000) }
        return SteamTraces.scan(b).hasGamesOrSaves
    }

    @Test func anUnreadableUserdataFolderCountsAsHoldingSaves() throws {
        #expect(try traces { env, b in
            let userdata = b.url.appendingPathComponent("drive_c/Program Files (x86)/Steam/userdata")
            try env.box.dir(userdata)
            return [userdata.path]
        })
    }

    @Test func anUnreadableSteamappsFolderCountsAsHoldingGames() throws {
        #expect(try traces { env, b in
            let steamapps = b.url.appendingPathComponent("drive_c/Program Files (x86)/Steam/steamapps")
            try env.box.dir(steamapps)
            return [steamapps.path]
        })
    }

    @Test func anUnreadableGameFolderCountsAsHoldingGames() throws {
        #expect(try traces { env, b in
            let common = b.url.appendingPathComponent("drive_c/Program Files (x86)/Steam/steamapps/common")
            try env.box.dir(common)
            return [common.path]
        })
    }

    @Test func aFolderThatHidesSteamsFoldersCountsAsHoldingData() throws {
        #expect(try traces { env, b in
            let steam = b.url.appendingPathComponent("drive_c/Program Files (x86)/Steam")
            try env.box.dir(steam.appendingPathComponent("steamapps"))
            return [steam.path]
        })
    }

    @Test func emptyAndReadableFoldersStillCountForNothing() throws {
        #expect(try !traces { env, b in
            try env.box.dir(b.url.appendingPathComponent("drive_c/Program Files (x86)/Steam/steamapps/common"))
            try env.box.dir(b.url.appendingPathComponent("drive_c/Program Files (x86)/Steam/userdata"))
            return []
        })
    }

    @Test func aBottleWithAnUnreadableFolderIsNotReplacedBySetUp() async throws {
        let env = try SteamEnv()
        let b = try env.bottle()
        try Data().write(to: b.url.appendingPathComponent(SteamPaths.unfinishedMarker))   // an unfinished setup
        let userdata = b.url.appendingPathComponent("drive_c/Program Files (x86)/Steam/userdata")
        try env.box.dir(userdata)
        chmod(userdata.path, 0o000)
        defer { chmod(userdata.path, 0o755) }
        await #expect(throws: SteamError.bottleHasData("Steam")) { try await env.store().setUp() }
        #expect(env.box.exists(b.url))
    }
}

/// Sessions, second starts and the refusal to change files while Steam runs.
@Suite(.serialized) struct SteamSessionRuleTests {
    @Test func startsLaunchedIsTrueOnlyOnceEveryStartHasBeenHandedToWine() throws {
        let env = try SteamEnv()
        let b = try env.bottle()
        let session = SteamSession(bottle: b, log: try env.box.runner().newLog(), takeOver: false)
        #expect(!session.startsLaunched)           // the first start is not launched yet
        #expect(session.startsPending)
        session.firstRunLaunched.set()
        #expect(session.startsLaunched)
        let second = try #require(session.beginRelaunch())
        #expect(!session.startsLaunched)           // a second start that is on its way
        second.set()
        #expect(session.startsLaunched)
        session.endRelaunch(second)
        let taken = SteamSession(bottle: b, log: try env.box.runner().newLog(), takeOver: true)
        #expect(taken.startsLaunched && !taken.startsPending)
    }

    @Test func aSessionDoesNotEndWhileASecondStartIsPending() async throws {
        let env = try SteamEnv()
        _ = try env.readySteam()
        let store = env.store()
        let session = try await store.open()
        #expect(await env.box.wait { env.running() == ["steam.exe"] })
        try await Task.sleep(for: .milliseconds(1200))   // longer than `quickEnd`
        try env.flag("slow-start")        // the second steam.exe takes 4 s before it shows up
        _ = try await store.open()
        await env.endSteam()              // the first Steam ends, and the bottle is empty for a while
        #expect(await env.box.wait { env.running().isEmpty })
        try await Task.sleep(for: .milliseconds(2200))   // well past `restartGap` and a look at the server
        #expect(!session.isFinished)
        #expect(session.startsPending)
        #expect(await env.box.wait { env.running() == ["steam.exe"] })   // the second one arrived
        #expect(!session.isFinished)
        await env.endSteam()
        _ = await session.result()
        #expect(session.isFinished)
    }

    @Test func aSteamThatStaysGoneIsNeededBeforeTheCloseAnswers() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try env.flag("shutdown-restarts-gap")   // it ends, and 0.8 s later a new one starts; nothing else runs
        try await env.startFake("steam.sh", in: b)
        var t = env.timings
        t.restartGap = .milliseconds(1500)
        t.closeGrace = .seconds(12)   // a Steam that came back must be asked at once, not after the grace period
        let begin = ContinuousClock.now
        let result = try await env.store(timings: t).close(timeout: .seconds(20))
        #expect(begin.duration(to: .now) < .seconds(8))
        #expect(result == .closed(remainingProgramsStopped: false))
        #expect(env.has("restarted"))
        #expect(env.running().isEmpty)          // the second one was closed too before the answer
        #expect(env.calls().filter { $0 == [env.steamExe, "-shutdown"] }.count >= 2)
    }

    @Test func nothingIsChangedWhenSteamIsFoundRunningRightBeforeTheRepair() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        let store = env.store()
        try await env.startFake("game.sh", in: b)   // keeps the bottle busy, so the session stays
        let session = try await store.open()
        #expect(await env.box.wait { env.running().contains("steam.exe") })
        try await Task.sleep(for: .milliseconds(1200))   // longer than `quickEnd`
        await env.endSteam()
        #expect(await env.box.wait { !env.running().contains("steam.exe") })
        // An update replaced the helper; and now Steam appears in the second reading of `tasklist`.
        let target = env.webHelperFolder(b).appendingPathComponent("steamwebhelper.exe")
        try env.newOriginal.write(to: target)
        env.unflag("tl-count")
        try "2".write(to: try env.flagURL("tasklist-fake-steam"), atomically: true, encoding: .utf8)
        await #expect(throws: SteamError.steamIsRunning) { try await store.open() }
        env.unflag("tasklist-fake-steam")
        #expect(env.read(b, "steamwebhelper.exe") == env.newOriginal)
        #expect(env.read(b, "steamwebhelper_real.exe") == env.original)
        #expect(env.read(b, "steamwebhelper_real.exe.dombay-old") == nil)
        env.killAll()
        _ = await session.result()
    }
}
