import Foundation
import Testing
@testable import DombayCore

@Suite struct SteamUpdateLogTests {
    private let line = "[2026-12-13 18:14:58] Downloading update (9,978 of 336,229 KB)...\r\n"

    @Test func theNewestCompleteLineDecides() {
        let next = "[2026-12-13 18:14:59] Downloading update (14,431 of 336,229 KB)...\r\n"
        #expect(SteamUpdateLog.parse(line + next) == .init(doneKB: 14431, totalKB: 336229))
        #expect(SteamUpdateLog.parse(line + "[2026-12-13 18:14:59] Downloading upd") == .init(doneKB: 9978, totalKB: 336229))
        #expect(SteamUpdateLog.parse(line + "[2026-12-13 18:15:40] Extracting package...\r\n") == nil)
    }

    @Test func anythingUnexpectedIsNotKnown() {
        for text in ["", "\n", "Downloading update...\n", "Downloading update (5 of 0 KB)...\n",
                     "Downloading update (9 of 5 KB)...\n", "Downloading update (, of 5 KB)...\n",
                     "Downloading update (99999999999999999999999 of 5 KB)...\n"] {
            #expect(SteamUpdateLog.parse(text) == nil, "\(text)")
        }
    }

    @Test func linesOfAnEarlierRunDoNotCountAndLinksAreNotFollowed() throws {
        let box = try WineSandbox()
        let logs = box.root.appendingPathComponent("logs", isDirectory: true)
        try box.dir(logs)
        let file = logs.appendingPathComponent("bootstrap_log.txt")
        try Data(line.utf8).write(to: file)
        let log = SteamUpdateLog(steamFolder: box.root.path)
        #expect(log.download() == nil)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(String(repeating: "x\n", count: 9000).utf8) + Data("a Downloading update (1.000 of 2.000 KB)...\n".utf8))
        try handle.close()
        #expect(log.download() == .init(doneKB: 1000, totalKB: 2000))
        let other = box.root.appendingPathComponent("other.txt")
        try box.fm.moveItem(at: file, to: other)
        #expect(log.download() == nil)
        try box.link(file, to: other.path)
        #expect(log.download() == nil)
    }

    @Test func aFirstUpdateReportsTheRealFiguresAndThenThatItGoesOn() async throws {
        let env = try SteamEnv()
        let b = try env.installedSteam()
        let logs = URL(fileURLWithPath: SteamPaths.path(b, SteamPaths.steamFolder)).appendingPathComponent("logs")
        try env.box.dir(logs)
        let file = logs.appendingPathComponent("bootstrap_log.txt")
        try Data("a Downloading update (7 of 8 KB)...\n".utf8).write(to: file)   // from an earlier run
        let seen = Seen()
        let opening = Task { try await env.store().open(progress: { seen.add($0) }) }
        #expect(await env.box.wait { env.running() == ["steam.exe"] })
        func add(_ text: String) throws {
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((text + "\n").utf8))
            try handle.close()
        }
        try add("a Downloading update (50 of 200 KB)...")
        #expect(await env.box.wait { seen.all.contains(.downloadingUpdate(doneKB: 50, totalKB: 200)) })
        try add("a Extracting package...")
        #expect(await env.box.wait { seen.all.last == .updating })
        #expect(seen.all == [.updating, .downloadingUpdate(doneKB: 50, totalKB: 200), .updating])
        opening.cancel()
        _ = await opening.result
        _ = try await env.store().forceQuit()
    }

    @Test func steamIsClosedAsSoonAsItsWindowsStartInsteadOfAfterTheQuietTime() async throws {
        let env = try SteamEnv()
        let b = try env.installedSteam()
        let logs = URL(fileURLWithPath: SteamPaths.path(b, SteamPaths.steamFolder)).appendingPathComponent("logs")
        try env.box.dir(logs)
        try Data("old".utf8).write(to: logs.appendingPathComponent("webhelper.txt"))   // from an earlier run
        try env.flag("downloads-webhelper")
        var t = env.timings
        t.quietPeriod = .seconds(40)
        let store = env.store(timings: t)
        let opening = Task { try await store.open() }
        // Steam is started after the update log has noted the old file, so only then is a write a new one.
        // (A fixed wait made this test fail when the whole suite loaded the Mac: the write came first.)
        #expect(await env.box.wait { env.running() == ["steam.exe"] })
        try await Task.sleep(for: .seconds(2))
        #expect(!env.calls().contains([env.steamExe, "-shutdown"]))   // the old file does not count
        let begin = ContinuousClock.now
        try Data("windows are starting".utf8).write(to: logs.appendingPathComponent("webhelper.txt"))
        let session = try await opening.value
        #expect(begin.duration(to: .now) < .seconds(20))
        await env.endSteam()
        _ = await session.result()
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [SteamProgress] = []
        func add(_ p: SteamProgress) { lock.withLock { items.append(p) } }
        var all: [SteamProgress] { lock.withLock { items } }
    }
}
