import CryptoKit
import Foundation
import Testing
@testable import DombayCore

final class DownloadCount: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}

/// What the fake download does.
final class Source: @unchecked Sendable {
    enum Mode { case good, fails, wrongBytes, hangs, trickles, oversized, slowFail, linksDuringDownload, locksDuringDownload }
    private let lock = NSLock()
    private var _mode = Mode.good
    var mode: Mode { get { lock.withLock { _mode } } set { lock.withLock { _mode = newValue } } }
    let started = Flag()
    /// Set when the download was cancelled while it ran.
    let cancelled = Flag()
    /// Set when a link that the download made in `dosdevices` was still there a moment later.
    let linkSurvived = Flag()
}

/// Windows Steam in a temporary folder (see `SteamEnv`) plus a made-up DXVK archive, a fake download and
/// a fake Wine whose `reg add` writes `user.reg` like the real one and notes whether the four files were
/// already in the bottle at that moment.
final class DXEnv: @unchecked Sendable {
    let env: SteamEnv
    let source = Source()
    let downloads = DownloadCount()
    let cache: URL
    let archive: URL
    let release: DirectX11Release
    let contents: [String: Data]   // archive path -> bytes
    let fm = FileManager.default

    static let folder = "dxvk-test"
    static let names = [("x64", "system32", "d3d11.dll"), ("x64", "system32", "d3d10core.dll"),
                        ("x32", "syswow64", "d3d11.dll"), ("x32", "syswow64", "d3d10core.dll")]

    var bottle: Bottle?
    let downloadLimit: Duration
    /// If set, the step downloads from here with the real downloader (a server on this Mac).
    var realServer: URL?

    /// `corruptFile`: the pinned checksum of that file is wrong, as if the archive held another file.
    init(corruptFile: Int? = nil, downloadLimit: Duration = .seconds(20)) throws {
        self.downloadLimit = downloadLimit
        env = try SteamEnv()
        let root = env.box.root
        cache = root.appendingPathComponent("Downloads", isDirectory: true)
        let src = root.appendingPathComponent("dxsrc", isDirectory: true)
        var made: [String: Data] = [:]
        var files: [DirectX11Release.File] = []
        for (arch, target, name) in Self.names {
            let path = "\(Self.folder)/\(arch)/\(name)"
            let data = Data("MZ test dxvk \(arch) \(name)".utf8) + Data(repeating: 7, count: 5000)
            made[path] = data
            try fm.createDirectory(at: src.appendingPathComponent("\(Self.folder)/\(arch)"), withIntermediateDirectories: true)
            try data.write(to: src.appendingPathComponent(path))
            let sha = files.count == corruptFile ? String(repeating: "0", count: 64) : DirectX11Setup.sha256(data)
            files.append(.init(archivePath: path, target: target, name: name, sha256: sha))
        }
        // Things the archive also holds that must never reach the bottle.
        try Data("dxgi".utf8).write(to: src.appendingPathComponent("\(Self.folder)/x64/dxgi.dll"))
        try Data("conf".utf8).write(to: src.appendingPathComponent("\(Self.folder)/dxvk.conf"))
        contents = made
        archive = root.appendingPathComponent("dxvk-test.tar.gz")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-czf", archive.path, "-C", src.path, Self.folder]
        try tar.run()
        tar.waitUntilExit()
        let bytes = try Data(contentsOf: archive)
        release = DirectX11Release(url: URL(string: "https://example.invalid/dxvk-test.tar.gz")!, size: Int64(bytes.count),
                                   sha256: DirectX11Setup.sha256(bytes), folder: Self.folder, files: files)
        try env.box.fakeWine(Self.preamble(env.base.path) + SteamEnv.wine(env.base.path),
                             server: Self.serverPreamble(env.base.path) + SteamEnv.server(env.base.path))
    }

    /// Wine's own `reg add` as far as the tests need it, in front of the usual fake.
    static func preamble(_ base: String) -> String {
        #"""
        if [ "$1" = wineboot ]; then mkdir -p "$WINEPREFIX/drive_c/windows/system32" "$WINEPREFIX/drive_c/windows/syswow64"; fi
        case "$1" in *steam.exe) if [ "$2" != -shutdown ]; then echo steam >> '\#(base)/events'; rm -f '\#(base)/regs-done'; fi ;; esac
        if [ "$1" = reg ] && [ "$2" = add ]; then
          w="$WINEPREFIX/drive_c/windows"
          o=""
          for f in system32/d3d11.dll system32/d3d10core.dll syswow64/d3d11.dll syswow64/d3d10core.dll; do
            if [ -f "$w/$f" ]; then o="${o}y"; else o="${o}n"; fi
          done
          echo "$o" >> '\#(base)/regorder'
          echo reg >> '\#(base)/events'
          touch '\#(base)/regs-done'
          case "$3" in
            *DllOverrides) if [ -f '\#(base)/dx-reg-fails' ]; then exit 1; fi ;;
          esac
          key="${3#HKCU\\}"
          sec=$(printf '%s' "$key" | sed 's/\\/\\\\/g')
          printf '[%s] 1\n"%s"="%s"\n\n' "$sec" "$5" "$9" >> "$WINEPREFIX/user.reg"
        fi

        """#
    }

    /// `wineserver -w` is noted; with `dx-w-hangs`, the one right after the registry values never ends.
    static func serverPreamble(_ base: String) -> String {
        #"""
        if [ "$1" = -w ]; then
          echo w >> '\#(base)/events'
          if [ -f '\#(base)/regs-done' ] && [ -f '\#(base)/dx-w-hangs' ]; then sleep 30; fi
        fi

        """#
    }

    var events: [String] { env.box.text(env.base.appendingPathComponent("events")).split(separator: "\n").map(String.init) }

    func setup(games: [String] = DirectX11Setup.games) -> DirectX11Setup {
        let source = self.source, downloads = self.downloads, archive = self.archive, size = release.size
        let bottleURL: @Sendable () -> URL? = { [weak self] in self?.bottle?.url }
        let downloader: WineInstaller.Downloader = { _, file, progress in
            downloads.add()
            switch source.mode {
            case .good:
                try FileManager.default.copyItem(at: archive, to: file)
            case .wrongBytes:
                var data = try Data(contentsOf: archive)
                data[data.count / 2] ^= 0xFF
                try data.write(to: file)
            case .fails:
                throw URLError(.notConnectedToInternet)
            case .hangs:
                source.started.set()
                do { try await Task.sleep(for: .seconds(60)) } catch { source.cancelled.set(); throw error }
            case .trickles:
                source.started.set()
                FileManager.default.createFile(atPath: file.path, contents: Data())
                let handle = try FileHandle(forWritingTo: file)
                do {
                    for i in 0..<10_000 {
                        try await Task.sleep(for: .milliseconds(40))
                        try handle.write(contentsOf: Data([1]))
                        progress(Int64(i + 1))
                    }
                } catch { source.cancelled.set(); throw error }
            case .oversized:
                progress(size + 1)
                try await Task.sleep(for: .seconds(3))   // cancelled at once if the size limit works
                try FileManager.default.copyItem(at: archive, to: file)   // a good file, so only the limit can stop it
            case .slowFail:
                source.started.set()
                try await Task.sleep(for: .seconds(4))
                throw URLError(.timedOut)
            case .linksDuringDownload:
                if let b = bottleURL() {
                    let link = b.appendingPathComponent("dosdevices/d:").path
                    symlink("/", link)
                    try await Task.sleep(for: .milliseconds(800))
                    if lstatMode(link) != nil { source.linkSurvived.set(); unlink(link) }
                }
                try FileManager.default.copyItem(at: archive, to: file)
            case .locksDuringDownload:
                if let b = bottleURL() {
                    let devices = b.appendingPathComponent("dosdevices").path
                    let link = devices + "/d:"
                    for _ in 0..<200 {
                        symlink("/", link)
                        chmod(devices, 0o500)
                        if lstatMode(link) != nil { break }
                        chmod(devices, 0o700)
                    }
                    try await Task.sleep(for: .milliseconds(800))
                    chmod(devices, 0o700)
                    unlink(link)
                }
                try FileManager.default.copyItem(at: archive, to: file)
            }
            progress(1)
        }
        if let url = realServer {
            let local = DirectX11Release(url: url, size: release.size, sha256: release.sha256, folder: release.folder, files: release.files)
            return DirectX11Setup(release: local, cacheFolder: cache, games: games, downloader: { url, file, progress in
                downloads.add()
                try await WineInstaller.fetch(url, to: file, progress: progress, requireHTTPS: false)
            }, downloadLimit: downloadLimit)
        }
        return DirectX11Setup(release: release, cacheFolder: cache, games: games, downloader: downloader,
                              downloadLimit: downloadLimit)
    }

    func store(timings: SteamTimings? = nil, games: [String] = DirectX11Setup.games) -> SteamStore {
        SteamStore(runner: env.box.runner(inUseCheck: .seconds(30)), bottles: env.bottles, helper: env.helperURL,
                   downloader: SteamEnv.goodDownload, timings: timings ?? env.timings, userName: "tester",
                   knownHelpers: [], directX11: setup(games: games))
    }

    /// A bottle with Steam and the fix, and Wine's two system folders.
    func steamBottle() throws -> Bottle {
        let b = try env.readySteam()
        for folder in ["system32", "syswow64"] {
            try fm.createDirectory(at: b.url.appendingPathComponent("drive_c/windows/\(folder)"), withIntermediateDirectories: true)
        }
        bottle = b
        return b
    }

    func dll(_ b: Bottle, _ folder: String, _ name: String) -> Data? {
        try? Data(contentsOf: b.url.appendingPathComponent("drive_c/windows/\(folder)/\(name)"))
    }

    var allInstalled: (Bottle) -> Bool {
        { b in Self.names.allSatisfy { self.dll(b, $0.1, $0.2) == self.contents["\(Self.folder)/\($0.0)/\($0.2)"] } }
    }

    func regAdds() -> [[String]] { env.calls().filter { $0.first == "reg" } }
    var regOrder: [String] { env.box.text(env.base.appendingPathComponent("regorder")).split(separator: "\n").map(String.init) }

    /// Opens Steam, checks the steps it reported, lets Steam end.
    @discardableResult
    func openAndClose(_ store: SteamStore) async throws -> [SteamProgress] {
        let steps = Steps()
        let session = try await store.open { steps.add($0) }
        try await Task.sleep(for: .milliseconds(1100))   // Steam must run longer than `quickEnd` to end cleanly
        await env.endSteam()
        _ = await session.result()
        return steps.all
    }

    func log() -> String {
        let files = (try? fm.contentsOfDirectory(atPath: env.box.logs.path)) ?? []
        return files.map { env.box.text(env.box.logs.appendingPathComponent($0)) }.joined()
    }

    var workFolders: [String] {
        ((try? fm.contentsOfDirectory(atPath: cache.path)) ?? []).filter { $0.hasPrefix(".dxvk-download-") }
    }
}

@Suite(.serialized) struct SteamDirectX11Tests {
    static let nativeAdds: [[String]] = {
        func add(_ key: String, _ name: String, _ data: String) -> [String] {
            ["reg", "add", key, "/v", name, "/t", "REG_SZ", "/d", data, "/f"]
        }
        let app = #"HKCU\Software\Wine\AppDefaults\PummelParty.exe\DllOverrides"#
        let all = #"HKCU\Software\Wine\DllOverrides"#
        return [add(app, "d3d11", "native"), add(app, "d3d10core", "native"),
                add(all, "d3d11", "builtin"), add(all, "d3d10core", "builtin")]
    }()

    @Test func aNewSetupDoesNotRunTheStepAndTheFirstOpenAfterItDoes() async throws {
        let dx = try DXEnv()
        try dx.env.flag("downloads-webhelper")
        dx.source.mode = .hangs   // would hold a setup that ran the step
        let steps = Steps()
        let result = try await dx.store().setUp { steps.add($0) }
        #expect(steps.all == [.downloading, .preparing, .applyingFixes, .installing, .updating, .applyingFixes])
        #expect(dx.downloads.value == 0 && !dx.regAdds().contains { $0.contains("native") }
                && dx.dll(result.bottle, "system32", "d3d11.dll") == nil)
        #expect(!dx.env.box.exists(result.bottle.url.appendingPathComponent(".dombay-setup-unfinished")))
        #expect(try dx.store().isSetUp())
        // The open that follows the setup does it.
        dx.source.mode = .good
        try await dx.openAndClose(dx.store())
        #expect(dx.allInstalled(result.bottle) && dx.regAdds().suffix(4) == Self.nativeAdds && dx.downloads.value == 1)
        #expect(dx.env.box.exists(dx.cache.appendingPathComponent("dxvk-test.tar.gz")) && dx.workFolders.isEmpty)
    }

    @Test func anExistingBottleGainsTheFixWhenSteamIsOpened() async throws {
        let dx = try DXEnv()
        let b = try dx.steamBottle()
        let steps = try await dx.openAndClose(dx.store())
        #expect(steps == [.settingUpDirectX11])
        #expect(dx.allInstalled(b))
        // The registry first got its values, then Steam was started.
        #expect(dx.env.calls() == Self.nativeAdds + [[dx.env.steamExe]])
        // Only the four files: Wine's own dxgi.dll stays, and no configuration file arrives.
        #expect(dx.dll(b, "system32", "dxgi.dll") == nil && dx.dll(b, "syswow64", "dxgi.dll") == nil)
        #expect(!dx.env.box.exists(b.url.appendingPathComponent("drive_c/windows/system32/dxvk.conf")))
        let kept = (try? dx.fm.contentsOfDirectory(atPath: b.url.appendingPathComponent("drive_c/windows/system32").path)) ?? []
        #expect(kept.sorted() == ["d3d10core.dll", "d3d11.dll"])
        #expect(!dx.env.calls().flatMap { $0 }.contains { $0.lowercased().contains("async") || $0.contains("DXVK") })
    }

    @Test func aSecondOpenNeedsNoDownloadAndStartsNoWineForTheRegistry() async throws {
        let dx = try DXEnv()
        let b = try dx.steamBottle()
        let store = dx.store()
        try await dx.openAndClose(store)
        #expect(dx.downloads.value == 1)
        let inode = { () -> UInt64 in var s = stat(); stat(b.url.appendingPathComponent("drive_c/windows/system32/d3d11.dll").path, &s); return UInt64(s.st_ino) }
        let before = inode()
        let steps = try await dx.openAndClose(store)
        #expect(steps.isEmpty)
        #expect(dx.downloads.value == 1)
        #expect(dx.regAdds().count == 4)                  // none new
        #expect(dx.env.started([dx.env.steamExe]) == 2)
        #expect(inode() == before)                         // the files were not rewritten
    }

    @Test func aBottleWithTheFilesButWithoutTheRegistryOnlyGetsTheRegistry() async throws {
        let dx = try DXEnv()
        let b = try dx.steamBottle()
        for (arch, target, name) in DXEnv.names {
            try dx.contents["\(DXEnv.folder)/\(arch)/\(name)"]!.write(to: b.url.appendingPathComponent("drive_c/windows/\(target)/\(name)"))
        }
        // Part of the registry is there already (as Wine saves it), part is wrong.
        let reg = """
        WINE REGISTRY Version 2

        [Software\\\\Wine\\\\AppDefaults\\\\PummelParty.exe\\\\DllOverrides] 1700000000
        "d3d11"="native"
        "d3d10core"="builtin"

        [Software\\\\Wine\\\\DllOverrides] 1700000000
        "D3D11"="builtin"
        "d3d10core"=dword:00000001

        """
        try Data(reg.utf8).write(to: b.url.appendingPathComponent("user.reg"))
        let steps = try await dx.openAndClose(dx.store())
        #expect(steps == [.settingUpDirectX11])
        #expect(dx.downloads.value == 0)
        #expect(dx.regAdds() == [Self.nativeAdds[1], Self.nativeAdds[3]])
    }

    @Test func aWrongChecksumIsNeverUsedAndSteamStillOpens() async throws {
        let dx = try DXEnv()
        let b = try dx.steamBottle()
        dx.source.mode = .wrongBytes
        let store = dx.store()
        let steps = try await dx.openAndClose(store)
        #expect(steps == [.settingUpDirectX11])
        #expect(dx.env.started([dx.env.steamExe]) == 1)
        #expect(dx.dll(b, "system32", "d3d11.dll") == nil)
        #expect(dx.regAdds().isEmpty)
        #expect(!dx.env.box.exists(dx.cache.appendingPathComponent("dxvk-test.tar.gz")))
        #expect(dx.workFolders.isEmpty)
        #expect(dx.log().contains("DirectX 11 for Pummel Party could not be set up"))
        // The next open tries again and now succeeds.
        dx.source.mode = .good
        try await dx.openAndClose(store)
        #expect(dx.downloads.value == 2 && dx.allInstalled(b) && dx.regAdds() == Self.nativeAdds)
    }

    @Test func aKeptCopyWithTheWrongChecksumIsDroppedAndDownloadedAgain() async throws {
        let dx = try DXEnv()
        let b = try dx.steamBottle()
        let store = dx.store()
        try await dx.openAndClose(store)
        let kept = dx.cache.appendingPathComponent("dxvk-test.tar.gz")
        var bytes = try Data(contentsOf: kept)
        bytes[10] ^= 0xFF
        try bytes.write(to: kept)
        try FileManager.default.removeItem(at: b.url.appendingPathComponent("drive_c/windows/syswow64/d3d11.dll"))
        try await dx.openAndClose(store)
        #expect(dx.downloads.value == 2)
        #expect(try Data(contentsOf: kept) == Data(contentsOf: dx.archive))
        #expect(dx.allInstalled(b))
    }

    @Test func aFailedDownloadStillOpensSteamAndIsTriedAgainNextTime() async throws {
        let dx = try DXEnv()
        let b = try dx.steamBottle()
        dx.source.mode = .fails
        let store = dx.store()
        let steps = try await dx.openAndClose(store)
        #expect(steps == [.settingUpDirectX11])
        #expect(dx.env.started([dx.env.steamExe]) == 1)
        #expect(dx.regAdds().isEmpty && dx.dll(b, "system32", "d3d11.dll") == nil)
        #expect(dx.log().contains("could not be set up"))
        dx.source.mode = .good
        try await dx.openAndClose(store)
        #expect(dx.allInstalled(b) && dx.regAdds() == Self.nativeAdds)
    }

    @Test func aFailedRegistryWriteStillOpensSteamAndIsTriedAgain() async throws {
        let dx = try DXEnv()
        let b = try dx.steamBottle()
        try dx.env.box.dir(dx.env.base)
        let flag = dx.env.base.appendingPathComponent("dx-reg-fails")
        dx.fm.createFile(atPath: flag.path, contents: Data())
        let store = dx.store()
        try await dx.openAndClose(store)
        #expect(dx.env.started([dx.env.steamExe]) == 1)
        #expect(dx.allInstalled(b))
        #expect(dx.log().contains("could not be set up"))
        try dx.fm.removeItem(at: flag)
        try await dx.openAndClose(store)
        #expect(dx.downloads.value == 1)   // the files were already there
        let saved = UserRegistry.read(b)
        #expect(saved?[#"software\wine\appdefaults\pummelparty.exe\dlloverrides"#] == ["d3d11": "native", "d3d10core": "native"])
        #expect(saved?[#"software\wine\dlloverrides"#] == ["d3d11": "builtin", "d3d10core": "builtin"])
        #expect(dx.setup().missingRegistry(in: b).isEmpty)
    }

    @Test func aReplacedOrMissingFileIsRepairedWithoutADownload() async throws {
        let dx = try DXEnv()
        let b = try dx.steamBottle()
        let store = dx.store()
        try await dx.openAndClose(store)
        try Data("not dxvk".utf8).write(to: b.url.appendingPathComponent("drive_c/windows/system32/d3d11.dll"))
        try FileManager.default.removeItem(at: b.url.appendingPathComponent("drive_c/windows/syswow64/d3d10core.dll"))
        let steps = try await dx.openAndClose(store)
        #expect(steps == [.settingUpDirectX11])
        #expect(dx.allInstalled(b))
        #expect(dx.downloads.value == 1)      // the kept copy was used
        #expect(dx.regAdds().count == 4)      // the registry was still right
        #expect(dx.env.started([dx.env.steamExe]) == 2)
    }

    @Test func theFilesAreInTheBottleBeforeAnyRegistryValue() async throws {
        let dx = try DXEnv()
        _ = try dx.steamBottle()
        try await dx.openAndClose(dx.store())
        #expect(dx.regOrder == ["yyyy", "yyyy", "yyyy", "yyyy"])
    }

    @Test func noRegistryValueIsWrittenWhenTheFilesCannotBePutInPlace() async throws {
        let dx = try DXEnv()
        let b = try dx.steamBottle()
        dx.source.mode = .fails
        try await dx.openAndClose(dx.store())
        #expect(dx.regAdds().isEmpty)
        #expect(!dx.env.box.exists(b.url.appendingPathComponent("user.reg")))
    }

    @Test func aLinkInPlaceOfAFileIsRefusedAndNothingOutsideIsTouched() async throws {
        let dx = try DXEnv()
        let b = try dx.steamBottle()
        let outside = dx.env.box.outside.appendingPathComponent("precious.dll")
        try Data("precious".utf8).write(to: outside)
        try dx.env.box.link(b.url.appendingPathComponent("drive_c/windows/system32/d3d11.dll"), to: outside.path)
        try await dx.openAndClose(dx.store())
        #expect(try Data(contentsOf: outside) == Data("precious".utf8))
        #expect(dx.env.box.isLink(b.url.appendingPathComponent("drive_c/windows/system32/d3d11.dll")))
        #expect(dx.regAdds().isEmpty)
        #expect(dx.env.started([dx.env.steamExe]) == 1)
        #expect(dx.log().contains("could not be set up"))
    }

    @Test func aLinkInPlaceOfAFolderIsRefusedAndNothingOutsideIsTouched() async throws {
        let dx = try DXEnv()
        let b = try dx.steamBottle()
        let outside = dx.env.box.outside.appendingPathComponent("elsewhere", isDirectory: true)
        try dx.env.box.dir(outside)
        let folder = b.url.appendingPathComponent("drive_c/windows/syswow64")
        try dx.fm.removeItem(at: folder)
        try dx.env.box.link(folder, to: outside.path)
        try await dx.openAndClose(dx.store())
        #expect(((try? dx.fm.contentsOfDirectory(atPath: outside.path)) ?? []).isEmpty)
        #expect(dx.regAdds().isEmpty)
        #expect(dx.env.started([dx.env.steamExe]) == 1)
    }

    @Test func aSteamThatIsAlreadyRunningIsTakenOverWithoutTouchingDirectX11() async throws {
        let dx = try DXEnv()
        let b = try dx.steamBottle()
        try await dx.env.startFake("steam.sh", in: b)
        let steps = Steps()
        let session = try await dx.store().open { steps.add($0) }
        #expect(steps.all.isEmpty)
        #expect(dx.downloads.value == 0 && dx.regAdds().isEmpty && dx.dll(b, "system32", "d3d11.dll") == nil)
        try await Task.sleep(for: .milliseconds(1100))
        await dx.env.endSteam()
        _ = await session.result()
        // The next ordinary open does it.
        let later = try await dx.openAndClose(dx.store())
        #expect(later.contains(.settingUpDirectX11) && dx.allInstalled(b))   // a taken-over Steam also leaves a repair
    }

    @Test func cancellingWhileDownloadingCancelsTheOpenAndStartsNothing() async throws {
        let dx = try DXEnv()
        let b = try dx.steamBottle()
        dx.source.mode = .hangs
        let store = dx.store()
        let opening = Task { try await store.open() }
        #expect(await dx.env.box.wait { dx.source.started.isSet })
        opening.cancel()
        await #expect(throws: CancellationError.self) { try await opening.value }
        #expect(dx.env.started([dx.env.steamExe]) == 0)
        #expect(dx.regAdds().isEmpty)
        #expect(await dx.env.box.wait { dx.workFolders.isEmpty })
        #expect(dx.source.cancelled.isSet)
        // The bottle that was there stays as it was.
        #expect(try SteamPaths.hasSteamExe(b) && !SteamPaths.isMarkedUnfinished(b))
        #expect(dx.env.read(b, "steamwebhelper.exe") == dx.env.padded(4000))
        // And a later open works.
        dx.source.mode = .good
        try await dx.openAndClose(store)
        #expect(dx.regAdds() == Self.nativeAdds)
    }

    @Test func anotherGameIsOneMoreLineOfData() async throws {
        let dx = try DXEnv()
        _ = try dx.steamBottle()
        try await dx.openAndClose(dx.store(games: ["PummelParty.exe", "Other.exe"]))
        #expect(dx.regAdds().count == 6)
        #expect(dx.regAdds().contains { $0[2] == #"HKCU\Software\Wine\AppDefaults\Other.exe\DllOverrides"# && $0[8] == "native" })
        #expect(DirectX11Setup.games == ["PummelParty.exe"])
    }

    @Test func withoutDirectX11ConfiguredNothingChanges() async throws {
        let env = try SteamEnv()
        _ = try env.readySteam()
        let session = try await env.store().open()
        await env.endSteam()
        _ = await session.result()
        #expect(env.calls() == [[env.steamExe]])
    }

    // MARK: Review findings

    @Test func aDriveLinkSecurityProblemInTheStepIsNotSwallowed() async throws {
        let dx = try DXEnv()
        let b = try dx.steamBottle()
        // A user folder replaced by a link to the Mac: the runner refuses to run, a security problem.
        let home = b.url.appendingPathComponent("drive_c/users/tester")
        try dx.fm.removeItem(at: home)
        try dx.env.box.link(home, to: dx.env.box.outside.path)
        await #expect(throws: WineError.self) { try await dx.store().open() }
        #expect(dx.env.started([dx.env.steamExe]) == 0)
    }

    @Test func aLiveSessionWithSteamClosedStillGetsTheStep() async throws {
        let dx = try DXEnv()
        let b = try dx.steamBottle()
        let store = dx.store()
        let first = try await store.open()
        try await Task.sleep(for: .milliseconds(1100))
        try await dx.env.startFake("game.sh", in: b, name: "game.exe")   // keeps the session alive
        await dx.env.endSteam()
        #expect(await dx.env.box.wait { !dx.env.running().contains("steam.exe") })
        #expect(!first.isFinished)
        try FileManager.default.removeItem(at: b.url.appendingPathComponent("drive_c/windows/system32/d3d11.dll"))
        let steps = Steps()
        let again = try await store.open { steps.add($0) }
        #expect(again === first)
        #expect(steps.all == [.settingUpDirectX11])
        #expect(dx.allInstalled(b))
        #expect(dx.downloads.value == 1)   // the kept copy
        await dx.env.endSteam()
        dx.env.killAll()
        _ = await first.result()
    }

    @Test func aFileWhoseChecksumIsWrongIsNotInstalledAndNothingElseIs() async throws {
        let dx = try DXEnv(corruptFile: 2)   // the third file is not what its pinned checksum says
        let b = try dx.steamBottle()
        try await dx.openAndClose(dx.store())
        for (_, target, name) in DXEnv.names { #expect(dx.dll(b, target, name) == nil) }
        #expect(dx.regAdds().isEmpty)
        #expect(dx.env.started([dx.env.steamExe]) == 1)
        #expect(dx.log().contains("could not be set up"))
    }

    @Test func theRegistryIsSavedBeforeSteamStarts() async throws {
        let dx = try DXEnv()
        _ = try dx.steamBottle()
        try await dx.openAndClose(dx.store())
        let events = dx.events
        let lastReg = try #require(events.lastIndex(of: "reg"))
        #expect(events[(lastReg + 1)...].prefix(2) == ["w", "steam"])
    }

    @Test func aWineServerThatDoesNotAnswerAfterTheRegistryWritesIsNoFailure() async throws {
        let dx = try DXEnv()
        let b = try dx.steamBottle()
        try dx.env.box.dir(dx.env.base)
        dx.fm.createFile(atPath: dx.env.base.appendingPathComponent("dx-w-hangs").path, contents: Data())
        var t = dx.env.timings
        t.registrySaveWait = .milliseconds(300)
        let started = ContinuousClock.now
        let steps = Steps()
        let session = try await dx.store(timings: t).open { steps.add($0) }
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(steps.all == [.settingUpDirectX11])
        #expect(dx.regAdds() == Self.nativeAdds && dx.allInstalled(b))
        #expect(!dx.log().contains("could not be set up"))
        try await Task.sleep(for: .milliseconds(1100))
        await dx.env.endSteam()
        _ = await session.result()
    }

    @Test func anOversizedDownloadIsStoppedAtOnce() async throws {
        let dx = try DXEnv()
        let b = try dx.steamBottle()
        dx.source.mode = .oversized
        try await dx.openAndClose(dx.store())
        #expect(dx.dll(b, "system32", "d3d11.dll") == nil && dx.regAdds().isEmpty)
        #expect(!dx.env.box.exists(dx.cache.appendingPathComponent("dxvk-test.tar.gz")))
        #expect(dx.log().contains("could not be set up"))
    }

    @Test(arguments: [Source.Mode.hangs, .trickles]) func aDownloadThatTakesTooLongIsCancelledAndSteamStillOpens(_ mode: Source.Mode) async throws {
        let dx = try DXEnv(downloadLimit: .milliseconds(600))
        let b = try dx.steamBottle()
        dx.source.mode = mode
        let started = ContinuousClock.now
        let store = dx.store()
        let steps = try await dx.openAndClose(store)
        #expect(steps == [.settingUpDirectX11])
        #expect(ContinuousClock.now - started < .seconds(8))
        #expect(dx.source.cancelled.isSet)             // the transfer itself was stopped
        #expect(dx.workFolders.isEmpty)                // and its partial file is gone
        #expect(!dx.env.box.exists(dx.cache.appendingPathComponent("dxvk-test.tar.gz")))
        #expect(dx.env.started([dx.env.steamExe]) == 1 && dx.regAdds().isEmpty && dx.dll(b, "system32", "d3d11.dll") == nil)
        let text = dx.log()
        #expect(text.contains("could not be set up: the download did not finish. Dombay will try again the next time you open Steam."))
        #expect(!text.contains("..") && !text.lowercased().contains("internet"))
        dx.source.mode = .good
        try await dx.openAndClose(store)
        #expect(dx.allInstalled(b))
    }

    @Test func aNotFoundAnswerIsLoggedWithTheInnerReasonOnly() async throws {
        let dx = try DXEnv()
        let b = try dx.steamBottle()
        let server = try LocalServer(size: 10, status: 404)
        defer { server.stop() }
        dx.realServer = server.url
        try await dx.openAndClose(dx.store())
        let text = dx.log()
        #expect(text.contains("Reason: DXVK could not be downloaded: the server answered with status 404."))
        #expect(!text.contains("Wine could not") && !text.contains("NSURLErrorDomain") && !text.lowercased().contains("internet"))
        #expect(dx.dll(b, "system32", "d3d11.dll") == nil && dx.workFolders.isEmpty)
    }

    @Test func anOversizedRealDownloadIsStoppedPromptly() async throws {
        let dx = try DXEnv()
        let b = try dx.steamBottle()
        let server = try LocalServer(size: 500_000_000, chunk: 50_000, pause: 0.02)
        defer { server.stop() }
        dx.realServer = server.url
        let started = ContinuousClock.now
        try await dx.openAndClose(dx.store())
        #expect(ContinuousClock.now - started < .seconds(15))   // far less than the 20-second limit plus Steam's start
        #expect(dx.dll(b, "system32", "d3d11.dll") == nil && dx.regAdds().isEmpty)
        #expect(dx.workFolders.isEmpty && !dx.env.box.exists(dx.cache.appendingPathComponent("dxvk-test.tar.gz")))
        #expect(dx.log().contains("the downloaded files were not the expected ones."))
    }

    @Test func theNoteAlsoGoesIntoTheLogOfTheNewSession() async throws {
        let dx = try DXEnv()
        _ = try dx.steamBottle()
        dx.source.mode = .fails
        let session = try await dx.store().open()
        #expect(dx.env.box.text(session.logFile).contains("DirectX 11 for Pummel Party could not be set up"))
        try await Task.sleep(for: .milliseconds(1100))
        await dx.env.endSteam()
        _ = await session.result()
    }

    @Test func aSessionThatEndsDuringTheDownloadDoesNotMakeASecondAttempt() async throws {
        let dx = try DXEnv()
        let b = try dx.steamBottle()
        let store = dx.store()
        let first = try await store.open()
        try await Task.sleep(for: .milliseconds(1100))
        try await dx.env.startFake("game.sh", in: b, name: "game.exe")
        await dx.env.endSteam()
        #expect(await dx.env.box.wait { !dx.env.running().contains("steam.exe") })
        try FileManager.default.removeItem(at: b.url.appendingPathComponent("drive_c/windows/system32/d3d11.dll"))
        try FileManager.default.removeItem(at: dx.cache.appendingPathComponent("dxvk-test.tar.gz"))
        dx.source.mode = .slowFail
        let opening = Task { try await store.open() }
        #expect(await dx.env.box.wait { dx.source.started.isSet })
        dx.env.killAll()                       // the last program ends, so the session ends during the download
        let second = try await opening.value
        #expect(second !== first)
        #expect(dx.downloads.value == 2)       // the first open's download and this one, not a third
        try await Task.sleep(for: .milliseconds(1100))
        await dx.env.endSteam()
        _ = await second.result()
    }

    @Test func linksToMacDisksAreRemovedWhileTheDownloadRuns() async throws {
        let dx = try DXEnv()
        _ = try dx.steamBottle()
        dx.source.mode = .linksDuringDownload
        try await dx.openAndClose(dx.store())
        #expect(!dx.source.linkSurvived.isSet)
    }

    @Test func aLinkThatCannotBeRemovedDuringTheDownloadIsReported() async throws {
        let dx = try DXEnv()
        _ = try dx.steamBottle()
        dx.source.mode = .locksDuringDownload
        let problems = Problems()
        let session = try await dx.store().open(onDriveLinkProblem: { problems.add($0) })
        #expect(!problems.all.isEmpty)
        try await Task.sleep(for: .milliseconds(1100))
        await dx.env.endSteam()
        _ = await session.result()
    }

    @Test func leftoverTemporaryFilesOfACrashAreRemovedButLinksAreNotFollowed() async throws {
        let dx = try DXEnv()
        let b = try dx.steamBottle()
        let outside = dx.env.box.outside.appendingPathComponent("precious")
        try Data("precious".utf8).write(to: outside)
        let w = b.url.appendingPathComponent("drive_c/windows")
        for folder in ["system32", "syswow64"] {
            try Data("x".utf8).write(to: w.appendingPathComponent("\(folder)/.dombay-dx11-AAA.tmp"))
            try Data("keep".utf8).write(to: w.appendingPathComponent("\(folder)/.dombay-dx11-AAA.txt"))
            try Data("keep".utf8).write(to: w.appendingPathComponent("\(folder)/other.tmp"))
        }
        try dx.env.box.link(w.appendingPathComponent("system32/.dombay-dx11-LINK.tmp"), to: outside.path)
        try await dx.openAndClose(dx.store())
        for folder in ["system32", "syswow64"] {
            #expect(!dx.env.box.exists(w.appendingPathComponent("\(folder)/.dombay-dx11-AAA.tmp")))
            #expect(dx.env.box.exists(w.appendingPathComponent("\(folder)/.dombay-dx11-AAA.txt")))
            #expect(dx.env.box.exists(w.appendingPathComponent("\(folder)/other.tmp")))
        }
        #expect(dx.env.box.isLink(w.appendingPathComponent("system32/.dombay-dx11-LINK.tmp")))
        #expect(try Data(contentsOf: outside) == Data("precious".utf8))
        #expect(dx.allInstalled(b))
    }

    // MARK: Pieces

    @Test func theRegistryFileIsReadStrictly() {
        let text = """
        WINE REGISTRY Version 2
        [Software\\\\Wine\\\\DllOverrides] 1
        #time=1d9
        "d3d11"="builtin"
        "a\\\\b"="c\\"d"
        "bad"="x" trailing
        "n"=dword:00000001
        "e"=str(2):"native"
        """
        let parsed = UserRegistry.parse(text)
        #expect(parsed[#"software\wine\dlloverrides"#] == ["d3d11": "builtin", #"a\b"#: #"c"d"#])
    }

    @Test func theReleaseIsTheTestedOne() {
        let r = DirectX11Release.current
        #expect(r.url.absoluteString == "https://github.com/Gcenx/DXVK-macOS/releases/download/v1.10.3-20230507-repack/dxvk-macOS-async-v1.10.3-20230507-repack.tar.gz")
        #expect(r.size == 2_793_443 && r.sha256 == "acd1520ad105d8ef124a09c8e11a259a5dc8bdc565ad18e0e52693f9807b2477")
        #expect(r.files.map { "\($0.archivePath)>\($0.target)" } == [
            "dxvk-macOS-async-v1.10.3-20230507-repack/x64/d3d11.dll>system32",
            "dxvk-macOS-async-v1.10.3-20230507-repack/x64/d3d10core.dll>system32",
            "dxvk-macOS-async-v1.10.3-20230507-repack/x32/d3d11.dll>syswow64",
            "dxvk-macOS-async-v1.10.3-20230507-repack/x32/d3d10core.dll>syswow64",
        ])
        #expect(r.files.map(\.sha256) == [
            "0ff0b0835dde29556bd01dfce7b1ae348d7f229cb1e1a37cc71ea1a028beeca4",
            "0fa08bba860c63e3abeeabfc96d0e7aa327411a975f8f23d2dc63594ef5f796e",
            "f79d417f675d00008375eb4ea2318af6fcd0b27971d604d3cf345a0dcfa998a0",
            "2277187a4e13fc2049fe28cb8dd05b34b48c68031c386c3597ba0e18b0c3d327",
        ])
    }
}
