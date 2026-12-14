import Foundation
import Testing
@testable import DombayCore

private func pid(_ box: WineSandbox, _ file: URL) -> pid_t {
    pid_t(box.text(file).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
}

private func touch(_ url: URL) { _ = FileManager.default.createFile(atPath: url.path, contents: Data()) }

/// Number of open files of this process below `path` (found with F_GETPATH).
private func openFiles(under path: String) -> Int {
    let prefix = realPath(path) ?? path
    var count = 0
    for fd in Int32(3)..<2048 {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        if fcntl(fd, F_GETPATH, &buffer) != -1, String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self).hasPrefix(prefix) { count += 1 }
    }
    return count
}

@Suite struct WineEnvironmentTests {
    @Test func environmentFunction() throws {
        let box = try WineSandbox()
        let bottle = try box.bottle(prepared: true)
        let runner = box.runner(inherited: [
            "WINEPREFIX": "/evil", "WINEDEBUG": "x", "WINELOADER": "y", "DYLD_FALLBACK_LIBRARY_PATH": "/evil",
            "DYLD_INSERT_LIBRARIES": "/evil", "KEEP": "1", "MVK_CONFIG_LOG_LEVEL": "4",
        ])
        let env = runner.environment(for: bottle, extra: ["WINEPREFIX": "/other", "WINEDLLOVERRIDES": "a="])
        #expect(env["WINEPREFIX"] == bottle.url.standardizedFileURL.path)
        #expect(env["WINEDLLOVERRIDES"] == "a=;winemenubuilder.exe=d")
        #expect(env["KEEP"] == "1")
        #expect(env["MVK_CONFIG_LOG_LEVEL"] == "2")
        #expect(env["WINEDEBUG"] == nil && env["WINELOADER"] == nil)
        #expect(!env.keys.contains { $0.hasPrefix("DYLD_") })
        #expect(runner.environment(for: bottle, extra: ["MVK_CONFIG_LOG_LEVEL": "3"])["MVK_CONFIG_LOG_LEVEL"] == "3")
    }

    @Test func menuBuilderIsAlwaysOffWithAndWithoutACallersValue() throws {
        let box = try WineSandbox()
        let bottle = try box.bottle()
        let runner = box.runner(inherited: ["WINEDLLOVERRIDES": "inherited=n"])
        #expect(runner.environment(for: bottle)["WINEDLLOVERRIDES"] == "winemenubuilder.exe=d")
        #expect(runner.environment(for: bottle, extra: ["WINEDLLOVERRIDES": "mscoree,mshtml="])["WINEDLLOVERRIDES"]
                == "mscoree,mshtml=;winemenubuilder.exe=d")
        // A caller cannot turn it back on, however it is spelled.
        for evil in ["winemenubuilder.exe=n", "WineMenuBuilder=b;a=n", "a,winemenubuilder.exe,b=n", "winemenubuilder.exe="] {
            let value = runner.environment(for: bottle, extra: ["WINEDLLOVERRIDES": evil])["WINEDLLOVERRIDES"]!
            #expect(value.hasSuffix(";winemenubuilder.exe=d") || value == "winemenubuilder.exe=d")
            #expect(value.lowercased().components(separatedBy: "winemenubuilder").count == 2, "\(evil) -> \(value)")
        }
        #expect(runner.environment(for: bottle, extra: ["WINEDLLOVERRIDES": "a,winemenubuilder.exe,b=n"])["WINEDLLOVERRIDES"]
                == "a,b=n;winemenubuilder.exe=d")
    }
}

@Suite struct WineProcessSafetyTests {
    @Test func processIgnoringSigtermIsKilledAfterGrace() async throws {
        let box = try WineSandbox()
        let pidFile = box.root.appendingPathComponent("wine.pid")
        try box.fakeWine("trap '' TERM\necho $$ > '\(pidFile.path)'\nwhile :; do sleep 0.1; done")
        let runner = box.runner()
        let bottle = try box.bottle(prepared: true)
        let task = Task { try await runner.run([], in: bottle) }
        #expect(await box.wait { !box.text(pidFile).isEmpty })
        let p = pid(box, pidFile)
        defer { if p > 0 { kill(p, SIGKILL) } }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await box.processIsGone(p))
    }

    @Test func timeoutAlsoKillsAProcessIgnoringSigterm() async throws {
        let box = try WineSandbox()
        let pidFile = box.root.appendingPathComponent("wine.pid")
        try box.fakeWine("trap '' TERM\necho $$ > '\(pidFile.path)'\nwhile :; do sleep 0.1; done")
        await #expect(throws: WineError.runTimedOut) {
            try await box.runner().run([], in: try box.bottle(prepared: true), timeout: .seconds(10))
        }
        let p = pid(box, pidFile)
        defer { if p > 0 { kill(p, SIGKILL) } }
        #expect(p > 0)   // the fake script must have written its pid
        #expect(await box.processIsGone(p))
    }

    @Test func givesUpWhenEvenSigkillDoesNothing() async throws {
        let box = try WineSandbox()
        let pidFile = box.root.appendingPathComponent("p.pid")
        // Signals are swallowed here to imitate a process stuck in the kernel.
        let task = Task {
            try await WineProcess.execute(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "echo $$ > '\(pidFile.path)'; while :; do sleep 0.1; done"],
                environment: ["PATH": "/usr/bin:/bin"], output: .nullDevice,
                grace: .milliseconds(200), giveUp: .milliseconds(300), signal: { _, _ in })
        }
        #expect(await box.wait { !box.text(pidFile).isEmpty })
        let p = pid(box, pidFile)
        defer { if p > 0 { kill(p, SIGKILL) } }
        task.cancel()
        await #expect(throws: WineError.processWontStop) { try await task.value }
        // Now really end it; the late exit must not resume anything again.
        kill(p, SIGKILL)
        #expect(await box.processIsGone(p))
    }

    @Test func failedStartLeavesNoOpenFileAndNoLeakedLog() async throws {
        let box = try WineSandbox()
        try box.fakeWine("exit 0")
        try "#!/nonexistent/interpreter\n".write(to: box.install.wine, atomically: true, encoding: .utf8)
        let runner = box.runner()
        let bottle = try box.bottle(prepared: true)
        for _ in 0..<5 {
            do {
                _ = try await runner.run([], in: bottle)
                Issue.record("should have failed")
            } catch let error as WineError {
                guard case .cannotStart = error else { Issue.record("\(error)"); continue }
            }
        }
        #expect(openFiles(under: box.root.path) == 0)
    }

    @Test func successfulRunsLeaveNoOpenFile() async throws {
        let box = try WineSandbox()
        try box.fakeWine("echo hi")
        for _ in 0..<3 { _ = try await box.runner().run([], in: try box.bottle(prepared: true)) }
        #expect(openFiles(under: box.root.path) == 0)
    }

    @Test func workingDirectoryIsTheBottlesRealDriveC() async throws {
        let box = try WineSandbox()
        try box.fakeWine("pwd -P")
        let bottle = try box.bottle(prepared: true)
        try box.dir(bottle.url.appendingPathComponent("drive_c"))
        let result = try await box.runner().run([], in: bottle)
        #expect(box.text(result.logFile) == (realPath(bottle.url.path)! + "/drive_c\n"))
    }

    @Test func macProgramPathsOutsideTheBottleAreRefused() async throws {
        let box = try WineSandbox()
        let marker = box.root.appendingPathComponent("ran")
        try box.fakeWine("touch '\(marker.path)'")
        let bottle = try box.bottle(prepared: true)
        let inside = bottle.url.appendingPathComponent("drive_c/game.exe")
        try box.dir(inside.deletingLastPathComponent())
        try "x".write(to: inside, atomically: true, encoding: .utf8)
        let outsideFile = box.outside.appendingPathComponent("evil.exe")
        try "x".write(to: outsideFile, atomically: true, encoding: .utf8)
        try box.link(bottle.url.appendingPathComponent("drive_c/sneaky.exe"), to: outsideFile.path)

        for bad in ["/usr/bin/true", outsideFile.path, bottle.url.path + "/drive_c/sneaky.exe",
                    bottle.url.path + "/../steam2/x.exe"] {
            await #expect(throws: WineError.programOutsideBottle(bad)) { try await box.runner().run([bad], in: bottle) }
        }
        #expect(!box.exists(marker))
        for good in [inside.path, "C:\\game.exe", "notepad", "wineboot"] {
            _ = try await box.runner().run([good], in: bottle)
        }
        #expect(box.exists(marker))
        #expect(WineError.programOutsideBottle("/x").description.contains("outside the bottle"))
    }

    @Test func waitAndStopNeedARealBottleFolder() async throws {
        let box = try WineSandbox()
        let marker = box.root.appendingPathComponent("ran")
        try box.fakeWine("exit 0", server: "touch '\(marker.path)'")
        let real = try box.bottle("real", prepared: true)
        let linked = Bottle(name: "linked", url: box.root.appendingPathComponent("Bottles/linked"))
        try box.link(linked.url, to: real.url.path)
        await #expect(throws: WineError.notARealFolder("linked")) {
            try await box.runner().waitForExit(of: linked, timeout: .seconds(1))
        }
        await #expect(throws: WineError.notARealFolder("linked")) { try await box.runner().stop(linked) }
        await #expect(throws: WineError.notARealFolder("linked")) { try await box.runner().keepDrivesSecure(in: linked) }
        #expect(!box.exists(marker))
    }

    @Test func waitReportsSignalAndStopMeanings() async throws {
        let box = try WineSandbox()
        let bottle = try box.bottle(prepared: true)
        try box.fakeWine("exit 0", server: "kill -9 $$")
        #expect(try await box.runner().waitForExit(of: bottle, timeout: .seconds(10)) == .endedBySignal(9))
        await #expect(throws: WineError.self) { try await box.runner().stop(bottle) }
        try box.fakeWine("exit 0", server: "exit 1")
        #expect(try await box.runner().stop(bottle) == .nothingWasRunning)
        try box.fakeWine("exit 0", server: "exit 2")
        await #expect(throws: WineError.wineserverFailed("it exited with status 2.")) { try await box.runner().stop(bottle) }
        try box.fakeWine("exit 0", server: "exec sleep 30")
        await #expect(throws: WineError.stopTimedOut) { try await box.runner().stop(bottle, timeout: .milliseconds(300)) }
    }

    @Test func waitCancelledBeforeStartNeverStarts() async throws {
        let box = try WineSandbox()
        let marker = box.root.appendingPathComponent("ran")
        try box.fakeWine("exit 0", server: "touch '\(marker.path)'")
        let runner = box.runner()
        let bottle = try box.bottle(prepared: true)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await runner.waitForExit(of: bottle, timeout: .seconds(10))
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!box.exists(marker))
    }
}

@Suite struct WineDriveLinkTests {
    private func readyBottle(_ box: WineSandbox) throws -> Bottle {
        let bottle = try box.bottle(prepared: true)
        try BottleSecurity.seedPrivateLayout(bottle, userName: "tester")
        return bottle
    }

    @Test func bottleIsSecuredBeforeStartAndLinksAreRemovedWhileRunning() async throws {
        let box = try WineSandbox()
        let bottle = try readyBottle(box)
        try box.link(bottle.url.appendingPathComponent("dosdevices/z:"), to: "/")
        try box.fakeWine("""
        ls "$WINEPREFIX/dosdevices"
        sleep 0.2
        ln -s / "$WINEPREFIX/dosdevices/d:"
        ln -s /dev/null "$WINEPREFIX/dosdevices/d::"
        sleep 0.4
        ls "$WINEPREFIX/dosdevices"
        ln -s / "$WINEPREFIX/dosdevices/e:"
        """)
        let result = try await box.runner().run([], in: bottle)
        #expect(box.text(result.logFile) == "c:\nc:\n")        // z: gone at start, d: gone while running
        #expect(result.driveLinkError == nil && result.succeeded)
        #expect(try box.fm.contentsOfDirectory(atPath: bottle.url.appendingPathComponent("dosdevices").path) == ["c:"])
    }

    @Test func removalProblemDuringARunIsReported() async throws {
        let box = try WineSandbox()
        let bottle = try readyBottle(box)
        let dos = bottle.url.appendingPathComponent("dosdevices")
        defer { try? box.fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dos.path) }
        try box.fakeWine(WineSandbox.exposeAndLock + "\nsleep 0.2")
        let result = try await box.runner().run([], in: bottle)
        #expect(result.driveLinkError != nil)
        #expect(!result.succeeded)
    }

    @Test func keepDrivesSecureWorksUntilWineProcessesFinish() async throws {
        let box = try WineSandbox()
        let bottle = try readyBottle(box)
        let pidFile = box.root.appendingPathComponent("s.pid")
        let release = box.root.appendingPathComponent("release")
        try box.fakeWine("exit 0", server: """
        echo $$ > '\(pidFile.path)'
        ln -s / "$WINEPREFIX/dosdevices/d:"
        i=0; while [ ! -e '\(release.path)' ] && [ $i -lt 400 ]; do sleep 0.05; i=$((i+1)); done
        ln -s / "$WINEPREFIX/dosdevices/d::"
        """)
        let dos = bottle.url.appendingPathComponent("dosdevices")
        let task = Task { try await box.runner().keepDrivesSecure(in: bottle) }
        #expect(await box.wait { !box.text(pidFile).isEmpty })
        let p = pid(box, pidFile)
        defer { touch(release); if p > 0 { kill(p, SIGKILL) } }
        #expect(p > 0)
        // The first link is removed while the server is still running.
        #expect(await box.wait { !box.exists(dos.appendingPathComponent("d:")) })
        #expect(kill(p, 0) == 0 && !box.exists(release))
        touch(release)
        try await task.value
        #expect(try box.fm.contentsOfDirectory(atPath: dos.path) == ["c:"])
    }

    @Test func keepDrivesSecureCanBeCancelled() async throws {
        let box = try WineSandbox()
        let bottle = try readyBottle(box)
        let pidFile = box.root.appendingPathComponent("s.pid")
        try box.fakeWine("exit 0", server: "echo $$ > '\(pidFile.path)'\nexec sleep 30")
        let runner = box.runner()
        let task = Task { try await runner.keepDrivesSecure(in: bottle) }
        #expect(await box.wait { !box.text(pidFile).isEmpty })
        let p = pid(box, pidFile)
        defer { if p > 0 { kill(p, SIGKILL) } }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await box.processIsGone(p))
    }
}

@Suite struct WinePrepareTests {
    private func server(marker: URL, wait: String = "exit 0") -> String {
        "case \"$1\" in -k) touch '\(marker.path)'; exit 0;; -w) \(wait);; esac"
    }

    /// A wineserver whose 1st `-w` (the in-use check) succeeds, 2nd does `second`, later ones `later`.
    private func nthWait(_ box: WineSandbox, marker: URL, second: String, later: String = "exit 0") -> String {
        let counter = box.root.appendingPathComponent("count")
        return server(marker: marker, wait: "n=$(cat '\(counter.path)' 2>/dev/null || echo 0); echo $((n+1)) > '\(counter.path)'; case $n in 0) exit 0;; 1) \(second);; *) \(later);; esac")
    }

    private func extraLinkAndSleep(_ box: WineSandbox, pidFile: URL) -> String {
        """
        ln -s '\(box.outside.path)' "$WINEPREFIX/drive_c/users/tester/Extra"
        echo $$ > '\(pidFile.path)'
        exec sleep 30
        """
    }

    private func extra(_ bottle: Bottle) -> URL { bottle.url.appendingPathComponent("drive_c/users/tester/Extra") }

    @Test func layoutIsReadyBeforeWinebootAndOneLogIsUsed() async throws {
        let box = try WineSandbox()
        try box.fakeWine("""
        echo "args=$*"; echo "overrides=$WINEDLLOVERRIDES"
        ls "$WINEPREFIX/dosdevices"
        ls "$WINEPREFIX/drive_c/users/tester"
        """, server: "echo \"[$WINEDLLOVERRIDES]\" >> '\(box.root.path)/server-env.txt'")
        let bottle = try box.bottle()
        let runner = box.runner(inherited: ["WINEDLLOVERRIDES": "other=n"])
        let log = try runner.newLog()
        let result = try await runner.prepare(bottle, userName: "tester", log: log)
        #expect(result.succeeded)
        #expect(result.logFile == log.url)
        let listing = "c:\nDesktop\nDocuments\nDownloads\nMusic\nPictures\nVideos\n"
        #expect(box.text(log.url) == """
        args=wineboot --init
        overrides=mscoree,mshtml=;winemenubuilder.exe=d
        \(listing)args=reg add HKCU\\Software\\Wine\\DllOverrides /v winemenubuilder.exe /t REG_SZ /d  /f
        overrides=winemenubuilder.exe=d
        \(listing)
        """)
        #expect(box.text(box.root.appendingPathComponent("server-env.txt"))
                == "[winemenubuilder.exe=d]\n[winemenubuilder.exe=d]\n")  // in-use check, wait
        log.finish()
        #expect(try box.fm.contentsOfDirectory(atPath: box.logs.path).count == 1)
    }

    @Test func secureRunsAfterTheWait() async throws {
        let box = try WineSandbox()
        let bottle = try box.bottle()
        try box.fakeWine("exit 0", server: """
        ln -s / "$WINEPREFIX/dosdevices/z:"
        ln -s '\(box.outside.path)' "$WINEPREFIX/drive_c/users/tester/Extra"
        exit 0
        """)
        _ = try await box.runner().prepare(bottle, userName: "tester")
        #expect(!box.exists(bottle.url.appendingPathComponent("dosdevices/z:")))
        #expect(box.isDir(extra(bottle)) && !box.isLink(extra(bottle)))
        #expect(box.exists(box.outside))
    }

    @Test func timeoutCleansUpThenReportsTheTimeout() async throws {
        let box = try WineSandbox()
        let marker = box.root.appendingPathComponent("killed")
        let pidFile = box.root.appendingPathComponent("w.pid")
        try box.fakeWine(extraLinkAndSleep(box, pidFile: pidFile), server: server(marker: marker))
        let bottle = try box.bottle()
        await #expect(throws: WineError.runTimedOut) {
            try await box.runner().prepare(bottle, userName: "tester", bootTimeout: .seconds(1))
        }
        #expect(box.exists(marker))
        let p = pid(box, pidFile)
        defer { if p > 0 { kill(p, SIGKILL) } }
        #expect(p > 0)   // the fake script must have written its pid
        #expect(box.isDir(extra(bottle)) && !box.isLink(extra(bottle)))
        #expect(await box.processIsGone(p))
    }

    @Test func cancellationStillCleansUp() async throws {
        let box = try WineSandbox()
        let marker = box.root.appendingPathComponent("killed")
        let pidFile = box.root.appendingPathComponent("w.pid")
        try box.fakeWine(extraLinkAndSleep(box, pidFile: pidFile), server: server(marker: marker))
        let runner = box.runner()
        let bottle = try box.bottle()
        let task = Task { try await runner.prepare(bottle, userName: "tester") }
        #expect(await box.wait { !box.text(pidFile).isEmpty })
        let p = pid(box, pidFile)
        defer { if p > 0 { kill(p, SIGKILL) } }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(box.exists(marker))
        #expect(box.isDir(extra(bottle)) && !box.isLink(extra(bottle)))
        #expect(await box.processIsGone(p))
    }

    @Test func failingWinebootIsAResultAfterCleanup() async throws {
        let box = try WineSandbox()
        let marker = box.root.appendingPathComponent("killed")
        let bottle = try box.bottle()
        try box.fakeWine("ln -s '\(box.outside.path)' \"$WINEPREFIX/drive_c/users/tester/Extra\"\nexit 5",
                         server: server(marker: marker))
        let result = try await box.runner().prepare(bottle, userName: "tester")
        #expect(result.exitStatus == 5)
        #expect(box.exists(marker))
        #expect(box.isDir(extra(bottle)) && !box.isLink(extra(bottle)))
    }

    @Test(arguments: ["exit 1", "kill -9 $$"])
    func badWineserverWaitIsAnErrorWithCleanup(_ secondWait: String) async throws {
        let box = try WineSandbox()
        let marker = box.root.appendingPathComponent("killed")
        try box.fakeWine("exit 0", server: nthWait(box, marker: marker, second: secondWait))
        let bottle = try box.bottle()
        do {
            _ = try await box.runner().prepare(bottle, userName: "tester")
            Issue.record("should have failed")
        } catch let error as WineError {
            guard case .wineserverFailed = error else { Issue.record("\(error)"); return }
        }
        #expect(box.exists(marker))
    }

    @Test func waitTimeoutIsAnError() async throws {
        let box = try WineSandbox()
        let marker = box.root.appendingPathComponent("killed")
        try box.fakeWine("exit 0", server: nthWait(box, marker: marker, second: "exec sleep 30"))
        await #expect(throws: WineError.waitTimedOut) {
            try await box.runner().prepare(try box.bottle(), userName: "tester", waitTimeout: .milliseconds(300))
        }
        #expect(box.exists(marker))
    }

    @Test func failedCleanupSaysTheBottleIsNotSafe() async throws {
        let box = try WineSandbox()
        let marker = box.root.appendingPathComponent("killed")
        try box.fakeWine("exit 0", server: nthWait(box, marker: marker, second: "exec sleep 30", later: "exec sleep 30"))
        let bottle = try box.bottle()
        await #expect(throws: WineError.bottleNotSafe("steam")) {
            try await box.runner().prepare(bottle, userName: "tester",
                                           waitTimeout: .milliseconds(200), cleanupTimeout: .milliseconds(200))
        }
        #expect(WineError.bottleNotSafe("steam").description.contains("not safe to use"))
    }
}

@Suite struct WineLogSafetyTests {
    @Test func runsCanShareOneLogThatCountsOnce() async throws {
        let box = try WineSandbox()
        try box.fakeWine("echo \"$1\"")
        let runner = box.runner()
        let bottle = try box.bottle(prepared: true)
        let log = try runner.newLog()
        let a = try await runner.run(["one"], in: bottle, log: log)
        let b = try await runner.run(["two"], in: bottle, log: log)
        #expect(a.logFile == log.url && b.logFile == log.url)
        #expect(box.text(log.url) == "one\ntwo\n")
        // Still being written: pruning everything else leaves it.
        WineLogs(folder: box.logs).prune(keep: 0)
        #expect(box.exists(log.url))
        log.finish()
        WineLogs(folder: box.logs).prune(keep: 0)
        #expect(!box.exists(log.url))
    }

    @Test func runReleasesItsLog() async throws {
        let box = try WineSandbox()
        try box.fakeWine("echo hi")
        let result = try await box.runner().run([], in: try box.bottle(prepared: true))
        #expect(box.exists(result.logFile))
        WineLogs(folder: box.logs).prune(keep: 0)   // would keep it if the run had not released it
        #expect(!box.exists(result.logFile))
    }

    @Test func parallelRunsEndWithAtMostTenLogs() async throws {
        let box = try WineSandbox()
        try box.fakeWine("sleep 0.3")
        let runner = box.runner()
        let bottle = try box.bottle(prepared: true)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 { group.addTask { _ = try await runner.run([], in: bottle) } }
            try await group.waitForAll()
        }
        let count = try box.fm.contentsOfDirectory(atPath: box.logs.path).filter(WineLogs.isLogName).count
        // Prunes of runs finishing at the same moment may remove one more than needed.
        #expect(count <= 10 && count >= 8)
    }

    @Test func logsFolderThatIsALinkIsRefused() async throws {
        let box = try WineSandbox()
        let marker = box.root.appendingPathComponent("ran")
        try box.fakeWine("touch '\(marker.path)'")
        try box.link(box.logs, to: box.outside.path)
        await #expect(throws: WineError.self) { try await box.runner().run([], in: try box.bottle(prepared: true)) }
        #expect(try box.fm.contentsOfDirectory(atPath: box.outside.path).isEmpty)
        #expect(!box.exists(marker))
    }

    @Test func newLogsNeverOverwriteOrFollowLinks() throws {
        let box = try WineSandbox()
        let logs = WineLogs(folder: box.logs)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let first = try logs.create(date: date, random: "deadbeef")
        try first.handle.write(contentsOf: Data("first".utf8))
        #expect(throws: WineError.self) { try logs.create(date: date, random: "deadbeef") }
        first.finish()
        #expect(box.text(first.url) == "first")

        // A link sitting at the very name: not followed, target untouched.
        try box.fm.removeItem(at: first.url)
        let target = box.outside.appendingPathComponent("target.txt")
        try "target".write(to: target, atomically: true, encoding: .utf8)
        try box.link(first.url, to: target.path)
        #expect(throws: WineError.self) { try logs.create(date: date, random: "deadbeef") }
        #expect(box.text(target) == "target")
        #expect(box.isLink(first.url))
    }
}
