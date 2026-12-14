import Foundation
import Testing
@testable import DombayCore

@Suite struct WineRunnerTests {
    @Test func environmentIsCleanedAndPrefixForced() async throws {
        let box = try WineSandbox()
        try box.fakeWine("/usr/bin/env")
        let bottle = try box.bottle(prepared: true)
        let runner = box.runner(inherited: [
            "WINEPREFIX": "/evil", "WINEDEBUG": "+all", "WINEDLLOVERRIDES": "x=n",
            "WINESERVER": "/evil/ws", "DYLD_LIBRARY_PATH": "/evil", "DYLD_INSERT_LIBRARIES": "/evil/x.dylib",
            "KEEP_ME": "yes",
        ])
        let result = try await runner.run([], in: bottle)
        let lines = box.text(result.logFile).split(separator: "\n").map(String.init)
        #expect(lines.contains("WINEPREFIX=\(bottle.url.standardizedFileURL.path)"))
        #expect(lines.filter { $0.hasPrefix("WINEPREFIX=") }.count == 1)
        #expect(lines.contains("KEEP_ME=yes"))
        #expect(lines.filter { $0.hasPrefix("WINEDLLOVERRIDES") } == ["WINEDLLOVERRIDES=winemenubuilder.exe=d"])
        #expect(!lines.contains { $0.hasPrefix("WINEDEBUG")
            || $0.hasPrefix("WINESERVER") || $0.hasPrefix("DYLD_") })
    }

    @Test func argumentsArePassedExactly() async throws {
        let box = try WineSandbox()
        try box.fakeWine(#"for a in "$@"; do printf '[%s]\n' "$a"; done"#)
        let args = ["a b", "it's \"q\"", "$HOME", "$(touch \(box.root.path)/INJECTED)", "`id`", "", "x;y|z"]
        let result = try await box.runner().run(args, in: try box.bottle(prepared: true))
        #expect(box.text(result.logFile) == args.map { "[\($0)]\n" }.joined())
        #expect(!box.exists(box.root.appendingPathComponent("INJECTED")))
    }

    @Test func nonzeroExitIsAResult() async throws {
        let box = try WineSandbox()
        try box.fakeWine("echo oops >&2; exit 7")
        let result = try await box.runner().run([], in: try box.bottle(prepared: true))
        #expect(result.exitStatus == 7)
        #expect(!result.endedBySignal)
        #expect(!result.succeeded)
        #expect(box.text(result.logFile) == "oops\n")
    }

    @Test func signalIsReported() async throws {
        let box = try WineSandbox()
        try box.fakeWine("kill -9 $$")
        let result = try await box.runner().run([], in: try box.bottle(prepared: true))
        #expect(result.endedBySignal)
        #expect(result.exitStatus == 9)
    }

    @Test func missingOrNotExecutableWine() async throws {
        let box = try WineSandbox()
        let bottle = try box.bottle(prepared: true)
        await #expect(throws: WineError.wineMissing(path: box.install.wine.path)) {
            try await box.runner().run([], in: bottle)
        }
        #expect(WineError.wineMissing(path: "x").description.contains("Wine was not found"))
        try box.fakeWine("exit 0", executable: false)
        await #expect(throws: WineError.wineMissing(path: box.install.wine.path)) {
            try await box.runner().run([], in: bottle)
        }
        #expect(!box.exists(box.logs))  // nothing was started or logged
    }

    @Test func bottleMustBeARealFolder() async throws {
        let box = try WineSandbox()
        let marker = box.root.appendingPathComponent("ran")
        try box.fakeWine("touch '\(marker.path)'")
        let real = try box.bottle("real", prepared: true)
        let linked = Bottle(name: "linked", url: box.root.appendingPathComponent("Bottles/linked"))
        try box.link(linked.url, to: real.url.path)
        let missing = Bottle(name: "gone", url: box.root.appendingPathComponent("Bottles/gone"))
        for bad in [linked, missing] {
            await #expect(throws: WineError.notARealFolder(bad.name)) { try await box.runner().run([], in: bad) }
        }
        #expect(!box.exists(marker))
    }

    @Test func largeOutputDoesNotDeadlock() async throws {
        let box = try WineSandbox()
        try box.fakeWine("head -c 5000000 /dev/zero | tr '\\0' x; head -c 5000000 /dev/zero | tr '\\0' y >&2")
        let result = try await box.runner().run([], in: try box.bottle(prepared: true))
        #expect(result.succeeded)
        let size = try box.fm.attributesOfItem(atPath: result.logFile.path)[.size] as? Int
        #expect(size == 10_000_000)
    }

    @Test func backgroundChildHoldingOutputDoesNotBlock() async throws {
        let box = try WineSandbox()
        let pidFile = box.root.appendingPathComponent("child.pid")
        try box.fakeWine("sleep 30 &\necho $! > '\(pidFile.path)'\necho started")
        let start = Date()
        let result = try await box.runner().run([], in: try box.bottle(prepared: true))
        let pid = pid_t(box.text(pidFile).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        defer { if pid > 0 { kill(pid, SIGKILL) } }
        #expect(pid > 0)
        #expect(result.succeeded)
        #expect(Date().timeIntervalSince(start) < 10)
        #expect(box.text(result.logFile) == "started\n")
    }

    @Test func cancellationStopsOnlyTheProcessItStarted() async throws {
        let box = try WineSandbox()
        let pidFile = box.root.appendingPathComponent("wine.pid")
        try box.fakeWine("echo $$ > '\(pidFile.path)'\nexec sleep 30")
        let runner = box.runner()
        let bottle = try box.bottle(prepared: true)
        let task = Task { try await runner.run([], in: bottle) }
        #expect(await box.wait { !box.text(pidFile).isEmpty })
        let pid = pid_t(box.text(pidFile).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        defer { if pid > 0 { kill(pid, SIGKILL) } }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await box.processIsGone(pid))
    }

    @Test func alreadyCancelledNeverStarts() async throws {
        let box = try WineSandbox()
        let marker = box.root.appendingPathComponent("ran")
        try box.fakeWine("touch '\(marker.path)'")
        let runner = box.runner()
        let bottle = try box.bottle(prepared: true)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await runner.run([], in: bottle)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!box.exists(marker))
    }

    // MARK: wait and stop

    @Test func waitAndStopUseTheBottlesPrefixOnly() async throws {
        let box = try WineSandbox()
        let out = box.root.appendingPathComponent("server.txt")
        try box.fakeWine("exit 0", server: "printf '%s %s\\n' \"$*\" \"$WINEPREFIX\" >> '\(out.path)'; case \"$1\" in -w) exit 3;; *) exit 0;; esac")
        let runner = box.runner(inherited: ["WINEPREFIX": "/evil"])
        let bottle = try box.bottle(prepared: true)
        let waited = try await runner.waitForExit(of: bottle, timeout: .seconds(20))
        #expect(waited == .finished(exitStatus: 3))
        #expect(try await runner.stop(bottle) == .stopped)
        let p = bottle.url.standardizedFileURL.path
        #expect(box.text(out) == "-w \(p)\n-k \(p)\n")
    }

    @Test func waitTimesOut() async throws {
        let box = try WineSandbox()
        let pidFile = box.root.appendingPathComponent("server.pid")
        try box.fakeWine("exit 0", server: "echo $$ > '\(pidFile.path)'\nexec sleep 30")
        let start = Date()
        let waited = try await box.runner().waitForExit(of: try box.bottle(prepared: true), timeout: .seconds(1))
        #expect(waited == .timedOut)
        #expect(Date().timeIntervalSince(start) < 10)
        let pid = pid_t(box.text(pidFile).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        defer { if pid > 0 { kill(pid, SIGKILL) } }
        // pid is 0 only if the script was ended before it wrote its pid: also fine.
        if pid > 0 { #expect(await box.processIsGone(pid)) }
    }

    @Test func waitCanBeCancelled() async throws {
        let box = try WineSandbox()
        let pidFile = box.root.appendingPathComponent("server.pid")
        try box.fakeWine("exit 0", server: "echo $$ > '\(pidFile.path)'\nexec sleep 30")
        let runner = box.runner()
        let bottle = try box.bottle(prepared: true)
        let task = Task { try await runner.waitForExit(of: bottle, timeout: .seconds(60)) }
        #expect(await box.wait { !box.text(pidFile).isEmpty })
        let pid = pid_t(box.text(pidFile).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        defer { if pid > 0 { kill(pid, SIGKILL) } }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await box.processIsGone(pid))
    }
}

@Suite struct WineLogTests {
    private func logNames(_ box: WineSandbox) throws -> [String] {
        try box.fm.contentsOfDirectory(atPath: box.logs.path).filter(WineLogs.isLogName).sorted()
    }

    private func oldLog(_ n: Int) -> String {
        String(format: "wine-20200101-0000%02d-000-%08x.log", n, n)
    }

    @Test func everyRunMakesALogWithBothStreams() async throws {
        let box = try WineSandbox()
        try box.fakeWine("echo out; echo err >&2")
        let bottle = try box.bottle(prepared: true)
        let a = try await box.runner().run([], in: bottle)
        let b = try await box.runner().run([], in: bottle)
        #expect(a.logFile != b.logFile)
        #expect(a.logFile.deletingLastPathComponent().standardizedFileURL.path == box.logs.standardizedFileURL.path)
        #expect(box.text(a.logFile) == "out\nerr\n")
        #expect(try logNames(box).count == 2)
    }

    @Test func keepsNewestTenAndDeletesOnlyOwnRegularFiles() async throws {
        let box = try WineSandbox()
        try box.fakeWine("exit 0")
        try box.dir(box.logs)
        for n in 1...12 { try "old".write(to: box.logs.appendingPathComponent(oldLog(n)), atomically: true, encoding: .utf8) }
        // Strays that must never be deleted.
        let strays = ["notes.txt", "wine-bad.log", "wine-20200101-000001-000-0000000G.log", "x" + oldLog(1), oldLog(1) + ".bak"]
        for s in strays { try "keep".write(to: box.logs.appendingPathComponent(s), atomically: true, encoding: .utf8) }
        // A link with a valid name, pointing to an outside file; and a folder with a valid name.
        let secret = box.outside.appendingPathComponent("secret.txt")
        try "secret".write(to: secret, atomically: true, encoding: .utf8)
        let linkName = "wine-20190101-000000-000-aaaaaaaa.log"
        try box.link(box.logs.appendingPathComponent(linkName), to: secret.path)
        let dirName = "wine-20180101-000000-000-bbbbbbbb.log"
        try box.dir(box.logs.appendingPathComponent(dirName))
        try "inside".write(to: box.logs.appendingPathComponent(dirName + "/f"), atomically: true, encoding: .utf8)

        let result = try await box.runner().run([], in: try box.bottle(prepared: true))

        let regular = try logNames(box).filter { (lstatMode(box.logs.appendingPathComponent($0).path) ?? 0) & S_IFMT == S_IFREG }
        #expect(regular.count == 10)
        #expect(regular.contains(result.logFile.lastPathComponent))
        #expect(regular.contains(oldLog(12)) && regular.contains(oldLog(4)))
        #expect(!regular.contains(oldLog(3)) && !regular.contains(oldLog(1)))
        for s in strays { #expect(box.exists(box.logs.appendingPathComponent(s))) }
        #expect(box.isLink(box.logs.appendingPathComponent(linkName)))
        #expect(box.text(secret) == "secret")
        #expect(box.isDir(box.logs.appendingPathComponent(dirName)))
        #expect(box.exists(box.logs.appendingPathComponent(dirName + "/f")))
    }

    @Test func logBeingWrittenIsNeverPruned() throws {
        let box = try WineSandbox()
        let logs = WineLogs(folder: box.logs)
        let active = try logs.create(date: Date(timeIntervalSince1970: 0))
        for n in 1...11 {
            try logs.create(date: Date(timeIntervalSince1970: Double(n) * 1000)).finish()
        }
        #expect(box.exists(active.url))
        #expect(try logNames(box).count == 11)
        // Once finished it counts as new (by finish time), so an older one goes instead.
        active.finish()
        #expect(box.exists(active.url))
        #expect(try logNames(box).count == 10)
    }

    @Test func logNamePatternIsStrict() {
        #expect(WineLogs.isLogName("wine-20261214-153045-123-0a1b2c3d.log"))
        for bad in ["wine-20261214-153045-123-0A1B2C3D.log", "wine-2026121-153045-123-0a1b2c3d.log",
                    "wine-20261214-153045-123-0a1b2c3d.log\n", "../wine-20261214-153045-123-0a1b2c3d.log",
                    "wine-٢٠٢٦١٢١٤-153045-123-0a1b2c3d.log"] {
            #expect(!WineLogs.isLogName(bad))
        }
    }
}
