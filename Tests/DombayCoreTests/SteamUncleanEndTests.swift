import Foundation
import Testing
@testable import DombayCore

/// After Steam ends without a clean shutdown, real Steam checks checksums at its next start. The fake
/// Steam does the same (it replaces a helper that is not the original), so these tests fail if the
/// fix is still in place when Steam starts after an unclean end.
@Suite(.serialized) struct SteamUncleanEndTests {
    private func noteExists(_ b: Bottle) -> Bool { SteamUncleanNote.exists(b) }
    private func dirtyExists(_ b: Bottle) -> Bool {
        FileManager.default.fileExists(atPath: SteamPaths.path(b, SteamPaths.steamFolder) + "/fake-dirty")
    }
    /// What an earlier Dombay that died left: the note, and Steam's own unclean marker.
    private func leaveUncleanEnd(_ env: SteamEnv, _ b: Bottle) throws {
        try SteamUncleanNote.write(b)
        FileManager.default.createFile(atPath: SteamPaths.path(b, SteamPaths.steamFolder) + "/fake-dirty", contents: Data())
    }
    private func expectFixInPlace(_ env: SteamEnv, _ b: Bottle) {
        #expect(env.read(b, "steamwebhelper.exe") == env.padded(4000))
        #expect(env.read(b, "steamwebhelper_real.exe") == env.original)
    }

    @Test func forceQuitThenOpenRepairsBeforeSteamShowsItsWindow() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        let store = env.store()
        let first = try await store.open()
        #expect(noteExists(b))   // written before Steam starts
        #expect(await env.box.wait { env.running() == ["steam.exe"] })
        try await Task.sleep(for: .milliseconds(1100))
        try await store.forceQuit()
        _ = await first.result()
        #expect(noteExists(b) && dirtyExists(b))   // a force quit leaves both
        let steps = Steps()
        let second = try await store.open { steps.add($0) }
        #expect(steps.all.first == .repairing)
        #expect(!env.has("replaced-helper"))   // Steam found its own file
        expectFixInPlace(env, b)
        try await Task.sleep(for: .milliseconds(1100))   // longer than `quickEnd`
        await env.endSteam()
        let result = await second.result()
        #expect(result.problem == nil)
        #expect(!noteExists(b) && !dirtyExists(b))   // a normal end removes the note
    }

    @Test func aCleanEndLeavesNoNoteAndTheNextOpenDoesNotRepair() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        let first = try await env.store().open()
        try await Task.sleep(for: .milliseconds(1100))
        await env.endSteam()
        _ = await first.result()
        #expect(!noteExists(b))
        let steps = Steps()
        let second = try await env.store().open { steps.add($0) }
        #expect(steps.all.isEmpty)
        await env.endSteam()
        _ = await second.result()
    }

    @Test func aDombayThatDiedLeavesTheNoteAndTheNextOpenRepairs() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try leaveUncleanEnd(env, b)
        let steps = Steps()
        let session = try await env.store().open { steps.add($0) }
        #expect(steps.all.first == .repairing)
        #expect(!env.has("replaced-helper"))
        expectFixInPlace(env, b)
        #expect(await env.box.wait { env.started([env.steamExe]) == 2 })
        #expect(env.calls().map { $0.last } == [env.steamExe, "-shutdown", env.steamExe])
        try await Task.sleep(for: .milliseconds(1100))
        await env.endSteam()
        _ = await session.result()
        #expect(!noteExists(b))
    }

    @Test func aTakenOverSteamNeverRemovesTheNote() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try await env.startFake("steam.sh", in: b, name: "steam.exe")   // started by a Dombay that is gone
        let session = try await env.store().open()
        #expect(noteExists(b))
        await env.endSteam()
        _ = await session.result()
        #expect(noteExists(b))   // its end was not seen: in doubt, it stays
    }

    @Test func aStopInAnyStepOfTheRepairNeverLosesTheOriginalAndTheNextOpenFinishesIt() async throws {
        for stopAt in [SteamFixStep.originalPutBack, .helperWritten, .originalKept, .helperPlaced] {
            let env = try SteamEnv()
            let b = try env.readySteam()
            try leaveUncleanEnd(env, b)
            let hook: @Sendable (SteamFixStep) throws -> Void = { if $0 == stopAt { throw StopHere() } }
            await #expect(throws: StopHere.self) { try await env.store(hook: hook).open() }
            #expect(noteExists(b))
            let a = env.read(b, "steamwebhelper.exe"), r = env.read(b, "steamwebhelper_real.exe")
            #expect(a == env.original || r == env.original, "original lost after \(stopAt)")
            let session = try await env.store().open()
            #expect(!env.has("replaced-helper"), "after \(stopAt)")
            expectFixInPlace(env, b)
            try await Task.sleep(for: .milliseconds(1100))
            await env.endSteam()
            _ = await session.result()
            #expect(!noteExists(b))
        }
    }

    @Test func aGameLeftRunningIsNotStoppedByTheRepair() async throws {
        let env = try SteamEnv()
        let b = try env.readySteam()
        try leaveUncleanEnd(env, b)
        try await env.startFake("game.sh", in: b)
        let session = try await env.store().open()
        #expect(!env.has("replaced-helper"))
        expectFixInPlace(env, b)
        #expect(env.running().contains("game.exe"))
        #expect(!env.calls().contains { $0.contains("-k") })   // nothing was stopped
        await env.endSteam()
        env.killAll()   // the session lasts as long as the game
        _ = await session.result()
    }

    @Test func downloadFiguresThatMoveCountAsProgress() async throws {
        let env = try SteamEnv()
        let b = try env.installedSteam()
        try env.flag("downloads-webhelper")
        try env.flag("fake-download")   // 2.4 s of figures, and no file changes meanwhile
        var t = env.timings
        t.noProgressLimit = .seconds(1)
        let session = try await env.store(timings: t).open()
        #expect(env.read(b, "steamwebhelper.exe") == env.padded(4000))
        await env.endSteam()
        _ = await session.result()
    }
}
