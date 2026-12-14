import Foundation
import Testing
@testable import DombayCore

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Int32] = []
    func add(_ n: Int32 = 0) { lock.lock(); items.append(n); lock.unlock() }
    var all: [Int32] { lock.lock(); defer { lock.unlock() }; return items }
    var count: Int { all.count }
}

private func pid(_ box: WineSandbox, _ file: URL) -> pid_t {
    pid_t(box.text(file).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
}

private func openFiles(under path: String) -> Int {
    let prefix = realPath(path) ?? path
    var count = 0
    for fd in Int32(3)..<2048 {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        if fcntl(fd, F_GETPATH, &buffer) != -1,
           String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self).hasPrefix(prefix) { count += 1 }
    }
    return count
}

private func ready(_ box: WineSandbox, _ name: String = "steam") throws -> Bottle {
    let bottle = try box.bottle(name)
    try BottleSecurity.seedPrivateLayout(bottle, userName: "tester")
    return bottle
}

/// Makes `dosdevices` read-only (and a link in it unremovable) from the test itself.
private func lockDrives(_ box: WineSandbox, _ bottle: Bottle) throws -> URL {
    let dos = bottle.url.appendingPathComponent("dosdevices")
    try box.link(dos.appendingPathComponent("d:"), to: "/")
    try box.fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dos.path)
    return dos
}

private func unlock(_ box: WineSandbox, _ dos: URL) {
    try? box.fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dos.path)
}

@Suite struct DriveLinkRound2Tests {
    @Test func overlappingWatchersDoNotReportFalseErrors() async throws {
        let box = try WineSandbox()
        let bottle = try ready(box)
        try box.fakeWine("""
        i=0; while [ $i -lt 40 ]; do ln -s / "$WINEPREFIX/dosdevices/d$i:"; i=$((i+1)); done
        sleep 0.3
        """)
        let w1 = DriveLinkWatcher.start(bottle)
        let w2 = DriveLinkWatcher.start(bottle)
        let result = try await box.runner().run([], in: bottle)
        w1.cancel(); w2.cancel()
        #expect(await w1.value == nil)
        #expect(await w2.value == nil)
        #expect(result.driveLinkError == nil)
    }

    @Test func runSecuresUserFolderLinksBeforeStart() async throws {
        let box = try WineSandbox()
        let bottle = try ready(box)
        let extra = bottle.url.appendingPathComponent("drive_c/users/tester/Extra")
        try box.link(extra, to: box.outside.path)
        try box.fakeWine("if [ -L \"$WINEPREFIX/drive_c/users/tester/Extra\" ]; then echo link; else echo dir; fi")
        let result = try await box.runner().run([], in: bottle)
        #expect(box.text(result.logFile) == "dir\n")
    }

    @Test func problemIsReportedWhileWineStillRuns() async throws {
        let box = try WineSandbox()
        let bottle = try ready(box)
        let dos = bottle.url.appendingPathComponent("dosdevices")
        defer { unlock(box, dos) }
        try box.fakeWine(WineSandbox.exposeAndLock + "\nsleep 2")
        let seen = Counter()
        let done = Flag()
        let runner = box.runner()
        let task = Task {
            let r = try await runner.run([], in: bottle, onDriveLinkProblem: { _ in seen.add() })
            done.set()
            return r
        }
        #expect(await box.wait { seen.count >= 1 })
        #expect(!done.isSet)
        let result = try await task.value
        #expect(seen.count == 1)
        #expect(result.driveLinkError != nil && !result.succeeded)
    }

    @Test func problemIsNotLostWhenTheRunTimesOut() async throws {
        let box = try WineSandbox()
        let bottle = try ready(box)
        let dos = bottle.url.appendingPathComponent("dosdevices")
        defer { unlock(box, dos) }
        try box.fakeWine(WineSandbox.exposeAndLock + "\nexec sleep 30")
        do {
            _ = try await box.runner().run([], in: bottle, timeout: .seconds(8))
            Issue.record("should have failed")
        } catch let error as WineError {
            guard case .cannotSecure = error else { Issue.record("\(error)"); return }
        }
    }

    @Test func problemIsReportedEvenWhenCancelled() async throws {
        let box = try WineSandbox()
        let bottle = try ready(box)
        let dos = bottle.url.appendingPathComponent("dosdevices")
        defer { unlock(box, dos) }
        let pidFile = box.root.appendingPathComponent("w.pid")
        try box.fakeWine(WineSandbox.exposeAndLock + "\necho $$ > '\(pidFile.path)'\nexec sleep 30")
        let seen = Counter()
        let runner = box.runner()
        let task = Task { try await runner.run([], in: bottle, onDriveLinkProblem: { _ in seen.add() }) }
        #expect(await box.wait { seen.count >= 1 })
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(seen.count == 1)
        let p = pid(box, pidFile)
        defer { if p > 0 { kill(p, SIGKILL) } }
        #expect(p > 0)   // the fake script must have written its pid
        #expect(await box.processIsGone(p))
    }

    @Test func wrongCDoesNotStopOtherLinksFromBeingRemoved() async throws {
        let box = try WineSandbox()
        let bottle = try ready(box)
        let dos = bottle.url.appendingPathComponent("dosdevices")
        try box.fm.removeItem(at: dos.appendingPathComponent("c:"))
        try box.link(dos.appendingPathComponent("c:"), to: box.outside.path)
        try box.link(dos.appendingPathComponent("z:"), to: box.outside.path)
        #expect(throws: WineError.driveCDoesNotPointHome(box.outside.path)) { try BottleSecurity.removeDriveLinks(bottle) }
        #expect(!box.exists(dos.appendingPathComponent("z:")))
        #expect(box.exists(box.outside))
        // secure itself still refuses without changing anything.
        try box.link(dos.appendingPathComponent("z:"), to: box.outside.path)
        #expect(throws: WineError.self) { try BottleSecurity.secure(bottle) }
        #expect(box.isLink(dos.appendingPathComponent("z:")))
    }

    @Test func wrongCDuringARunIsReported() async throws {
        let box = try WineSandbox()
        let bottle = try ready(box)
        try box.fakeWine("""
        rm "$WINEPREFIX/dosdevices/c:"; ln -s / "$WINEPREFIX/dosdevices/c:"
        ln -s / "$WINEPREFIX/dosdevices/d:"
        sleep 0.4
        """)
        let result = try await box.runner().run([], in: bottle)
        #expect(result.driveLinkError == .driveCDoesNotPointHome("/"))
        #expect(!box.exists(bottle.url.appendingPathComponent("dosdevices/d:")))
    }

    @Test func sweepNeverFollowsALinkedDosdevicesAndClosesItsDescriptor() throws {
        let box = try WineSandbox()
        let bottle = try box.bottle()
        let decoy = box.outside.appendingPathComponent("decoy")
        try box.dir(decoy)
        try box.link(decoy.appendingPathComponent("z:"), to: "/")
        try box.link(bottle.url.appendingPathComponent("dosdevices"), to: decoy.path)
        #expect(throws: WineError.unsafeLink("dosdevices")) { try BottleSecurity.removeDriveLinks(bottle) }
        #expect(box.isLink(decoy.appendingPathComponent("z:")))
        let ok = try ready(box, "ok")
        try box.link(ok.url.appendingPathComponent("dosdevices/z:"), to: "/")
        try BottleSecurity.removeDriveLinks(ok)
        #expect(openFiles(under: box.root.path) == 0)
    }

    @Test func removalProblemsAreCaughtWithoutLosingOtherRemovals() throws {
        let box = try WineSandbox()
        let bottle = try ready(box)
        let dos = bottle.url.appendingPathComponent("dosdevices")
        let stuck = dos.appendingPathComponent("d:").path, other = dos.appendingPathComponent("e:")
        try box.link(URL(fileURLWithPath: stuck), to: "/")
        try box.link(other, to: "/")
        // An immutable link cannot be removed, but the other one can.
        #expect(lchflags(stuck, UInt32(UF_IMMUTABLE)) == 0)
        defer { lchflags(stuck, 0) }
        #expect(throws: WineError.self) { try BottleSecurity.removeDriveLinks(bottle) }
        #expect(!box.exists(other))
        #expect(box.isLink(URL(fileURLWithPath: stuck)))
        #expect(openFiles(under: box.root.path) == 0)
    }

    @Test func watcherNeverWaitsLongerThan250ms() {
        for n in [0, 59, 60, 180, 1000, 100_000] {
            #expect(DriveLinkWatcher.delay(afterPasses: n) <= .milliseconds(250))
        }
        #expect(DriveLinkWatcher.delay(afterPasses: 0) == .milliseconds(50))
    }

    @Test func runResultCarriesTheSecurityReport() async throws {
        let box = try WineSandbox()
        let bottle = try ready(box)
        try box.link(bottle.url.appendingPathComponent("drive_c/Games"), to: box.outside.path)
        try box.fakeWine("exit 0")
        let result = try await box.runner().run([], in: bottle)
        #expect(result.securityReport.outsideLinks == ["drive_c/Games"])
    }
}

@Suite struct KeepDrivesSecureTests {
    @Test func anythingButCleanExitIsAnError() async throws {
        let box = try WineSandbox()
        let bottle = try ready(box)
        try box.fakeWine("exit 0", server: "exit 1")
        await #expect(throws: WineError.wineserverFailed("it exited with status 1.")) {
            try await box.runner().keepDrivesSecure(in: bottle)
        }
        try box.fakeWine("exit 0", server: "kill -9 $$")
        await #expect(throws: WineError.wineserverFailed("it was ended by signal 9.")) {
            try await box.runner().keepDrivesSecure(in: bottle)
        }
    }

    @Test func removalProblemIsThrownAndCalledBack() async throws {
        let box = try WineSandbox()
        let bottle = try ready(box)
        let dos = try lockDrives(box, bottle)
        defer { unlock(box, dos) }
        try box.fakeWine("exit 0", server: "sleep 0.4")
        let seen = Counter()
        do {
            try await box.runner().keepDrivesSecure(in: bottle, onProblem: { _ in seen.add() })
            Issue.record("should have failed")
        } catch let error as WineError {
            guard case .cannotSecure = error else { Issue.record("\(error)"); return }
        }
        #expect(seen.count == 1)
    }

    @Test func cancellationStaysRecognisableAndStillReportsTheProblem() async throws {
        let box = try WineSandbox()
        let bottle = try ready(box)
        let dos = try lockDrives(box, bottle)
        defer { unlock(box, dos) }
        let pidFile = box.root.appendingPathComponent("s.pid")
        try box.fakeWine("exit 0", server: "echo $$ > '\(pidFile.path)'\nexec sleep 30")
        let seen = Counter()
        let runner = box.runner()
        let task = Task { try await runner.keepDrivesSecure(in: bottle, onProblem: { _ in seen.add() }) }
        #expect(await box.wait { seen.count >= 1 && !box.text(pidFile).isEmpty })
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        let p = pid(box, pidFile)
        defer { if p > 0 { kill(p, SIGKILL) } }
        #expect(p > 0)   // the fake script must have written its pid
        #expect(await box.processIsGone(p))
    }
}

@Suite struct LogRound2Tests {
    @Test func finishedLogIsRefusedNotCrashed() async throws {
        let box = try WineSandbox()
        let marker = box.root.appendingPathComponent("ran")
        try box.fakeWine("touch '\(marker.path)'")
        let runner = box.runner()
        let bottle = try box.bottle(prepared: true)
        let log = try runner.newLog()
        log.finish()
        #expect(throws: WineError.logFinished) { try log.duplicateHandle() }
        await #expect(throws: WineError.logFinished) { try await runner.run([], in: bottle, log: log) }
        await #expect(throws: WineError.logFinished) { try await runner.prepare(bottle, userName: "tester", log: log) }
        #expect(!box.exists(marker))
        #expect(box.exists(log.url))
    }

    @Test func aSharedLogSurvivesBeingTheOldest() async throws {
        let box = try WineSandbox()
        try box.fakeWine("echo x")
        let runner = box.runner()
        let bottle = try box.bottle(prepared: true)
        let shared = try runner.newLog()
        for _ in 0..<12 { _ = try await runner.run([], in: bottle) }
        #expect(box.exists(shared.url))        // active: never deleted
        shared.finish()
        #expect(box.exists(shared.url))        // finished last: counts as new
        let count = try box.fm.contentsOfDirectory(atPath: box.logs.path).filter(WineLogs.isLogName).count
        #expect(count == 10)
    }
}

@Suite struct ProgramPathRound2Tests {
    @Test func missingProgramInsideABottleReachedThroughALinkIsFine() async throws {
        let box = try WineSandbox()
        let marker = box.root.appendingPathComponent("ran")
        try box.fakeWine("touch '\(marker.path)'")
        try box.dir(box.root.appendingPathComponent("Real/Bottles/steam"))
        try box.link(box.root.appendingPathComponent("Alias"), to: box.root.appendingPathComponent("Real").path)
        let bottle = Bottle(name: "steam", url: box.root.appendingPathComponent("Alias/Bottles/steam"))
        try BottleSecurity.seedPrivateLayout(bottle, userName: "tester")
        _ = try await box.runner().run([bottle.url.path + "/drive_c/missing.exe"], in: bottle)
        #expect(box.exists(marker))
    }

    @Test func aSiblingWhoseNameStartsTheSameIsOutside() async throws {
        let box = try WineSandbox()
        let marker = box.root.appendingPathComponent("ran")
        try box.fakeWine("touch '\(marker.path)'")
        let bottle = try box.bottle("steam", prepared: true)
        let sibling = try box.bottle("steam2", prepared: true)
        try "x".write(to: sibling.url.appendingPathComponent("x.exe"), atomically: true, encoding: .utf8)
        let program = bottle.url.path + "/../steam2/x.exe"
        await #expect(throws: WineError.programOutsideBottle(program)) { try await box.runner().run([program], in: bottle) }
        #expect(!box.exists(marker))
    }
}

@Suite struct PrepareGuardTests {
    private func server(_ marker: URL, wait: String) -> String {
        "case \"$1\" in -k) touch '\(marker.path)'; exit 0;; -w) \(wait);; esac"
    }

    @Test func aBottleInUseIsRefusedAndNeverStopped() async throws {
        let box = try WineSandbox()
        let killed = box.root.appendingPathComponent("killed")
        let started = box.root.appendingPathComponent("started")
        try box.fakeWine("touch '\(started.path)'", server: server(killed, wait: "exec sleep 30"))
        let bottle = try box.bottle()
        await #expect(throws: WineError.bottleInUse("steam")) {
            try await box.runner(inUseCheck: .milliseconds(500)).prepare(bottle, userName: "tester")
        }
        #expect(!box.exists(killed) && !box.exists(started))
        #expect(try box.fm.contentsOfDirectory(atPath: bottle.url.path).isEmpty)   // nothing changed
        #expect(WineError.bottleInUse("steam").description.contains("in use"))
    }

    @Test func twoSetupsCannotStartTogether() async throws {
        let box = try WineSandbox()
        let killed = box.root.appendingPathComponent("killed")
        let pidFile = box.root.appendingPathComponent("w.pid")
        try box.fakeWine("echo $$ > '\(pidFile.path)'\nexec sleep 30", server: server(killed, wait: "exit 0"))
        let runner = box.runner()
        let bottle = try box.bottle()
        let first = Task { try await runner.prepare(bottle, userName: "tester") }
        #expect(await box.wait { !box.text(pidFile).isEmpty })
        let p = pid(box, pidFile)
        defer { if p > 0 { kill(p, SIGKILL) } }
        await #expect(throws: WineError.bottleInUse("steam")) { try await runner.prepare(bottle, userName: "tester") }
        #expect(!box.exists(killed))           // the second one stopped nothing
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(box.exists(killed))            // the first cleaned up its own Wine
        // The lock is free again.
        try box.fakeWine("exit 0", server: server(killed, wait: "exit 0"))
        _ = try await runner.prepare(bottle, userName: "tester")
    }

    @Test func cancelledBeforeWineStartedStopsNothing() async throws {
        let box = try WineSandbox()
        let killed = box.root.appendingPathComponent("killed")
        let started = box.root.appendingPathComponent("started")
        try box.fakeWine("touch '\(started.path)'", server: server(killed, wait: "exit 0"))
        let runner = box.runner()
        let bottle = try box.bottle()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await runner.prepare(bottle, userName: "tester")
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!box.exists(killed) && !box.exists(started))
    }

    @Test func cleanupSecuresEvenIfStoppingFails() async throws {
        let box = try WineSandbox()
        let pidFile = box.root.appendingPathComponent("w.pid")
        try box.fakeWine("""
        ln -s '\(box.outside.path)' "$WINEPREFIX/drive_c/users/tester/Extra"
        echo $$ > '\(pidFile.path)'
        exec sleep 30
        """, server: "case \"$1\" in -k) exit 2;; *) exit 0;; esac")
        let bottle = try box.bottle()
        await #expect(throws: WineError.bottleNotSafe("steam")) {
            try await box.runner().prepare(bottle, userName: "tester", bootTimeout: .seconds(4))
        }
        let p = pid(box, pidFile)
        defer { if p > 0 { kill(p, SIGKILL) } }
        #expect(p > 0)   // the fake script must have written its pid
        let extra = bottle.url.appendingPathComponent("drive_c/users/tester/Extra")
        #expect(box.isDir(extra) && !box.isLink(extra))
    }

    @Test func driveLinkProblemFromWinebootIsThrownAfterCleanup() async throws {
        let box = try WineSandbox()
        let bottle = try box.bottle()
        try box.fakeWine(WineSandbox.exposeAndLock + "\nsleep 0.4\nchmod 700 \"$WINEPREFIX/dosdevices\"")
        do {
            _ = try await box.runner().prepare(bottle, userName: "tester")
            Issue.record("should have failed")
        } catch let error as WineError {
            guard case .cannotSecure = error else { Issue.record("\(error)"); return }
        }
        #expect(try box.fm.contentsOfDirectory(atPath: bottle.url.appendingPathComponent("dosdevices").path) == ["c:"])
    }
}

@Suite struct ProcessRound2Tests {
    @Test func processIsTerminatedEvenIfStoppedBeforeItStarted() async throws {
        let signals = Counter()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await WineProcess.execute(
                executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "exec sleep 30"],
                environment: ["PATH": "/usr/bin:/bin"], output: .nullDevice,
                grace: .seconds(2), giveUp: .seconds(2),
                signal: { pid, sig in signals.add(sig); kill(pid, sig) })
        }
        let outcome = try await task.value
        #expect(outcome.stop == .cancelled)
        #expect(outcome.endedBySignal)
        #expect(signals.all.first == SIGTERM)
    }
}

@Suite struct SecureRound2Tests {
    @Test func itemsVanishingDuringTheScanAreSkipped() async throws {
        let box = try WineSandbox()
        let bottle = try ready(box)
        let temp = bottle.url.appendingPathComponent("drive_c/users/tester/AppData/Temp")
        try box.dir(temp)
        let stop = Flag()
        let churn = Task.detached {
            var n = 0
            while !stop.isSet {
                let dir = temp.appendingPathComponent("t\(n % 5)/inner")
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try? FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("l").path, withDestinationPath: "/")
                try? FileManager.default.removeItem(at: temp.appendingPathComponent("t\(n % 5)"))
                n += 1
            }
        }
        var failure: Error?
        for _ in 0..<300 {
            do { try BottleSecurity.secure(bottle) } catch { failure = error; break }
        }
        stop.set()
        await churn.value
        #expect(failure == nil, "\(String(describing: failure))")
    }

    @Test func realProblemsStillThrow() throws {
        let box = try WineSandbox()
        let bottle = try ready(box)
        let locked = bottle.url.appendingPathComponent("drive_c/users/tester/Locked")
        try box.dir(locked)
        try box.fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? box.fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
        #expect(throws: WineError.self) { try BottleSecurity.secure(bottle) }
    }

    private func ready(_ box: WineSandbox) throws -> Bottle {
        let bottle = try box.bottle(prepared: true)
        try BottleSecurity.seedPrivateLayout(bottle, userName: "tester")
        return bottle
    }
}
