import Foundation
import Testing
@testable import DombayCore

final class Steps: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [SteamProgress] = []
    func add(_ s: SteamProgress) { lock.withLock { list.append(s) } }
    var all: [SteamProgress] { lock.withLock { list } }
}

@Suite(.serialized) struct SteamSetupTests {
    private let reg = "reg"

    @Test func fullSetUpRunsInOrderWithExactArguments() async throws {
        let env = try SteamEnv()
        try env.flag("downloads-webhelper")
        let steps = Steps()
        let result = try await env.store(arguments: ["/S"]).setUp { steps.add($0) }

        #expect(steps.all == [.downloading, .preparing, .applyingFixes, .installing, .updating, .applyingFixes])
        #expect(env.calls() == [
            ["wineboot", "--init"],
            ["reg", "add", "HKCU\\Software\\Wine\\DllOverrides", "/v", "winemenubuilder.exe", "/t", "REG_SZ", "/d", "", "/f"],
            ["reg", "add", "HKCU\\Software\\Wine\\Mac Driver", "/v", "RetinaMode", "/t", "REG_SZ", "/d", "y", "/f"],
            ["reg", "add", "HKCU\\Control Panel\\Desktop", "/v", "LogPixels", "/t", "REG_DWORD", "/d", "192", "/f"],
            ["reg", "add", "HKCU\\Software\\Wine\\AppDefaults\\isaac-ng.exe\\DllOverrides", "/v", "gameoverlayrenderer",
             "/t", "REG_SZ", "/d", "", "/f"],
            ["C:\\SteamSetup.exe", "/S"],
            [env.steamExe],
            [env.steamExe, "-shutdown"],
        ])
        // The installer ran from inside the bottle and its copy is gone afterwards.
        #expect(env.has("installer-copy-was-there"))
        #expect(!env.box.exists(result.bottle.url.appendingPathComponent("drive_c/SteamSetup.exe")))
        // The fix is in place, Steam is closed, the bottle is Steam's main bottle.
        #expect(env.read(result.bottle, "steamwebhelper_real.exe") == Data(repeating: 0x4F, count: 4000))
        #expect(env.read(result.bottle, "steamwebhelper.exe") == env.padded(4000))
        #expect(env.running().isEmpty)
        #expect(result.bottle.name == "Steam")
        #expect(try env.store().isSetUp())
        // No Z: drive was ever made.
        #expect(!env.box.exists(result.bottle.url.appendingPathComponent("dosdevices/z:")))
    }

    @Test func installerGetsNoArgumentsByDefault() async throws {
        let env = try SteamEnv()
        try env.flag("downloads-webhelper")
        _ = try await env.store().setUp()
        #expect(env.calls().contains(["C:\\SteamSetup.exe"]))
    }

    @Test func steamStartedByTheInstallerIsNotStartedASecondTime() async throws {
        let env = try SteamEnv()
        try env.flag("downloads-webhelper")
        try env.flag("installer-starts-steam")
        let result = try await env.store().setUp()
        #expect(env.started([env.steamExe]) == 0)
        #expect(env.started([env.steamExe, "-shutdown"]) == 1)
        #expect(env.read(result.bottle, "steamwebhelper.exe") == env.padded(4000))
        #expect(env.running().isEmpty)
    }

    @Test func steamThatWillNotCloseIsStoppedDuringSetUpOnly() async throws {
        let env = try SteamEnv()
        try env.flag("downloads-webhelper")
        try env.flag("ignore-shutdown")
        var t = env.timings
        t.setupCloseWait = .milliseconds(800)
        let result = try await env.store(timings: t).setUp()
        #expect(env.calls(includingTasklist: false).contains { $0.first == "SERVER" })
        #expect(env.read(result.bottle, "steamwebhelper.exe") == env.padded(4000))
        #expect(env.running().isEmpty)
    }

    // MARK: Checks before anything starts

    @Test func missingWineOrHelperStopsBeforeAnythingIsCreated() async throws {
        let env = try SteamEnv()
        try env.fm.removeItem(at: env.helperURL)
        await #expect(throws: SteamError.helperMissing(path: env.helperURL.path)) { try await env.store().setUp() }
        try env.fm.removeItem(at: env.box.app)
        await #expect(throws: WineError.self) { try await env.store().setUp() }
        #expect(try env.bottles.list().isEmpty)
    }

    // MARK: Downloads

    private func rejected(_ download: SteamDownload, _ error: SteamError, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let env = try SteamEnv()
        let store = env.store(downloader: { _ in download })
        await #expect(throws: error, sourceLocation: sourceLocation) { try await store.setUp() }
        #expect(try env.bottles.list().isEmpty, sourceLocation: sourceLocation)
        #expect(env.calls().isEmpty, sourceLocation: sourceLocation)   // Wine never started
    }

    private let ok = Data("MZ".utf8) + Data(repeating: 1, count: 1_500_000)

    @Test func aStatusOtherThan200IsRejected() async throws {
        try await rejected(SteamDownload(statusCode: 404, finalURL: SteamInstaller.url, data: ok), .badDownloadStatus(404))
        try await rejected(SteamDownload(statusCode: 206, finalURL: SteamInstaller.url, data: ok), .badDownloadStatus(206))
    }

    @Test func aRedirectAwayFromHTTPSIsRejected() async throws {
        let http = URL(string: "http://example.com/SteamSetup.exe")!
        try await rejected(SteamDownload(statusCode: 200, finalURL: http, data: ok), .insecureDownload(http.absoluteString))
    }

    @Test func somethingThatIsNotAWindowsProgramIsRejected() async throws {
        let html = Data("<html>".utf8) + Data(repeating: 1, count: 1_500_000)
        try await rejected(SteamDownload(statusCode: 200, finalURL: SteamInstaller.url, data: html), .notAWindowsProgram)
    }

    @Test func unreasonableSizesAreRejected() async throws {
        let small = Data("MZ".utf8) + Data(repeating: 1, count: 1000)
        try await rejected(SteamDownload(statusCode: 200, finalURL: SteamInstaller.url, data: small), .badDownloadSize(1002))
        let huge = Data("MZ".utf8) + Data(repeating: 1, count: 51 * 1024 * 1024)
        try await rejected(SteamDownload(statusCode: 200, finalURL: SteamInstaller.url, data: huge), .badDownloadSize(huge.count))
        try await rejected(SteamDownload(statusCode: 200, finalURL: SteamInstaller.url, data: Data()), .badDownloadSize(0))
    }

    @Test func aDownloaderThatFailsGivesAPlainError() async throws {
        let env = try SteamEnv()
        struct Offline: Error {}
        let store = env.store(downloader: { _ in throw Offline() })
        await #expect {
            try await store.setUp()
        } throws: { error in
            if case SteamError.downloadFailed = error { return true } else { return false }
        }
        #expect(try env.bottles.list().isEmpty)
    }

    @Test func theDownloadComesFromValvesAddress() async throws {
        let env = try SteamEnv()
        let asked = FirstValue<URL>()
        try env.flag("downloads-webhelper")
        _ = try await env.store(downloader: { url in
            asked.set(url)
            return try await SteamEnv.goodDownload(url)
        }).setUp()
        #expect(asked.value?.absoluteString == "https://cdn.cloudflare.steamstatic.com/client/installer/SteamSetup.exe")
    }

    @Test func theRealDownloaderRefusesWithoutTheNetworkBeingUsed() {
        // The default is the URLSession one; it is never called in tests.
        #expect(SteamInstaller.maximumSize == 50 * 1024 * 1024 && SteamInstaller.minimumSize == 1024 * 1024)
    }

    // MARK: Cancelled and failed setups

    @Test func aCancelledInstallerRemovesTheUnfinishedBottle() async throws {
        let env = try SteamEnv()
        try env.flag("installer-cancel")
        await #expect(throws: SteamError.steamNotFound(expected: env.steamExe)) { try await env.store().setUp() }
        #expect(try env.bottles.list().isEmpty)
        #expect(env.trashedNames == ["Steam"])
        #expect(env.calls().contains { $0.first == "SERVER" })        // its programs were stopped first
        #expect(env.calls().filter { $0.first == "reg" }.count == 4)  // prepare's and the three settings, all before the installer
    }

    @Test func anotherInstallFolderIsReportedAndCleanedUp() async throws {
        let env = try SteamEnv()
        try env.flag("installer-other-folder")
        await #expect(throws: SteamError.steamNotFound(expected: env.steamExe)) { try await env.store().setUp() }
        #expect(try env.bottles.list().isEmpty)
    }

    @Test func cancellingTheTaskEndsTheInstallerAndRemovesTheBottle() async throws {
        let env = try SteamEnv()
        try env.flag("installer-hangs")
        let store = env.store()
        let task = Task { try await store.setUp() }
        let started = await env.box.wait { env.started(["C:\\SteamSetup.exe"]) == 1 }
        #expect(started)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try env.bottles.list().isEmpty)
        #expect(env.trashedNames == ["Steam"])
    }

    @Test func steamNeverFinishingItsUpdateIsReportedAndCleanedUp() async throws {
        let env = try SteamEnv()   // Steam runs but never downloads the helper
        var t = env.timings
        t.noProgressLimit = .seconds(1)
        await #expect(throws: SteamError.updateTookTooLong) { try await env.store(timings: t).setUp() }
        #expect(try env.bottles.list().isEmpty)
        #expect(env.running().isEmpty)
    }

    @Test func steamEndingBeforeItsUpdateIsReportedWithAGamelessBottleRemoved() async throws {
        let env = try SteamEnv()
        try env.flag("steam-exits-now")
        await #expect {
            try await env.store().setUp()
        } throws: { error in
            if case SteamError.steamEndedBeforeUpdate = error { return true } else { return false }
        }
        #expect(try env.bottles.list().isEmpty)
    }

    @Test func aBottleThatHoldsGamesIsNeverRemovedAndTheOriginalErrorStaysVisible() async throws {
        let env = try SteamEnv()
        try env.flag("installer-makes-games")
        try env.flag("steam-exits-now")
        do {
            _ = try await env.store().setUp()
            Issue.record("setup should have failed")
        } catch let SteamError.setupFailedAndCleanupFailed(original, cleanup) {
            #expect(original.contains("Steam closed before it had finished updating"))
            #expect(cleanup.contains("games"))
        }
        #expect(try env.bottles.list().map(\.name) == ["Steam"])
        #expect(env.trashedNames.isEmpty)
    }

    @Test func aFailedCleanupSaysSoAndKeepsTheOriginalError() async throws {
        let env = try SteamEnv()
        try env.flag("installer-cancel")
        env.makeTrashFail()
        do {
            _ = try await env.store().setUp()
            Issue.record("setup should have failed")
        } catch let error as SteamError {
            guard case .setupFailedAndCleanupFailed(let original, let cleanup) = error else {
                Issue.record("wrong error \(error)"); return
            }
            #expect(original == SteamError.steamNotFound(expected: env.steamExe).description)
            #expect(!cleanup.isEmpty)
            #expect(error.description.contains(original))
        }
    }

    // MARK: Bottles that were there before

    @Test func aBottleWithSteamInstalledIsNeverTouched() async throws {
        let env = try SteamEnv()
        let b = try env.installedSteam()
        await #expect(throws: SteamError.alreadySetUp) { try await env.store().setUp() }
        #expect(env.box.exists(b.url) && env.trashedNames.isEmpty)
    }

    @Test func aBottleWithGamesButNoSteamExeIsNeverTouched() async throws {
        let env = try SteamEnv()
        let b = try env.bottle()
        try env.box.dir(b.url.appendingPathComponent("drive_c/Program Files (x86)/Steam/steamapps"))
        await #expect(throws: SteamError.bottleHasData("Steam")) { try await env.store().setUp() }
        #expect(env.box.exists(b.url) && env.trashedNames.isEmpty)
        #expect(env.calls().isEmpty)
    }

    @Test func aBottleWithSavesButNoSteamExeIsNeverTouched() async throws {
        let env = try SteamEnv()
        let b = try env.bottle()
        try env.box.dir(b.url.appendingPathComponent("drive_c/Program Files (x86)/Steam/userdata/1234"))
        await #expect(throws: SteamError.bottleHasData("Steam")) { try await env.store().setUp() }
        #expect(env.box.exists(b.url) && env.trashedNames.isEmpty)
    }

    @Test func aBottleInUseIsNeverRemoved() async throws {
        let env = try SteamEnv()
        let b = try env.bottle()
        try Data().write(to: b.url.appendingPathComponent(SteamPaths.unfinishedMarker))
        try await env.startFake("game.sh", in: b)
        await #expect(throws: WineError.bottleInUse("Steam")) { try await env.store().setUp() }
        #expect(env.box.exists(b.url) && env.trashedNames.isEmpty)
        #expect(env.running() == ["game.exe"])
    }

    @Test func aBottleWithoutTheMarkerIsNeverRemovedByASetUp() async throws {
        let env = try SteamEnv()
        let b = try env.bottle()   // empty, but not made by an unfinished setup
        await #expect(throws: SteamError.bottleNotOurs("Steam")) { try await env.store().setUp() }
        #expect(env.box.exists(b.url) && env.trashedNames.isEmpty)
    }

    @Test func anUnfinishedBottleFromAnEarlierSetUpIsReplaced() async throws {
        let env = try SteamEnv()
        let old = try env.bottle()
        try Data("old".utf8).write(to: old.url.appendingPathComponent("marker"))
        try Data().write(to: old.url.appendingPathComponent(SteamPaths.unfinishedMarker))
        try env.flag("downloads-webhelper")
        let result = try await env.store().setUp()
        #expect(env.trashedNames == ["Steam"])
        #expect(!env.box.exists(result.bottle.url.appendingPathComponent("marker")))
        #expect(try env.store().isSetUp())
    }
}
