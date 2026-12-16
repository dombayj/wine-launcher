import Foundation
import Darwin
import Network
import Testing
@testable import DombayCore

@Suite struct WineInstallerTests {
    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [WineInstallProgress] = []
        func add(_ p: WineInstallProgress) { lock.withLock { items.append(p) } }
        var all: [WineInstallProgress] { lock.withLock { items } }
    }

    /// A real archive with a tiny "Wine", and an installer that "downloads" it.
    private func make(_ box: WineSandbox, complete: Bool = true, sha: String? = nil, rosetta: Bool = true, free: Int64 = 1 << 40,
                      unpacker: URL = URL(fileURLWithPath: "/usr/bin/tar"),
                      trash: @escaping @Sendable (URL) throws -> Void = { _ in throw URLError(.unknown) },
                      steps: [Int64] = [40],
                      before: @escaping @Sendable () async throws -> Void = {}) throws -> (WineInstaller, WineInstall) {
        let bin = box.root.appendingPathComponent("source/Wine Stable.app/Contents/Resources/wine/bin")
        try box.dir(bin)
        for name in complete ? ["wine", "wineserver"] : ["wine"] {
            let file = bin.appendingPathComponent(name)
            try Data("#!/bin/sh\n".utf8).write(to: file)
            chmod(file.path, 0o755)
        }
        let archive = box.root.appendingPathComponent("source.tar.xz")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-cJf", archive.path, "-C", box.root.appendingPathComponent("source").path, "Wine Stable.app"]
        try tar.run()
        tar.waitUntilExit()
        let install = WineInstall(appURL: box.root.appendingPathComponent("Dombay/Wine/Wine Stable.app"))
        let release = WineRelease(url: URL(string: "https://example.invalid/wine")!, size: 100,
                                  sha256: try sha ?? WineInstaller.sha256(of: archive), appName: "Wine Stable.app")
        return (WineInstaller(install: install, release: release, downloader: { _, to, progress in
            for step in steps { progress(step) }
            try await before()
            try FileManager.default.copyItem(at: archive, to: to)
        }, hasRosetta: { rosetta }, freeBytes: { _ in free }, tar: unpacker, trash: trash), install)
    }

    private func left(_ install: WineInstall) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: install.appURL.deletingLastPathComponent().path)) ?? []).sorted()
    }

    @Test func wineIsDownloadedCheckedAndPutInPlaceOnce() async throws {
        let box = try WineSandbox(), seen = Seen()
        let (installer, install) = try make(box)
        try await installer.installIfNeeded { seen.add($0) }
        try install.validate()
        #expect(left(install) == ["Wine Stable.app"])
        #expect(seen.all == [.downloading(doneBytes: 0, totalBytes: 100), .downloading(doneBytes: 40, totalBytes: 100), .unpacking])
        try await installer.installIfNeeded { seen.add($0) }
        #expect(seen.all.count == 3)   // nothing was done the second time
    }

    @Test func aFileWithAnotherChecksumIsNeverUsed() async throws {
        let box = try WineSandbox()
        let (installer, install) = try make(box, sha: String(repeating: "0", count: 64))
        await #expect(throws: WineInstallError.wrongFile) { try await installer.installIfNeeded { _ in } }
        #expect(left(install).isEmpty)
    }

    @Test func anIncompleteWineIsNotPutInPlace() async throws {
        let box = try WineSandbox()
        let (installer, install) = try make(box, complete: false)
        await #expect(throws: WineInstallError.self) { try await installer.installIfNeeded { _ in } }
        #expect(left(install).isEmpty)
    }

    @Test func cancellingLeavesNothing() async throws {
        let box = try WineSandbox(), inside = Flag()
        let (installer, install) = try make(box, before: { inside.set(); try await Task.sleep(for: .seconds(60)) })
        let task = Task { try await installer.installIfNeeded { _ in } }
        #expect(await box.wait { inside.isSet })
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(left(install).isEmpty)
    }

    @Test func missingRosettaOrSpaceIsSaidBeforeAnyDownload() async throws {
        let box = try WineSandbox(), started = Flag()
        let (noRosetta, install) = try make(box, rosetta: false, before: { started.set() })
        await #expect(throws: WineInstallError.rosettaMissing) { try await noRosetta.installIfNeeded { _ in } }
        let (noSpace, _) = try make(box, free: 1_000_000_000, before: { started.set() })
        await #expect(throws: WineInstallError.notEnoughSpace(neededGB: 4)) { try await noSpace.installIfNeeded { _ in } }
        #expect(!started.isSet && left(install).isEmpty)
    }

    @Test func aFailedDownloadIsExplained() async throws {
        let box = try WineSandbox()
        let (installer, install) = try make(box, before: { throw URLError(.notConnectedToInternet) })
        await #expect(throws: WineInstallError.self) { try await installer.installIfNeeded { _ in } }
        #expect(left(install).isEmpty)
    }

    // MARK: Added in the review

    @Test func progressIsReportedOncePerPercentAndEndsAtTheTotal() async throws {
        let box = try WineSandbox(), seen = Seen()
        let (installer, _) = try make(box, steps: Array(stride(from: 1, through: 100, by: 1)).map { Int64($0) } + [100, 100])
        try await installer.installIfNeeded { seen.add($0) }
        // 100 bytes in steps of 1: one event each, and no more for the repeated 100.
        #expect(seen.all.filter { if case .downloading = $0 { true } else { false } }.count == 101)
        let flood = try make(box, steps: Array(0...50_000).map { Int64($0) * 100 / 50_000 }).0
        let many = Seen()
        try? FileManager.default.removeItem(at: box.root.appendingPathComponent("Dombay"))
        try await flood.installIfNeeded { many.add($0) }
        #expect(many.all.count <= 103, "\(many.all.count) events")
    }

    @Test func cancellingWhileUnpackingStopsTarAndLeavesNothing() async throws {
        let box = try WineSandbox()
        let tool = box.root.appendingPathComponent("slow-tar")
        try Data("#!/bin/sh\ntouch \"\(box.root.path)/tar-started\"\nexec /bin/sleep 60\n".utf8).write(to: tool)
        chmod(tool.path, 0o755)
        let (installer, install) = try make(box, unpacker: tool)
        let task = Task { try await installer.installIfNeeded { _ in } }
        #expect(await box.wait { box.exists(box.root.appendingPathComponent("tar-started")) })
        let begin = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(begin.duration(to: .now) < .seconds(10))
        #expect(left(install).isEmpty)
    }

    @Test func aFailingTarIsExplained() async throws {
        let box = try WineSandbox()
        let (installer, install) = try make(box, unpacker: URL(fileURLWithPath: "/usr/bin/false"))
        await #expect(throws: WineInstallError.unpackFailed("the downloaded file could not be opened (tar status 1).")) {
            try await installer.installIfNeeded { _ in }
        }
        #expect(left(install).isEmpty)
    }

    @Test func aUsableWineIsNeverTouchedAndAnUnusableOneGoesToTheTrash() async throws {
        let box = try WineSandbox(), downloads = Flag()
        let trashed = TrashLog()
        let (installer, install) = try make(box, trash: { trashed.add($0) }, before: { downloads.set() })
        // Usable: nothing at all happens.
        let bin = install.appURL.appendingPathComponent("Contents/Resources/wine/bin")
        try box.dir(bin)
        for name in ["wine", "wineserver"] {
            try Data("#!/bin/sh\n".utf8).write(to: bin.appendingPathComponent(name))
            chmod(bin.appendingPathComponent(name).path, 0o755)
        }
        try await installer.installIfNeeded { _ in }
        #expect(trashed.all.isEmpty && !downloads.isSet)
        // Unusable (a program is missing): moved to the Trash, and a good copy takes its place.
        try FileManager.default.removeItem(at: bin.appendingPathComponent("wineserver"))
        let log = TrashLog()
        let (second, _) = try make(box, trash: { url in
            log.add(url)
            try FileManager.default.removeItem(at: url)   // the real one moves it to the Trash
        })
        try await second.installIfNeeded { _ in }
        #expect(log.all.map { $0.standardizedFileURL.path } == [install.appURL.standardizedFileURL.path])
        try install.validate()
    }

    @Test func theTrashNotWorkingIsSaidInPlainWords() async throws {
        let box = try WineSandbox()
        let (installer, install) = try make(box)   // its trash always fails
        try box.dir(install.appURL)
        await #expect(throws: WineInstallError.self) { try await installer.installIfNeeded { _ in } }
        #expect(FileManager.default.fileExists(atPath: install.appURL.path))
        #expect(left(install) == ["Wine Stable.app"])
    }

    @Test func downloadErrorsAreSentences() {
        #expect(WineInstaller.plain(URLError(.notConnectedToInternet)).contains("internet connection"))
        #expect(WineInstaller.plain(URLError(.badServerResponse)).hasSuffix("Try again."))
    }

    // MARK: The real downloader, against a server on this Mac

    @Test func theRealDownloaderReportsGrowingFiguresAndKeepsTheFile() async throws {
        let box = try WineSandbox(), server = try LocalServer(size: 2_000_000, chunk: 50_000, pause: 0.01)
        defer { server.stop() }
        let seen = Figures()
        let file = box.root.appendingPathComponent("got")
        try await WineInstaller.fetch(server.url, to: file, progress: { seen.add($0) }, requireHTTPS: false)
        #expect(try Data(contentsOf: file).count == 2_000_000)
        let all = seen.all
        #expect(all.count >= 5, "\(all.count) figures")
        #expect(all == all.sorted() && all.last == 2_000_000)
    }

    @Test func theRealDownloaderRefusesAnInsecureAddressAndABadStatus() async throws {
        let box = try WineSandbox(), server = try LocalServer(size: 10, status: 404)
        defer { server.stop() }
        await #expect(throws: WineInstallError.self) {
            try await WineInstaller.download(server.url, box.root.appendingPathComponent("a"), { _ in })
        }
        #expect(server.requests == 0)   // refused before anything was asked
        await #expect(throws: WineInstallError.downloadFailed("the server answered with status 404.")) {
            try await WineInstaller.fetch(server.url, to: box.root.appendingPathComponent("b"), progress: { _ in }, requireHTTPS: false)
        }
        #expect(!box.exists(box.root.appendingPathComponent("b")))
    }

    @Test func aFullDownloadIsByteForByteTheSameAndLeavesNothingInTheTempFolder() async throws {
        let box = try WineSandbox(), server = try LocalServer(size: 3_000_000, chunk: 100_000)
        defer { server.stop() }
        let file = box.root.appendingPathComponent("got")
        let watch = OpenFiles.watch()
        try await WineInstaller.fetch(server.url, to: file, progress: { _ in }, requireHTTPS: false)
        #expect(try Data(contentsOf: file) == LocalServer.body(3_000_000))
        #expect(watch.stop().isEmpty)
    }

    @Test func aCancelledDownloadStopsAtOnceAndLeavesNoFileAnywhere() async throws {
        let box = try WineSandbox(), server = try LocalServer(size: 500_000_000, chunk: 50_000, pause: 0.02)
        defer { server.stop() }
        let seen = Figures()
        let file = box.root.appendingPathComponent("got")
        let watch = OpenFiles.watch()
        let task = Task { try await WineInstaller.fetch(server.url, to: file, progress: { seen.add($0) }, requireHTTPS: false) }
        #expect(await box.wait { !seen.all.isEmpty })
        let begin = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(begin.duration(to: .now) < .seconds(3))
        #expect(!box.exists(file))
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: box.root.path)) ?? []).allSatisfy { !$0.hasPrefix("got") })
        #expect(watch.stop().isEmpty)
    }

    @Test func aBadStatusLeavesNoFileAndNoTempFile() async throws {
        let box = try WineSandbox(), server = try LocalServer(size: 100, status: 404)
        defer { server.stop() }
        let watch = OpenFiles.watch()
        await #expect(throws: WineInstallError.downloadFailed("the server answered with status 404.")) {
            try await WineInstaller.fetch(server.url, to: box.root.appendingPathComponent("x"), progress: { _ in }, requireHTTPS: false)
        }
        #expect(!box.exists(box.root.appendingPathComponent("x")) && watch.stop().isEmpty)
    }

    @Test func aRedirectIsFollowedOnlyToHTTPS() async throws {
        #expect(WineInstaller.redirectAllowed(to: URL(string: "https://example.com/a"), requireHTTPS: true))
        #expect(!WineInstaller.redirectAllowed(to: URL(string: "http://example.com/a"), requireHTTPS: true))
        #expect(!WineInstaller.redirectAllowed(to: nil, requireHTTPS: true))
        #expect(WineInstaller.redirectAllowed(to: URL(string: "http://127.0.0.1/a"), requireHTTPS: false))
        // End to end, with the check switched off for this Mac's own server: the redirect is followed.
        let box = try WineSandbox(), target = try LocalServer(size: 1000)
        let server = try LocalServer(size: 0, status: 302, redirect: target.url.absoluteString)
        defer { server.stop(); target.stop() }
        let file = box.root.appendingPathComponent("got")
        try await WineInstaller.fetch(server.url, to: file, progress: { _ in }, requireHTTPS: false)
        #expect(try Data(contentsOf: file) == LocalServer.body(1000))
    }

    @Test func aDownloadThatEndsEarlyIsAFailureNotAShortFile() async throws {
        let box = try WineSandbox(), server = try LocalServer(size: 500_000_000, chunk: 50_000, pause: 0.02)
        let seen = Figures()
        let file = box.root.appendingPathComponent("got")
        let task = Task { try await WineInstaller.fetch(server.url, to: file, progress: { seen.add($0) }, requireHTTPS: false) }
        #expect(await box.wait { !seen.all.isEmpty })
        server.stop()   // the server goes away midway, long before it is done
        await #expect(throws: (any Error).self) { try await task.value }
        #expect(!box.exists(file))
    }

    @Test func aCancelThatComesBeforeTheDownloadStartsNeverHangs() async throws {
        let box = try WineSandbox(), server = try LocalServer(size: 1_000_000, chunk: 100_000, pause: 0.01)
        defer { server.stop(); WineInstaller.raceHook = nil }
        WineInstaller.raceHook = { usleep(2000) }   // widens the gap in which the cancel arrives
        let finished = CallCounter()
        let calls = 60
        for i in 0..<calls {
            let file = box.root.appendingPathComponent("c\(i)")
            let task = Task {
                _ = try? await WineInstaller.fetch(server.url, to: file, progress: { _ in }, requireHTTPS: false)
                finished.add()
            }
            task.cancel()
        }
        #expect(await box.wait { finished.value == calls }, "\(finished.value) of \(calls) calls returned")
    }

    @Test func aFileThatWasAlreadyThereIsNeverRemovedByAFailedDownload() async throws {
        let box = try WineSandbox(), server = try LocalServer(size: 1000)
        defer { server.stop() }
        let file = box.root.appendingPathComponent("mine")
        try Data("mine".utf8).write(to: file)
        await #expect(throws: (any Error).self) {
            try await WineInstaller.fetch(server.url, to: file, progress: { _ in }, requireHTTPS: false)
        }
        #expect(try Data(contentsOf: file) == Data("mine".utf8))
    }

    @Test func theOpenFileWatcherSeesATempFileOfThisProcess() throws {
        let name = NSTemporaryDirectory() + "CFNetworkDownload_selftest.tmp"
        let handle = try { FileManager.default.createFile(atPath: name, contents: Data()); return try FileHandle(forWritingTo: URL(fileURLWithPath: name)) }()
        defer { try? handle.close(); try? FileManager.default.removeItem(atPath: name) }
        #expect(OpenFiles.current().contains { $0.hasSuffix("CFNetworkDownload_selftest.tmp") })
    }

    @Test func theRealDownloaderStopsWhenCancelled() async throws {
        let box = try WineSandbox(), server = try LocalServer(size: 500_000_000, chunk: 50_000, pause: 0.02)
        defer { server.stop() }
        let seen = Figures()
        let file = box.root.appendingPathComponent("got")
        let task = Task { try await WineInstaller.fetch(server.url, to: file, progress: { seen.add($0) }, requireHTTPS: false) }
        #expect(await box.wait { !seen.all.isEmpty })
        let begin = ContinuousClock.now
        task.cancel()
        await #expect(throws: (any Error).self) { try await task.value }
        #expect(begin.duration(to: .now) < .seconds(10) && !box.exists(file))
    }
}

private final class TrashLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [URL] = []
    func add(_ url: URL) { lock.withLock { items.append(url) } }
    var all: [URL] { lock.withLock { items } }
}

final class Figures: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Int64] = []
    func add(_ n: Int64) { lock.withLock { items.append(n) } }
    var all: [Int64] { lock.withLock { items } }
}

/// A tiny HTTP server on 127.0.0.1 that sends `size` bytes in pieces, slowly enough to show progress.
final class LocalServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "local-server")
    private let lock = NSLock()
    private var count = 0
    private var stopped = false
    let size: Int, chunk: Int, pause: Double, status: Int, redirect: String?
    private(set) var url = URL(fileURLWithPath: "/")

    /// The byte at each place of the body, so that a copy can be compared with it.
    static func body(_ count: Int, from offset: Int = 0) -> Data {
        Data((offset..<offset + count).map { UInt8(truncatingIfNeeded: $0 % 251) })
    }

    init(size: Int, chunk: Int = 1000, pause: Double = 0, status: Int = 200, redirect: String? = nil) throws {
        self.size = size; self.chunk = chunk; self.pause = pause; self.status = status; self.redirect = redirect
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [unowned self] in self.handle($0) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port else { throw URLError(.cannotConnectToHost) }
        url = URL(string: "http://127.0.0.1:\(port.rawValue)/wine")!
    }

    var requests: Int { lock.withLock { count } }
    func stop() { lock.withLock { stopped = true }; listener.cancel() }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [self] _, _, _, _ in
            lock.withLock { count += 1 }
            let location = redirect.map { "Location: \($0)\r\n" } ?? ""
            let head = "HTTP/1.1 \(status) X\r\n\(location)Content-Length: \(size)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
            send(connection, left: size)
        }
    }

    private func send(_ connection: NWConnection, left: Int) {
        guard !lock.withLock({ stopped }) else { connection.cancel(); return }
        guard left > 0 else {
            // After everything that was queued before it, so the head is never cut off.
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let n = min(chunk, left)
        connection.send(content: Self.body(n, from: size - left), completion: .contentProcessed { [self] error in
            guard error == nil else { connection.cancel(); return }
            queue.asyncAfter(deadline: .now() + pause) { self.send(connection, left: left - n) }
        })
    }
}

final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}

/// The files that this process itself has open. Other programs cannot disturb it, unlike the shared temp folder.
enum OpenFiles {
    static func current() -> [String] {
        let pid = getpid()
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return [] }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / MemoryLayout<proc_fdinfo>.stride + 8)
        let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * MemoryLayout<proc_fdinfo>.stride))
        guard got > 0 else { return [] }
        var paths: [String] = []
        for fd in fds.prefix(Int(got) / MemoryLayout<proc_fdinfo>.stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, Int32(MemoryLayout<vnode_fdinfowithpath>.size)) > 0 else { continue }
            paths.append(withUnsafePointer(to: &info.pvip.vip_path) {
                String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            })
        }
        return paths
    }

    /// Looks every few milliseconds, until `stop`, for a temp file of the system's own downloader.
    final class Watch: @unchecked Sendable {
        private let lock = NSLock()
        private var found: Set<String> = []
        private var running = true
        func note(_ names: [String]) { lock.withLock { found.formUnion(names) } }
        var isRunning: Bool { lock.withLock { running } }
        func stop() -> Set<String> { lock.withLock { running = false; return found } }
    }

    static func watch() -> Watch {
        let watch = Watch()
        Thread.detachNewThread {
            while watch.isRunning {
                watch.note(current().filter { $0.contains("/CFNetworkDownload_") })
                usleep(5000)
            }
        }
        return watch
    }
}
