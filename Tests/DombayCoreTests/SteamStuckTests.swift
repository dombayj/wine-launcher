import Foundation
import Testing
@testable import DombayCore

/// A first Steam that hangs (Wine under Rosetta, WineHQ bug 60494) is started again, in a new bottle only.
@Suite(.serialized) struct SteamStuckTests {
    private func timings(_ env: SteamEnv) -> SteamTimings {
        var t = env.timings
        t.stuckAfterUpdate = .milliseconds(1200)
        t.noProgressLimit = .seconds(6)   // without the restart the setup would fail here
        return t
    }

    private func write(_ env: SteamEnv, _ name: String, _ text: String) throws {
        try env.fm.createDirectory(at: env.state(), withIntermediateDirectories: true)
        try text.write(to: env.state().appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    @Test func aSteamThatIsStuckOnceIsStartedAgainAndTheSetupFinishes() async throws {
        let env = try SteamEnv()
        try env.flag("downloads-webhelper")
        try write(env, "stuck", "1")
        let steps = Steps()
        let result = try await env.store(timings: timings(env)).setUp { steps.add($0) }
        #expect(env.started([env.steamExe]) == 2)
        #expect(env.read(result.bottle, "steamwebhelper.exe") == env.padded(4000))
        #expect(env.running().isEmpty)
        #expect(!steps.all.contains(.repairing))
    }

    @Test func aSteamThatIsAlwaysStuckGivesTheErrorAfterTheLimitAndLeavesNothingRunning() async throws {
        let env = try SteamEnv()
        try env.flag("downloads-webhelper")
        try write(env, "stuck", "always")
        await #expect(throws: SteamError.updateTookTooLong) { try await env.store(timings: timings(env)).setUp() }
        #expect(env.started([env.steamExe]) == 4)   // the first start and 3 more
        #expect(env.running().isEmpty)
        #expect(try env.bottles.list().isEmpty)
    }

    @Test func aSteamThatEndsEarlyIsStartedAgainToo() async throws {
        let env = try SteamEnv()
        try env.flag("downloads-webhelper")
        try env.flag("steam-exits-now")
        await #expect { try await env.store(timings: timings(env)).setUp() } throws: {
            if case SteamError.steamEndedBeforeUpdate = $0 { return true }
            return false
        }
        #expect(env.started([env.steamExe]) == 4)
        #expect(env.running().isEmpty)
    }

    @Test func aSlowDownloadIsNotStartedAgain() async throws {
        let env = try SteamEnv()
        try env.flag("downloads-webhelper")
        try env.flag("fake-download")   // 12 figures in 2.4 seconds, longer than stuckAfterUpdate
        var t = timings(env)
        t.stuckAfterUpdate = .milliseconds(500)
        _ = try await env.store(timings: t).setUp()
        #expect(env.started([env.steamExe]) == 1)
    }

    @Test func cancellingWhileSteamIsBeingStartedAgainStopsEverything() async throws {
        let env = try SteamEnv()
        try write(env, "stuck", "always")
        let store = env.store(timings: timings(env))
        let task = Task { try await store.setUp() }
        #expect(await env.box.wait { env.calls().contains { $0.first == "SERVER" } })   // the stop of a restart
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await env.box.wait { env.running().isEmpty })
        #expect(try env.bottles.list().isEmpty)
    }
}
