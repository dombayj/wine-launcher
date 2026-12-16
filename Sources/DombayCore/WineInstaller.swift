import CryptoKit
import Foundation

/// One exact Wine build: where its publisher offers it, and what the file must be.
public struct WineRelease: Sendable {
    public let url: URL
    public let size: Int64
    public let sha256: String
    /// The app inside the archive.
    public let appName: String

    public init(url: URL, size: Int64, sha256: String, appName: String) {
        self.url = url
        self.size = size
        self.sha256 = sha256
        self.appName = appName
    }

    /// The tested version. Never changed automatically.
    public static let current = WineRelease(
        url: URL(string: "https://github.com/Gcenx/macOS_Wine_builds/releases/download/11.0_1/wine-stable-11.0_1-macos-x64.tar.xz")!,
        size: 185_303_032,
        sha256: "b50dc50ec7f41d58b115a6b685d4d1315ba3c797bd3aa0f49213f2703cb82388",
        appName: "Wine Stable.app")
}

public enum WineInstallError: Error, Equatable, LocalizedError {
    case rosettaMissing
    case notEnoughSpace(neededGB: Int)
    case downloadFailed(String)
    case wrongFile
    case unpackFailed(String)
    case cannotWrite(String)

    public var errorDescription: String? {
        switch self {
        case .rosettaMissing:
            "Wine needs Rosetta, a free part of macOS from Apple that is not installed on this Mac. "
                + "Open the Terminal app, paste this line, press Return and follow the instructions. Then try again.\n"
                + "softwareupdate --install-rosetta"
        case .notEnoughSpace(let gb): "There is not enough free space on this Mac. Wine and Steam need about \(gb) GB, without any games."
        case .downloadFailed(let why): "Wine could not be downloaded: \(why)"
        case .wrongFile: "The downloaded copy of Wine is not the file it should be, so it was deleted. Try again."
        case .unpackFailed(let why): "Wine could not be unpacked: \(why)"
        case .cannotWrite(let why): "Wine could not be put in place: \(why)"
        }
    }
}

public enum WineInstallProgress: Equatable, Sendable {
    case downloading(doneBytes: Int64, totalBytes: Int64)
    case unpacking
}

/// Downloads Wine from its publisher into the app's own folder, once. The file must have the known
/// checksum, and the app appears at its final place only when it is complete.
public struct WineInstaller: Sendable {
    /// Downloads to the given new file and reports the bytes so far.
    public typealias Downloader = @Sendable (URL, _ to: URL, _ progress: @escaping @Sendable (Int64) -> Void) async throws -> Void

    private static let workPrefix = ".wine-download-"
    static let neededGB = 4

    let install: WineInstall
    let release: WineRelease
    let downloader: Downloader
    let hasRosetta: @Sendable () -> Bool
    let freeBytes: @Sendable (URL) -> Int64?
    let tar: URL
    let trash: @Sendable (URL) throws -> Void

    public init(install: WineInstall, release: WineRelease = .current) {
        self.init(install: install, release: release, downloader: Self.download,
                  hasRosetta: Self.rosettaWorks, freeBytes: Self.freeSpace)
    }

    init(install: WineInstall, release: WineRelease, downloader: @escaping Downloader,
         hasRosetta: @escaping @Sendable () -> Bool, freeBytes: @escaping @Sendable (URL) -> Int64?,
         tar: URL = URL(fileURLWithPath: "/usr/bin/tar"),
         trash: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) {
        self.tar = tar
        self.trash = trash
        self.install = install
        self.release = release
        self.downloader = downloader
        self.hasRosetta = hasRosetta
        self.freeBytes = freeBytes
    }

    /// Does nothing to a Wine that is already there. Can be cancelled; nothing half done stays.
    public func installIfNeeded(progress: @escaping @Sendable (WineInstallProgress) -> Void) async throws {
        guard hasRosetta() else { throw WineInstallError.rosettaMissing }
        if (try? install.validate()) != nil { return }

        let fm = FileManager.default
        let folder = install.appURL.deletingLastPathComponent()
        do { try fm.createDirectory(at: folder, withIntermediateDirectories: true) } catch {
            throw WineInstallError.cannotWrite(error.localizedDescription)
        }
        removeLeftovers(in: folder)
        if let free = freeBytes(folder), free < Int64(Self.neededGB) * 1_000_000_000 {
            throw WineInstallError.notEnoughSpace(neededGB: Self.neededGB)
        }
        let work = folder.appendingPathComponent(Self.workPrefix + UUID().uuidString, isDirectory: true)
        do { try fm.createDirectory(at: work, withIntermediateDirectories: false) } catch {
            throw WineInstallError.cannotWrite(error.localizedDescription)
        }
        defer { try? fm.removeItem(at: work) }

        let total = release.size
        progress(.downloading(doneBytes: 0, totalBytes: total))
        let archive = work.appendingPathComponent("wine.tar.xz")
        // The download reports every few kilobytes; the screen hears of each whole percent only.
        let steps = Steps(total: total, report: { progress(.downloading(doneBytes: $0, totalBytes: total)) })
        do {
            try await downloader(release.url, archive) { steps.add($0) }
        } catch let error as WineInstallError {
            throw error
        } catch {
            try Task.checkCancellation()
            throw WineInstallError.downloadFailed(Self.plain(error))
        }
        try Task.checkCancellation()
        progress(.unpacking)
        guard try Self.sha256(of: archive) == release.sha256 else { throw WineInstallError.wrongFile }

        let unpacked = work.appendingPathComponent("unpacked", isDirectory: true)
        do { try fm.createDirectory(at: unpacked, withIntermediateDirectories: false) } catch {
            throw WineInstallError.cannotWrite(error.localizedDescription)
        }
        try await Self.unpack(archive, into: unpacked, tool: tar)
        try Task.checkCancellation()
        let app = unpacked.appendingPathComponent(release.appName, isDirectory: true)
        do { try WineInstall(appURL: app).validate() } catch { throw WineInstallError.unpackFailed("its programs are missing.") }

        // Something unusable in the way, for example half a copy made by hand, goes to the Trash.
        do {
            var info = stat()
            if lstat(install.appURL.path, &info) == 0 { try trash(install.appURL) }
            try Task.checkCancellation()
            try fm.moveItem(at: app, to: install.appURL)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw WineInstallError.cannotWrite(error.localizedDescription)
        }
    }

    /// A download error as a sentence for the user.
    static func plain(_ error: Error) -> String {
        guard let url = error as? URLError else { return error.localizedDescription }
        switch url.code {
        case .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
            return "there is no working internet connection. Check it and try again."
        default:
            return "\(url.localizedDescription) Try again."
        }
    }

    /// Passes on a figure only when it has grown by a whole percent of the total, or has reached it.
    private final class Steps: @unchecked Sendable {
        private let lock = NSLock()
        private var last: Int64 = 0
        private let total: Int64
        private let report: @Sendable (Int64) -> Void
        init(total: Int64, report: @escaping @Sendable (Int64) -> Void) { self.total = total; self.report = report }
        func add(_ bytes: Int64) {
            let done = min(max(bytes, 0), total)
            let step = max(total / 100, 1)
            let send = lock.withLock { () -> Bool in
                guard done - last >= step || (done == total && last != total) else { return false }
                last = done
                return true
            }
            if send { report(done) }
        }
    }

    /// Downloads that a crash left behind. Only ones older than a day, in case another copy is at work.
    private func removeLeftovers(in folder: URL) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(Self.workPrefix) {
            let url = folder.appendingPathComponent(name)
            let made = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            if let made, made.timeIntervalSinceNow < -86_400 { try? fm.removeItem(at: url) }
        }
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        var more = true
        while more {
            // Each piece is freed at once, so a big file never piles up in memory.
            try autoreleasepool {
                guard let part = try handle.read(upToCount: 4 * 1024 * 1024), !part.isEmpty else { more = false; return }
                try Task.checkCancellation()
                hash.update(data: part)
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// `members`: only these paths are taken from the archive (all if empty).
    static func unpack(_ archive: URL, into folder: URL, tool: URL, flags: String = "-xJf",
                       members: [String] = []) async throws {
        let process = Process()
        process.executableURL = tool
        process.arguments = [flags, archive.path, "-C", folder.path] + members
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let ended = Flag()
        process.terminationHandler = { _ in ended.set() }
        do { try process.run() } catch { throw WineInstallError.unpackFailed(error.localizedDescription) }
        while !ended.isSet {
            if Task.isCancelled, process.isRunning { process.terminate() }
            // Not `Task.sleep`: after a cancellation the end must still be waited for.
            await withCheckedContinuation { next in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { next.resume() }
            }
        }
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else {
            throw WineInstallError.unpackFailed("the downloaded file could not be opened (tar status \(process.terminationStatus)).")
        }
    }

    // MARK: The real Mac

    /// Wine is an Intel program: starts a small Intel program of macOS to see whether that works.
    static let rosettaWorks: @Sendable () -> Bool = {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/arch")
        process.arguments = ["-x86_64", "/usr/bin/true"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    static let freeSpace: @Sendable (URL) -> Int64? = {
        (try? $0.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }

    static let download: Downloader = { url, file, progress in
        try await fetch(url, to: file, progress: progress, requireHTTPS: true)
    }

    /// `requireHTTPS` is false only in tests, which talk to a server on this Mac.
    static func fetch(_ url: URL, to file: URL, progress: @escaping @Sendable (Int64) -> Void, requireHTTPS: Bool) async throws {
        guard !requireHTTPS || url.scheme?.lowercased() == "https" else {
            throw WineInstallError.downloadFailed("the connection would not be secure.")
        }
        let sink = Sink(file: file, progress: progress, requireHTTPS: requireHTTPS)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        let session = URLSession(configuration: configuration, delegate: sink, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: url)
        try await withTaskCancellationHandler { try await sink.run(task) } onCancel: { sink.cancel(task) }
    }

    /// Tests only: called inside `fetch` just before it starts waiting, to widen a race.
    nonisolated(unsafe) static var raceHook: (@Sendable () -> Void)?

    /// A redirect is followed only to an https address (unless tests talk to a server on this Mac).
    static func redirectAllowed(to url: URL?, requireHTTPS: Bool) -> Bool {
        !requireHTTPS || url?.scheme?.lowercased() == "https"
    }

    /// Receives a download piece by piece and writes it straight into the destination file, so that nothing
    /// is kept in memory and no copy is left in the Mac's temporary folder. The file is created only for a
    /// good answer and removed again on any failure. It is closed on every path.
    private final class Sink: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let file: URL
        private let progress: @Sendable (Int64) -> Void
        private let requireHTTPS: Bool
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?
        private var handle: FileHandle?
        private var failure: Error?
        private var cancelledByCaller = false
        private var created = false
        private var received: Int64 = 0
        private var expected: Int64 = -1

        init(file: URL, progress: @escaping @Sendable (Int64) -> Void, requireHTTPS: Bool) {
            self.file = file
            self.progress = progress
            self.requireHTTPS = requireHTTPS
        }

        func run(_ task: URLSessionTask) async throws {
            try await withCheckedThrowingContinuation { (next: CheckedContinuation<Void, Error>) in
                WineInstaller.raceHook?()   // tests only: widens the gap before the continuation is stored
                // Stored and the flag read in one step, so a cancel is seen by exactly one of the two sides.
                let cancelled = lock.withLock { () -> Bool in continuation = next; return cancelledByCaller }
                task.resume()
                if cancelled { task.cancel() }
            }
        }

        /// Cancels the task only once `run` is waiting for it; before that, `run` cancels it itself. A task that
        /// ended with nobody waiting would leave the caller waiting for ever.
        func cancel(_ task: URLSessionTask) {
            let waiting = lock.withLock { () -> Bool in cancelledByCaller = true; return continuation != nil }
            if waiting { task.cancel() }
        }

        private func fail(_ error: Error, _ task: URLSessionTask) {
            lock.withLock { if failure == nil { failure = error } }
            task.cancel()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(WineInstaller.redirectAllowed(to: request.url, requireHTTPS: requireHTTPS) ? request : nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                fail(WineInstallError.downloadFailed(
                    "the server answered with status \((response as? HTTPURLResponse)?.statusCode ?? 0)."), dataTask)
                return completionHandler(.cancel)
            }
            guard !requireHTTPS || http.url?.scheme?.lowercased() == "https" else {
                fail(WineInstallError.downloadFailed("the connection was not secure."), dataTask)
                return completionHandler(.cancel)
            }
            let fd = Darwin.open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
            guard fd >= 0 else {
                fail(WineInstallError.downloadFailed("the file could not be written: \(String(cString: strerror(errno)))."), dataTask)
                return completionHandler(.cancel)
            }
            lock.withLock {
                handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                created = true
                expected = response.expectedContentLength
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            do {
                guard let handle = lock.withLock({ handle }) else { return }
                try handle.write(contentsOf: data)   // a full disk is a failure, never a short file
            } catch {
                return fail(WineInstallError.downloadFailed("the file could not be written: \(error.localizedDescription)"), dataTask)
            }
            let total = lock.withLock { () -> Int64 in received += Int64(data.count); return received }
            progress(total)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let (next, handle, recorded, cancelled, got, wanted, made) = lock.withLock {
                let state = (continuation, self.handle, failure, cancelledByCaller, received, expected, created)
                continuation = nil
                self.handle = nil
                return state
            }
            var result: Error? = recorded
            if result == nil, cancelled { result = CancellationError() }
            if result == nil, let error { result = error }
            if result == nil, wanted >= 0, got != wanted {
                result = WineInstallError.downloadFailed("the download ended too early.")
            }
            if let handle {
                do { try handle.close() } catch { if result == nil { result = error } }
            }
            if result != nil, made { try? FileManager.default.removeItem(at: file) }   // only a file this call made
            if let result { next?.resume(throwing: result) } else { next?.resume() }
        }
    }
}
