import Foundation
import Testing
@testable import DombayCore

@Suite(.serialized) struct SteamCloseTests {
    private func serverCalls(_ env: SteamEnv) -> [[String]] { env.calls().filter { $0.first == "SERVER" } }

    @Test func nothingRunningReturnsAtOnceWithoutStartingWine() async throws {
        let env = try SteamEnv()
        _ = try env.readySteam()
        var t = env.timings
        t.busyProbe = .seconds(20)   // the fake Wine can be slow while all suites start
        let result = try await env.store(timings: t).close(timeout: .seconds(30))
        #expect(result == .nothingWasRunning)
        #expect(env.calls(includingTasklist: true).isEmpty)   // not even tasklist
        #expect(try await env.store().forceQuit() == .nothingWasRunning)
    }

    @Test func noSteamBottleAtAllMeansNothingIsRunning() async throws {
        let env = try SteamEnv()
        #expect(try await env.store().close(timeout: .seconds(10)) == .nothingWasRunning)
        #expect(try await env.store().forceQuit() == .nothingWasRunning)
    }

    @Test func steamIsClosedFirstThenAGameIsReportedAndNothingIsForced() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try await env.startFake("steam.sh", in: b)
        try await env.startFake("game.sh", in: b)
        let result = try await env.store().close(timeout: .seconds(10))
        #expect(result == .programsStillRunning(["game.exe"]))
        #expect(env.calls().contains([env.steamExe, "-shutdown"]))
        #expect(serverCalls(env).isEmpty)                       // nothing was stopped
        #expect(env.running() == ["game.exe"])                  // the game is still there, Steam is gone
    }

    @Test func anUnknownProgramCountsAsOneThatMatters() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try await env.startFake("game.sh", in: b, name: "mystery-tool.exe")
        #expect(try await env.store().close(timeout: .seconds(10)) == .programsStillRunning(["mystery-tool.exe"]))
        #expect(serverCalls(env).isEmpty)   // Steam was already gone: the same rule
    }

    @Test func onlyWinesOwnProgramsAndSteamsHelpersLeftAreStoppedAfterTheGrace() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try await env.startFake("steam.sh", in: b)
        try await env.startFake("game.sh", in: b, name: "steamwebhelper.exe")
        try await env.startFake("game.sh", in: b, name: "winedevice.exe")
        let result = try await env.store().close(timeout: .seconds(10))
        #expect(result == .closed(remainingProgramsStopped: true))
        let all = env.calls()
        let shutdown = all.firstIndex { $0 == [env.steamExe, "-shutdown"] }
        let stop = all.firstIndex { $0.first == "SERVER" }
        #expect(shutdown != nil && stop != nil && shutdown! < stop!)
        #expect(all[stop!].last?.contains("steam.exe") == false)   // Steam was gone before the rest was stopped
        #expect(env.running().isEmpty)
    }

    @Test func whenOnlySteamRunsNothingIsStoppedByForce() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try await env.startFake("steam.sh", in: b)
        let result = try await env.store().close(timeout: .seconds(10))
        #expect(result == .closed(remainingProgramsStopped: false))
        #expect(serverCalls(env).isEmpty)
        #expect(env.running().isEmpty)
    }

    @Test func aTimeoutReturnsStillRunningAndForcesNothingThenKeepWaitingWorks() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try env.flag("ignore-shutdown")
        try await env.startFake("steam.sh", in: b)
        try await env.startFake("game.sh", in: b)
        let store = env.store()
        let begin = ContinuousClock.now
        let first = try await store.close(timeout: .milliseconds(600))
        #expect(first == .stillRunning)
        #expect(begin.duration(to: .now) < .seconds(15))   // the limit was kept
        #expect(serverCalls(env).isEmpty)
        #expect(env.running() == ["game.exe", "steam.exe"])
        // Keep Waiting is calling it again; this time Steam gives in. The game is still not touched.
        env.unflag("ignore-shutdown")
        let second = try await store.close(timeout: .seconds(10))
        #expect(second == .programsStillRunning(["game.exe"]))
        #expect(serverCalls(env).isEmpty)
    }

    @Test func steamThatRestartsItselfDuringTheCloseIsNotCountedAsClosed() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try env.flag("shutdown-restarts-gap")   // asked to quit, it ends, and 0.8 s later a new one starts
        try await env.startFake("game.sh", in: b, name: "steamwebhelper.exe")   // keeps the bottle running
        try await env.startFake("steam.sh", in: b)
        var t = env.timings
        t.restartGap = .milliseconds(1500)
        let result = try await env.store(timings: t).close(timeout: .seconds(20))
        // Answered only after the second steam.exe has ended too (it was asked again).
        #expect(result == .closed(remainingProgramsStopped: true))
        #expect(env.has("restarted"))
        #expect(env.calls().filter { $0 == [env.steamExe, "-shutdown"] }.count >= 2)
        #expect(env.running().isEmpty)
    }

    @Test func forceQuitStopsEverythingAndConfirms() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try env.flag("ignore-shutdown")
        try await env.startFake("steam.sh", in: b)
        try await env.startFake("game.sh", in: b)
        let result = try await env.store().forceQuit()
        #expect(result == .stopped)
        #expect(env.running().isEmpty)
        #expect(serverCalls(env).count == 1)
        #expect(!env.calls().contains { $0.contains("-shutdown") })   // forceQuit does not ask nicely first
    }

    @Test func steamThatRestartsWithoutAGapDuringTheCloseIsAskedAgain() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try env.flag("shutdown-restarts-overlap")   // the new steam.exe is there before the old one ends
        try await env.startFake("steam.sh", in: b)
        let result = try await env.store().close(timeout: .seconds(20))
        #expect(result == .closed(remainingProgramsStopped: false))
        #expect(env.has("restarted"))
        #expect(env.running().isEmpty)
    }

    @Test func forceQuitThatCannotEndTheProgramsSaysSo() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try await env.startFake("game.sh", in: b)
        // A wineserver that claims success but leaves the program there.
        try env.box.fakeWine(SteamEnv.wine(env.base.path), server: "case \"$1\" in -w) sleep 30;; esac\nexit 0")
        var t = env.timings
        t.stopWait = .seconds(6)
        await #expect(throws: SteamError.stillRunningAfterStop) { try await env.store(timings: t).forceQuit() }
    }

    @Test func onlyTheSteamBottlesOwnSteamExeCounts() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        let other = try env.bottle("Other")
        try await env.startFake("steam.sh", in: other)     // a steam.exe in another bottle
        try await env.startFake("game.sh", in: b)          // the Steam bottle runs no steam.exe
        let result = try await env.store().close(timeout: .seconds(10))
        #expect(result == .programsStillRunning(["game.exe"]))
        #expect(!env.calls().contains { $0.contains("-shutdown") })   // never asked a Steam to quit
        #expect(env.running("Other") == ["steam.exe"])                 // the other bottle is untouched
    }

    // MARK: tasklist readings

    private let csv = "\"start.exe\",\"32\",\"Console\",\"1\",\"0 K\"\r\n\"tasklist.exe\",\"99\",\"Console\",\"1\",\"0 K\"\r\n"

    @Test func tasklistOutputWithCRLFAndMessagesIsParsed() {
        let text = "0024:fixme:x:y not real\r\n" + csv + "\"Steam.EXE\",\"40\",\"Console\",\"1\",\"9 K\"\r\n"
        #expect(SteamStore.parseTasklist(text) == ["start.exe", "tasklist.exe", "steam.exe"])
    }

    @Test func aReadingWithoutTasklistItselfIsRefused() {
        #expect(SteamStore.parseTasklist("") == nil)
        #expect(SteamStore.parseTasklist("\"steam.exe\",\"4\",\"Console\",\"1\",\"0 K\"\r\n") == nil)
        #expect(SteamStore.parseTasklist("Image Name  PID\r\n====\r\n") == nil)
    }

    @Test func onlyTheWholeImageNameSteamExeCounts() throws {
        let names = SteamStore.parseTasklist(csv + "\"steamwebhelper.exe\",\"1\",\"C\",\"1\",\"0 K\"\r\n\"notsteam.exe\",\"2\",\"C\",\"1\",\"0 K\"\r\n\"steam.exe.bak\",\"3\",\"C\",\"1\",\"0 K\"\r\n")
        #expect(names?.contains("steam.exe") == false)
    }

    @Test func aTasklistThatFailsOrPrintsGarbageIsAnErrorAndNothingIsForced() async throws {
        for flag in ["tasklist-fails", "tasklist-garbage"] {
            let env = try SteamEnv()
            let b = try env.readySteam()
            try await env.startFake("game.sh", in: b)
            try env.flag(flag)
            await #expect {
                try await env.store().close(timeout: .seconds(5))
            } throws: { error in
                if case SteamError.cannotCheckSteam = error { return true } else { return false }
            }
            #expect(serverCalls(env).isEmpty)
            #expect(env.running() == ["game.exe"])
            // The log of the bad reading is kept for "Show log".
            let kept = (try? env.fm.contentsOfDirectory(atPath: env.box.logs.appendingPathComponent("tasklist").path)) ?? []
            #expect(!kept.isEmpty)
        }
    }

    @Test func logsOfGoodReadingsAreDeletedAndDoNotPushOutOtherLogs() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try await env.startFake("steam.sh", in: b)
        _ = try await env.store().close(timeout: .seconds(10))
        let kept = (try? env.fm.contentsOfDirectory(atPath: env.box.logs.appendingPathComponent("tasklist").path)) ?? []
        #expect(kept.isEmpty)
    }

    @Test func closingEndsALiveSessionAndSkipsTheCheckForRunningPrograms() async throws {
        let env = try SteamEnv()
        _ = try env.readySteam()
        let store = env.store()
        let session = try await store.open()
        #expect(await env.box.wait { env.running() == ["steam.exe"] })
        let result = try await store.close(timeout: .seconds(10))
        #expect(result == .closed(remainingProgramsStopped: false))
        let ended = await session.result()
        #expect(session.isFinished && ended.exitStatus == 0)   // steam.exe's own run ended normally
        #expect(env.running().isEmpty)
        #expect(env.calls().contains([env.steamExe, "-shutdown"]))
    }

    @Test func aDriveLinkProblemIsReportedAndClosingGoesOnWithoutForcing() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try await env.startFake("steam.sh", in: b)
        // A link that cannot be removed: Wine cannot be started safely any more.
        try env.box.link(b.url.appendingPathComponent("dosdevices/d:"), to: "/")
        chmod(b.url.appendingPathComponent("dosdevices").path, 0o500)
        defer { chmod(b.url.appendingPathComponent("dosdevices").path, 0o700) }
        let problems = Problems()
        let result = try await env.store().close(timeout: .seconds(2), onDriveLinkProblem: { problems.add($0) })
        #expect(result == .stillRunning)           // it did not throw, and it forced nothing
        #expect(!problems.all.isEmpty)
        #expect(serverCalls(env).isEmpty)
        #expect(env.running() == ["steam.exe"])
    }
}
