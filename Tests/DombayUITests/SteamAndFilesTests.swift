@testable import DombayCore
@testable import DombayUI
import Foundation
import Testing

/// A temporary folder, removed at the end.
private final class Folder {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("dombay-ui-\(UUID().uuidString)")
    init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }
    func write(_ text: String, _ name: String, age: TimeInterval = 0) throws -> URL {
        let file = url.appendingPathComponent(name)
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: file.path)
        return file
    }
}

private final class TitleLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ t: String) { lock.withLock { items.append(t) } }
    var all: [String] { lock.withLock { items } }
}

struct SteamGameStoreTests {
    private func store(_ folder: Folder) throws -> SteamGameStore {
        let folders = try AppFolders(environment: [AppFolders.variable: folder.url.path])
        return SteamGameStore(folders: folders, helper: folder.url.appendingPathComponent("webhelper.exe"))
    }

    @Test func missingWineSaysWhereToPutIt() throws {
        let folder = try Folder(), store = try store(folder)
        #expect(try store.isSetUp() == false)   // not a failure: setting up downloads it
        let failure = store.failure(for: WineError.wineMissing(path: "x"))
        #expect(failure.title == "Wine is missing")
        #expect(failure.message.contains("Wine Stable.app"))
        #expect(failure.message.hasSuffix(folder.url.path + "/Wine"))
        let rosetta = store.failure(for: WineInstallError.rosettaMissing)
        #expect(rosetta.title == "Rosetta is missing" && rosetta.message.contains("softwareupdate --install-rosetta"))
        #expect(SteamGameStore.stage(for: .downloading(doneBytes: 50_000_000, totalBytes: 200_000_000)).progress
                == StoreProgress(fraction: 0.25, text: "25% (50 of 200 MB)"))
    }

    @Test func openingWithoutWineFetchesItFirstAndLeavesSteamDataAlone() async throws {
        let folder = try Folder()
        let folders = try AppFolders(environment: [AppFolders.variable: folder.url.path])
        // A Steam bottle that exists, with its Steam program and a save-like file.
        let bottle = try BottleManager(bottlesFolder: folders.bottles).create(name: "Steam")
        let steam = bottle.url.appendingPathComponent("drive_c/Program Files (x86)/Steam")
        let save = steam.appendingPathComponent("userdata/1/save.dat")
        try FileManager.default.createDirectory(at: save.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("my save".utf8).write(to: save)
        try Data("steam".utf8).write(to: steam.appendingPathComponent("steam.exe"))
        // A "download" that supplies a tiny archive with a Wine that does nothing.
        let source = folder.url.appendingPathComponent("src/Wine Stable.app/Contents/Resources/wine/bin")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        for name in ["wine", "wineserver"] {
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: source.appendingPathComponent(name))
            chmod(source.appendingPathComponent(name).path, 0o755)
        }
        let archive = folder.url.appendingPathComponent("wine.tar.xz")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-cJf", archive.path, "-C", folder.url.appendingPathComponent("src").path, "Wine Stable.app"]
        try tar.run(); tar.waitUntilExit()
        let release = WineRelease(url: URL(string: "https://example.invalid/w")!, size: 10,
                                  sha256: try WineInstaller.sha256(of: archive), appName: "Wine Stable.app")
        let installer = WineInstaller(install: folders.wine, release: release,
                                      downloader: { _, to, progress in progress(5); try FileManager.default.copyItem(at: archive, to: to) },
                                      hasRosetta: { true }, freeBytes: { _ in 1 << 40 })
        let store = SteamGameStore(folders: folders, helper: folder.url.appendingPathComponent("none.exe"), wineInstaller: installer)
        #expect(try store.isSetUp() == true)   // a missing Wine does not make the home page fail
        let titles = TitleLog()
        do { _ = try await store.open(events: StoreEvents(stage: { titles.add($0.title) })) } catch {
            // This fake Steam cannot really open; only that Wine was no obstacle matters here.
            #expect(!(error is WineError) && !(error is WineInstallError), "\(error)")
        }
        try folders.wine.validate()
        #expect(titles.all.first == "Downloading Wine…")
        #expect(try Data(contentsOf: save) == Data("my save".utf8))
        #expect(try Data(contentsOf: steam.appendingPathComponent("steam.exe")) == Data("steam".utf8))
    }

    @Test func missingWineDoesNotPreventQuitting() async throws {
        let folder = try Folder()
        #expect(try await store(folder).close(timeout: .seconds(1), onMacAccess: { _ in }) == .finished)
    }

    @Test func errorsKeepTheirLog() throws {
        let store = try store(Folder()), log = URL(fileURLWithPath: "/tmp/wine.log")
        #expect(store.failure(for: SteamError.prepareFailed(logFile: log)).logFile == log)
        let other = store.failure(for: SteamError.updateTookTooLong)
        #expect(other.logFile == nil)
        #expect(other.message == SteamError.updateTookTooLong.description)
    }

    @Test func repairingIsNamed() {
        #expect(SteamGameStore.stage(for: .repairing).title == "Repairing Steam…")
        #expect(SteamGameStore.stage(for: .settingUpDirectX11).title == "Setting up DirectX 11…")
        #expect(SteamGameStore.stage(for: .settingUpDirectX11).progress == nil)
        let download = SteamGameStore.stage(for: .downloadingUpdate(doneKB: 168_000, totalKB: 336_000))
        #expect(download.progress == StoreProgress(fraction: 0.5, text: "Downloading: 50% (168 of 336 MB)"))
        #expect(download.title == SteamGameStore.stage(for: .updating).title)
        #expect(SteamGameStore.stage(for: .updating).progress == nil)   // never an invented figure
    }
}

struct AppFoldersTests {
    @Test func normallyUsesApplicationSupport() throws {
        let folders = try AppFolders(environment: [:])
        #expect(folders.bottles == BottleManager.productionBottlesFolder)
        #expect(folders.logs == WineRunner.productionLogsFolder)
        #expect(folders.downloads.path.hasSuffix("/Library/Application Support/Dombay/Downloads"))
        #expect(folders.wine == .production)
    }

    @Test func developmentFolderMovesEverything() throws {
        let folders = try AppFolders(environment: [AppFolders.variable: "/tmp/dev"])
        #expect(folders.bottles.path == "/tmp/dev/Bottles")
        #expect(folders.logs.path == "/tmp/dev/Logs")
        #expect(folders.downloads.path == "/tmp/dev/Downloads")
        #expect(folders.wine.appURL.path == "/tmp/dev/Wine/Wine Stable.app")
    }

    @Test(arguments: ["", "dev", "~/dev"]) func aBadFolderIsRefused(_ path: String) {
        #expect(throws: AppFolders.InvalidFolder.self) { try AppFolders(environment: [AppFolders.variable: path]) }
    }
}

@MainActor
struct LogModelTests {
    @Test func listsNewestFirstAndOnlyLogs() throws {
        let folder = try Folder()
        let old = try folder.write("old", "wine-1.log", age: 100)
        let new = try folder.write("new", "wine-2.log")
        _ = try folder.write("x", "other.txt")
        try FileManager.default.createDirectory(at: folder.url.appendingPathComponent("wine-3.log"), withIntermediateDirectories: true)
        #expect(LogModel.list(folder.url).map(\.url.lastPathComponent) == [new, old].map(\.lastPathComponent))
    }

    @Test func showsTheLogOfTheFailureElseTheNewest() async throws {
        let folder = try Folder()
        let old = try folder.write("old", "wine-1.log", age: 100)
        _ = try folder.write("new", "wine-2.log")
        let model = LogModel(folder: folder.url)
        model.show(old)
        #expect(await eventually { model.content == .text("old", isPartial: false) })
        model.show()
        #expect(await eventually { model.content == .text("new", isPartial: false) })
    }

    @Test func noLogs() throws {
        let model = LogModel(folder: try Folder().url)
        model.show()
        #expect(model.content == .noLogs)
    }

    @Test func longLogsShowTheirEnd() throws {
        let folder = try Folder()
        let file = try folder.write("0123456789", "wine-1.log")
        #expect(LogModel.read(file, limit: 4) == .text("6789", isPartial: true))
    }
}
