import Foundation
@testable import DombayCore

/// A temporary folder with a fake Wine, logs folder, bottles and an "outside"
/// area whose contents must always survive. Removed afterwards.
final class WineSandbox: @unchecked Sendable {
    let root: URL
    var outside: URL { root.appendingPathComponent("Outside", isDirectory: true) }
    var logs: URL { root.appendingPathComponent("Logs", isDirectory: true) }
    var app: URL { root.appendingPathComponent("Wine Stable.app", isDirectory: true) }
    var install: WineInstall { WineInstall(appURL: app) }
    let fm = FileManager.default

    init() throws {
        root = fm.temporaryDirectory.appendingPathComponent("dombay-wine-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
    }

    deinit { try? fm.removeItem(at: root) }

    /// Writes small shell scripts as `wine` and `wineserver`.
    func fakeWine(_ wine: String, server: String = "exit 0", executable: Bool = true) throws {
        let bin = app.appendingPathComponent("Contents/Resources/wine/bin", isDirectory: true)
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        for (name, body) in [("wine", wine), ("wineserver", server)] {
            let url = bin.appendingPathComponent(name)
            try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: url.path)
        }
    }

    /// `inUseCheck` is generous because the first start of a new script can be slow under load.
    func runner(inherited: [String: String] = [:], inUseCheck: Duration = .seconds(20),
                logLimit: Int64 = 50 * 1024 * 1024, logCheckInterval: Duration = .seconds(5)) -> WineRunner {
        WineRunner(install: install, logsFolder: logs,
                   terminationGrace: .milliseconds(300), giveUpAfter: .seconds(2), inUseCheck: inUseCheck,
                   logLimit: logLimit, logCheckInterval: logCheckInterval,
                   inheritedEnvironment: ["PATH": "/usr/bin:/bin"].merging(inherited) { _, new in new })
    }

    /// A bare bottle folder. With `prepared`, seeded like a set-up bottle (real
    /// `drive_c`, `dosdevices` with `c:`), because `run` refuses any other.
    func bottle(_ name: String = "steam", prepared: Bool = false) throws -> Bottle {
        let url = root.appendingPathComponent("Bottles/\(name)", isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        let bottle = Bottle(name: name, url: url)
        if prepared { try BottleSecurity.seedPrivateLayout(bottle, userName: "tester") }
        return bottle
    }

    /// Shell lines: put a drive link in, then make `dosdevices` read-only so it cannot be
    /// removed. Retries if a watcher removed the link in between.
    static let exposeAndLock = """
    while :; do
      ln -s / "$WINEPREFIX/dosdevices/d:" 2>/dev/null
      chmod 500 "$WINEPREFIX/dosdevices"
      if [ -L "$WINEPREFIX/dosdevices/d:" ]; then break; fi
      chmod 700 "$WINEPREFIX/dosdevices"
    done
    """

    func dir(_ url: URL) throws { try fm.createDirectory(at: url, withIntermediateDirectories: true) }

    func link(_ at: URL, to target: String) throws {
        try fm.createSymbolicLink(atPath: at.path, withDestinationPath: target)
    }

    func isLink(_ url: URL) -> Bool { (lstatMode(url.path) ?? 0) & S_IFMT == S_IFLNK }
    func isDir(_ url: URL) -> Bool { (lstatMode(url.path) ?? 0) & S_IFMT == S_IFDIR }
    func exists(_ url: URL) -> Bool { lstatMode(url.path) != nil }
    func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

    /// Waits until `condition` is true (up to 10 seconds).
    func wait(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    func processIsGone(_ pid: pid_t) async -> Bool {
        await wait { kill(pid, 0) != 0 }
    }
}
