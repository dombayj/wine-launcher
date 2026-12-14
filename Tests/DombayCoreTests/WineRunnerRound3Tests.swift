import Foundation
import Testing
@testable import DombayCore

private func touch(_ url: URL) { _ = FileManager.default.createFile(atPath: url.path, contents: Data()) }

private func pid(_ box: WineSandbox, _ file: URL) -> pid_t {
    pid_t(box.text(file).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
}

/// A wineserver that notes `-k` (stop) in `killed` and otherwise returns at once.
private func serverNoting(_ killed: URL) -> String {
    "case \"$1\" in -k) touch '\(killed.path)';; esac\nexit 0"
}

/// A fake `wine` that waits for the file `go` (up to 20 seconds) after writing `started`.
private func waitsForGo(started: URL, go: URL, only: String? = nil) -> String {
    let wait = "echo $$ > '\(started.path)'\ni=0; while [ ! -e '\(go.path)' ] && [ $i -lt 400 ]; do sleep 0.05; i=$((i+1)); done"
    guard let only else { return wait + "\nexit 0" }
    return "case \"$1\" in \(only)) \(wait);; esac\nexit 0"
}

// MARK: - Menu builder in the bottle

@Suite struct MenuBuilderTests {
    /// One line per call: the number of arguments, then the arguments.
    private let record = "echo \"$# $*\" >> \"$WINEPREFIX/../calls.txt\""

    @Test func prepareStoresTheOverrideInTheBottleAfterWinebootAndBeforeTheWait() async throws {
        let box = try WineSandbox()
        let order = box.root.appendingPathComponent("order.txt")
        try box.fakeWine("""
        echo "wine $# $*" >> '\(order.path)'
        """, server: "case \"$1\" in -w) echo server-wait >> '\(order.path)';; esac\nexit 0")
        let result = try await box.runner().prepare(try box.bottle(), userName: "tester")
        #expect(result.succeeded)
        // Separate arguments, the value is an empty string (counted as an argument).
        let reg = "wine 10 reg add HKCU\\Software\\Wine\\DllOverrides /v winemenubuilder.exe /t REG_SZ /d  /f"
        #expect(box.text(order) == "server-wait\nwine 2 wineboot --init\n\(reg)\nserver-wait\n")
    }

    @Test func aFailedRegistryStepIsAFailedPrepare() async throws {
        let box = try WineSandbox()
        let killed = box.root.appendingPathComponent("killed")
        try box.fakeWine("case \"$1\" in reg) echo reg-failed; exit 3;; esac\nexit 0", server: serverNoting(killed))
        let result = try await box.runner().prepare(try box.bottle(), userName: "tester")
        #expect(!result.succeeded && result.exitStatus == 3)
        #expect(box.text(result.logFile).contains("reg-failed"))   // same log
        #expect(box.exists(killed))                                // cleaned up like any failed step
    }

    @Test func finalSecureReportIsInTheResult() async throws {
        let box = try WineSandbox()
        let waited = box.root.appendingPathComponent("waited")
        // The second `wineserver -w` (after the programs) leaves a link that only the final secure removes.
        try box.fakeWine("exit 0", server: """
        case "$1" in -w) if [ -e '\(waited.path)' ]; then ln -s / "$WINEPREFIX/dosdevices/e:"; fi; touch '\(waited.path)';; esac
        exit 0
        """)
        let result = try await box.runner().prepare(try box.bottle(), userName: "tester")
        #expect(result.succeeded)
        #expect(result.securityReport.removedLinks.contains { $0.hasSuffix("e:") })
    }
}

// MARK: - Log size and held logs

@Suite struct LogSizeTests {
    private func lines(_ from: Int, _ to: Int) -> String {
        (from..<to).map { "line \($0) xxxxxxxxxxxxxxxxxxxx\n" }.joined()
    }

    @Test func trimKeepsTheStartAndTheEndAndAWriterContinuesCorrectly() throws {
        let box = try WineSandbox()
        let logs = WineLogs(folder: box.logs, limit: 2000)
        let log = try logs.create()
        defer { log.finish() }
        let writer = try log.duplicateHandle()
        defer { try? writer.close() }
        try writer.write(contentsOf: Data(("START\n" + lines(0, 100)).utf8))
        #expect(try box.fm.attributesOfItem(atPath: log.url.path)[.size] as! Int > 2000)
        logs.enforceLimit()
        var text = box.text(log.url)
        #expect(text.hasPrefix("START\nline 0 "))
        #expect(text.contains(WineLogs.marker))
        #expect(text.hasSuffix("line 99 xxxxxxxxxxxxxxxxxxxx\n"))
        #expect(!text.contains("line 50 "))                  // the middle is gone
        #expect(text.utf8.count <= 2000)
        // The same writer goes on, at the new end (not at its old offset).
        try writer.write(contentsOf: Data("AFTER\n".utf8))
        text = box.text(log.url)
        #expect(text.hasSuffix("line 99 xxxxxxxxxxxxxxxxxxxx\nAFTER\n"))
        #expect(!text.utf8.contains(0))                      // no hole of zero bytes
    }

    @Test func aSmallLogIsLeftAlone() throws {
        let box = try WineSandbox()
        let logs = WineLogs(folder: box.logs, limit: 2000)
        let log = try logs.create()
        defer { log.finish() }
        try log.duplicateHandle().write(contentsOf: Data("hello\n".utf8))
        logs.enforceLimit()
        #expect(box.text(log.url) == "hello\n")
    }

    @Test func aProgramThatOutlivesRunIsStillSizeLimited() async throws {
        let box = try WineSandbox()
        let stop = box.root.appendingPathComponent("stop")
        let pidFile = box.root.appendingPathComponent("child.pid")
        try box.fakeWine("""
        ( while [ ! -e '\(stop.path)' ]; do echo "line xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"; sleep 0.02; done ) &
        echo $! > '\(pidFile.path)'
        exit 0
        """)
        let runner = box.runner(logLimit: 3000, logCheckInterval: .milliseconds(50))
        let result = try await runner.run([], in: try box.bottle(prepared: true))
        let child = pid(box, pidFile)
        defer { touch(stop); if child > 0 { kill(child, SIGKILL) } }
        #expect(child > 0)
        // `run` and its log are finished; only the background program writes now.
        #expect(await box.wait { box.text(result.logFile).contains(WineLogs.marker) })
        touch(stop)
        #expect(await box.processIsGone(child))
        #expect(box.text(result.logFile).utf8.count < 3000 + 600)
    }

    @Test func aLogHeldByASurvivingChildIsNotDeletedUntilItEnds() async throws {
        let box = try WineSandbox()
        let stop = box.root.appendingPathComponent("stop")
        let pidFile = box.root.appendingPathComponent("child.pid")
        try box.fakeWine("""
        ( while [ ! -e '\(stop.path)' ]; do sleep 0.05; done ) &
        echo $! > '\(pidFile.path)'
        exit 0
        """)
        let runner = box.runner()
        let result = try await runner.run([], in: try box.bottle(prepared: true))
        let child = pid(box, pidFile)
        defer { touch(stop); if child > 0 { kill(child, SIGKILL) } }
        #expect(child > 0)
        // Even a new app instance (a new WineLogs value, nothing active in memory) must keep it.
        WineLogs(folder: box.logs).prune(keep: 0)
        #expect(box.exists(result.logFile))
        touch(stop)
        #expect(await box.processIsGone(child))
        #expect(await box.wait { WineLogs(folder: box.logs).prune(keep: 0); return !box.exists(result.logFile) })
    }

    @Test func pruneStillOnlyTouchesRegularLogFilesNeverLinks() throws {
        let box = try WineSandbox()
        try box.dir(box.logs)
        let target = box.outside.appendingPathComponent("keep.txt")
        try "x".write(to: target, atomically: true, encoding: .utf8)
        let name = "wine-20200101-000000-000-deadbeef.log"
        try box.link(box.logs.appendingPathComponent(name), to: target.path)
        WineLogs(folder: box.logs).prune(keep: 0)
        #expect(box.text(target) == "x")
        #expect(box.isLink(box.logs.appendingPathComponent(name)))
    }
}

// MARK: - One record per bottle

@Suite struct BottleLockTests {
    @Test func runIsRefusedWhilePrepareWorksAndNothingIsStopped() async throws {
        let box = try WineSandbox()
        let started = box.root.appendingPathComponent("started"), go = box.root.appendingPathComponent("go")
        let killed = box.root.appendingPathComponent("killed"), ran = box.root.appendingPathComponent("ran")
        try box.fakeWine("""
        case "$1" in wineboot) \(waitsForGo(started: started, go: go).replacingOccurrences(of: "\nexit 0", with: ""));; *) touch '\(ran.path)';; esac
        exit 0
        """, server: serverNoting(killed))
        let runner = box.runner()
        let bottle = try box.bottle()
        let setup = Task { try await runner.prepare(bottle, userName: "tester") }
        defer { touch(go) }
        #expect(await box.wait { !box.text(started).isEmpty })
        await #expect(throws: WineError.bottleBeingSetUp("steam")) { try await runner.run(["x"], in: bottle) }
        #expect(!box.exists(killed) && !box.exists(ran))
        touch(go)
        let setupResult = try await setup.value
        #expect(setupResult.succeeded)
        #expect(!box.exists(killed))
        _ = try await runner.run([], in: bottle)          // released afterwards
        #expect(box.exists(ran))
    }

    @Test func prepareIsRefusedWhileARunWorksAndNothingIsStopped() async throws {
        let box = try WineSandbox()
        let started = box.root.appendingPathComponent("started"), go = box.root.appendingPathComponent("go")
        let killed = box.root.appendingPathComponent("killed")
        try box.fakeWine(waitsForGo(started: started, go: go), server: serverNoting(killed))
        let runner = box.runner()
        let bottle = try box.bottle(prepared: true)
        let first = Task { try await runner.run([], in: bottle) }
        let second = Task { try await runner.run([], in: bottle) }   // runs may share a bottle
        defer { touch(go) }
        #expect(await box.wait { !box.text(started).isEmpty })
        let p = pid(box, started)
        await #expect(throws: WineError.bottleInUse("steam")) { try await runner.prepare(bottle, userName: "tester") }
        #expect(!box.exists(killed))
        #expect(p > 0 && kill(p, 0) == 0)                 // the program was not stopped
        touch(go)
        let firstResult = try await first.value, secondResult = try await second.value
        #expect(firstResult.succeeded && secondResult.succeeded)
        // Released on every exit: also after a cancelled run.
        let slow = Task { try await runner.run([], in: bottle) }
        slow.cancel()
        _ = try? await slow.value
        let again = try await runner.prepare(bottle, userName: "tester")
        #expect(again.succeeded)
    }
}

// MARK: - Only set-up bottles are run

@Suite struct UnpreparedBottleTests {
    @Test func aBottleThatWasNeverPreparedIsRefusedBeforeAnythingStarts() async throws {
        let box = try WineSandbox()
        let ran = box.root.appendingPathComponent("ran")
        try box.fakeWine("touch '\(ran.path)'")
        let bottle = try box.bottle()
        await #expect(throws: WineError.bottleNotPrepared("steam")) { try await box.runner().run([], in: bottle) }
        #expect(!box.exists(ran))
        let made = (try? box.fm.contentsOfDirectory(atPath: box.logs.path)) ?? []
        #expect(made.isEmpty)
        #expect(WineError.bottleNotPrepared("steam").description.contains("not been set up"))
        // The same bottle is fine once it is set up.
        try BottleSecurity.seedPrivateLayout(bottle, userName: "tester")
        _ = try await box.runner().run([], in: bottle)
        #expect(box.exists(ran))
    }

    @Test func linkedOrWrongLayoutsAreRefused() async throws {
        let box = try WineSandbox()
        let ran = box.root.appendingPathComponent("ran")
        try box.fakeWine("touch '\(ran.path)'")
        func fresh(_ name: String) throws -> Bottle {
            let b = try box.bottle(name, prepared: true)
            return b
        }
        let a = try fresh("a")   // drive_c is a link
        try box.fm.removeItem(at: a.url.appendingPathComponent("drive_c"))
        try box.link(a.url.appendingPathComponent("drive_c"), to: box.outside.path)
        let b = try fresh("b")   // dosdevices is a link
        try box.fm.removeItem(at: b.url.appendingPathComponent("dosdevices"))
        try box.link(b.url.appendingPathComponent("dosdevices"), to: box.outside.path)
        let c = try fresh("c")   // c: leads elsewhere
        try box.fm.removeItem(at: c.url.appendingPathComponent("dosdevices/c:"))
        try box.link(c.url.appendingPathComponent("dosdevices/c:"), to: box.outside.path)
        let d = try fresh("d")   // c: missing
        try box.fm.removeItem(at: d.url.appendingPathComponent("dosdevices/c:"))
        for bottle in [a, b, c, d] {
            await #expect(throws: WineError.bottleNotPrepared(bottle.name)) { try await box.runner().run([], in: bottle) }
        }
        #expect(!box.exists(ran))
    }
}
