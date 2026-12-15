import DombayCore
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

struct SteamGameStoreTests {
    private func store(_ folder: Folder) throws -> SteamGameStore {
        let folders = try AppFolders(environment: [AppFolders.variable: folder.url.path])
        return SteamGameStore(folders: folders, helper: folder.url.appendingPathComponent("webhelper.exe"))
    }

    @Test func missingWineSaysWhereToPutIt() throws {
        let folder = try Folder(), store = try store(folder)
        do {
            _ = try store.isSetUp()
            Issue.record("Wine should be missing")
        } catch {
            let failure = store.failure(for: error)
            #expect(failure.title == "Wine is missing")
            #expect(failure.message.contains("Wine Stable.app"))
            #expect(failure.message.hasSuffix(folder.url.path + "/Wine"))
        }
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
        #expect(folders.wine == .production)
    }

    @Test func developmentFolderMovesEverything() throws {
        let folders = try AppFolders(environment: [AppFolders.variable: "/tmp/dev"])
        #expect(folders.bottles.path == "/tmp/dev/Bottles")
        #expect(folders.logs.path == "/tmp/dev/Logs")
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
