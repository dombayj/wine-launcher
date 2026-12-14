import Foundation
import Testing
@testable import DombayCore

/// A temporary sandbox folder, removed afterwards. Holds the bottles folder
/// and an "outside" folder for link tests.
private final class Sandbox: @unchecked Sendable {
    let root: URL
    var bottles: URL { root.appendingPathComponent("Bottles", isDirectory: true) }
    var outside: URL { root.appendingPathComponent("Outside", isDirectory: true) }
    let trashed = TrashRecorder()

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dombay-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// Fake trash: records the URL, moves the folder into a "FakeTrash" folder.
    func manager(createBottlesFolder: Bool = true) throws -> BottleManager {
        if createBottlesFolder {
            try FileManager.default.createDirectory(at: bottles, withIntermediateDirectories: true)
        }
        let recorder = trashed
        let fakeTrash = root.appendingPathComponent("FakeTrash", isDirectory: true)
        return BottleManager(bottlesFolder: bottles) { url in
            try FileManager.default.createDirectory(at: fakeTrash, withIntermediateDirectories: true)
            recorder.add(url)
            try FileManager.default.moveItem(at: url, to: fakeTrash.appendingPathComponent(url.lastPathComponent))
        }
    }

    func exists(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }
}

private final class TrashRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [URL] = []
    func add(_ url: URL) { lock.lock(); items.append(url); lock.unlock() }
    var all: [URL] { lock.lock(); defer { lock.unlock() }; return items }
}

@Suite struct BottleNameTests {
    @Test(arguments: [
        ("", BottleNameProblem.empty),
        ("   ", .empty),
        ("a/b", .containsPathSeparator),
        ("/", .containsPathSeparator),
        ("a\\b", .containsPathSeparator),
        ("a:b", .containsColon),
        (":", .containsColon),
        (".", .dotOrDotDot),
        ("..", .dotOrDotDot),
        (".hidden", .leadingDot),
        ("a\nb", .controlCharacter),
        ("a\tb", .controlCharacter),
        ("a\u{0}b", .controlCharacter),
        (" lead", .surroundingWhitespace),
        ("trail ", .surroundingWhitespace),
        (String(repeating: "a", count: 256), .tooLong),
        // Short as typed, but over 255 bytes once decomposed (3 bytes per "é", 9 per "한").
        (String(repeating: "\u{00E9}", count: 86), .tooLong),
        (String(repeating: "\u{D55C}", count: 29), .tooLong),
    ])
    func rejectsBadNames(name: String, problem: BottleNameProblem) throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        #expect(throws: BottleError.invalidName(name, problem)) { try manager.create(name: name) }
        #expect(try manager.list().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: sandbox.bottles.path).isEmpty)
    }

    @Test(arguments: ["Steam", "My Games 2", "Café", "日本語", "a.b", "a-b_c"])
    func acceptsGoodNames(name: String) {
        #expect(BottleManager.problem(withName: name) == nil)
    }

    @Test func byteLimitCountsTheDecomposedForm() {
        let accented = String(repeating: "\u{00E9}", count: 86)
        #expect(accented.utf8.count == 172) // fine as typed, so only the decomposed check rejects it
        #expect(BottleManager.problem(withName: accented) == .tooLong)
        #expect(BottleManager.problem(withName: String(repeating: "\u{00E9}", count: 85)) == nil)
        #expect(BottleManager.problem(withName: String(repeating: "\u{D55C}", count: 28)) == nil)
        #expect(BottleManager.problem(withName: String(repeating: "\u{D55C}", count: 29)) == .tooLong)
        #expect(BottleManager.problem(withName: String(repeating: "a", count: 255)) == nil)
    }

    @Test(arguments: [String(repeating: "\u{00E9}", count: 85), String(repeating: "\u{D55C}", count: 28)])
    func nameAtTheLimitCanBeCreatedListedAndDeleted(name: String) throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        let bottle = try manager.create(name: name)
        #expect(try manager.list().count == 1)
        try manager.delete(bottle)
        #expect(sandbox.trashed.all.count == 1)
        #expect(try manager.list().isEmpty)
    }

    @Test func everyErrorHasAUserSentence() {
        let errors: [BottleError] = [
            .invalidName("", .empty), .alreadyExists("x"), .cannotCreate("x", reason: "r."),
            .cannotReadBottlesFolder(reason: "r."), .notInBottlesFolder,
            .notABottleFolder("x"), .cannotCheckBottle("x", reason: "r."), .cannotMoveToTrash("x", reason: "r."),
        ]
        for error in errors {
            #expect(error.description.hasSuffix("."))
            #expect(error.errorDescription == error.description)
        }
    }

    @Test func productionFolderIsInApplicationSupport() {
        #expect(BottleManager.productionBottlesFolder.path.hasSuffix("/Library/Application Support/Dombay/Bottles"))
    }
}

@Suite struct BottleCreateTests {
    @Test func createsAFolder() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        let bottle = try manager.create(name: "Steam")
        #expect(bottle.name == "Steam")
        #expect(bottle.url.lastPathComponent == "Steam")
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: bottle.url.path, isDirectory: &isDir) && isDir.boolValue)
        #expect(try FileManager.default.contentsOfDirectory(atPath: bottle.url.path).isEmpty)
        #expect(try manager.list() == [bottle])
    }

    @Test func createsMissingBottlesFolder() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager(createBottlesFolder: false)
        #expect(!sandbox.exists(sandbox.bottles))
        try manager.create(name: "Steam")
        #expect(try manager.list().map(\.name) == ["Steam"])
    }

    @Test func rejectsExactDuplicateAndKeepsContent() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        let first = try manager.create(name: "Steam")
        let marker = first.url.appendingPathComponent("keep.txt")
        try Data("x".utf8).write(to: marker)
        #expect(throws: BottleError.alreadyExists("Steam")) { try manager.create(name: "Steam") }
        #expect(sandbox.exists(marker))
    }

    @Test func rejectsDuplicateWithDifferentCase() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        try manager.create(name: "Steam")
        #expect(throws: BottleError.alreadyExists("STEAM")) { try manager.create(name: "STEAM") }
        #expect(try manager.list().map(\.name) == ["Steam"])
    }

    @Test func rejectsDuplicateWithDifferentUnicodeForm() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        try manager.create(name: "Caf\u{00E9}")
        #expect(throws: BottleError.alreadyExists("Cafe\u{0301}")) { try manager.create(name: "Cafe\u{0301}") }
    }

    @Test func doesNotOverwriteAStrayFileWithTheSameName() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        let file = sandbox.bottles.appendingPathComponent("Steam")
        try Data("precious".utf8).write(to: file)
        #expect(throws: BottleError.alreadyExists("Steam")) { try manager.create(name: "Steam") }
        #expect(try Data(contentsOf: file) == Data("precious".utf8))
    }

    @Test func doesNotWriteThroughALinkWithTheSameName() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        try FileManager.default.createSymbolicLink(
            at: sandbox.bottles.appendingPathComponent("Steam"), withDestinationURL: sandbox.outside)
        #expect(throws: BottleError.alreadyExists("Steam")) { try manager.create(name: "Steam") }
        #expect(try FileManager.default.contentsOfDirectory(atPath: sandbox.outside.path).isEmpty)
    }

    @Test func failureLeavesNothingBehindAndReportsAnError() throws {
        let sandbox = try Sandbox()
        // The bottles "folder" is a file, so nothing can be created in it.
        try Data().write(to: sandbox.bottles)
        let manager = BottleManager(bottlesFolder: sandbox.bottles) { _ in }
        #expect(throws: BottleError.self) { try manager.create(name: "Steam") }
        var isDir: ObjCBool = true
        #expect(FileManager.default.fileExists(atPath: sandbox.bottles.path, isDirectory: &isDir) && !isDir.boolValue)
    }

    @Test func readOnlyBottlesFolderGivesTypedError() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: sandbox.bottles.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sandbox.bottles.path) }
        do {
            try manager.create(name: "Steam")
            Issue.record("expected failure")
        } catch let BottleError.cannotCreate(name, _) {
            #expect(name == "Steam")
        } catch {
            Issue.record("wrong error \(error)")
        }
        #expect(try manager.list().isEmpty)
    }
}

@Suite struct BottleListTests {
    @Test func missingFolderIsEmpty() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager(createBottlesFolder: false)
        #expect(try manager.list().isEmpty)
    }

    @Test func stableSortedOrder() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        for name in ["b", "Bottle 10", "a", "Bottle 2", "C"] { try manager.create(name: name) }
        let expected = ["a", "b", "Bottle 2", "Bottle 10", "C"]
        #expect(try manager.list().map(\.name) == expected)
        #expect(try manager.list().map(\.name) == expected)
    }

    @Test func ignoresStrayFilesLinksAndHiddenItems() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        let fm = FileManager.default
        try manager.create(name: "Real")
        try Data().write(to: sandbox.bottles.appendingPathComponent("stray.txt"))
        try Data().write(to: sandbox.bottles.appendingPathComponent(".DS_Store"))
        try fm.createDirectory(at: sandbox.bottles.appendingPathComponent(".hiddenfolder"), withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: sandbox.bottles.appendingPathComponent("LinkToDir"), withDestinationURL: sandbox.outside)
        try fm.createSymbolicLink(
            at: sandbox.bottles.appendingPathComponent("LinkToFile"),
            withDestinationURL: sandbox.bottles.appendingPathComponent("stray.txt"))
        try fm.createSymbolicLink(
            at: sandbox.bottles.appendingPathComponent("Dangling"),
            withDestinationURL: sandbox.root.appendingPathComponent("nothing"))
        #expect(try manager.list().map(\.name) == ["Real"])
    }

    @Test func doesNotListNestedFolders() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        let bottle = try manager.create(name: "Real")
        try FileManager.default.createDirectory(at: bottle.url.appendingPathComponent("drive_c"), withIntermediateDirectories: false)
        #expect(try manager.list().map(\.name) == ["Real"])
    }

    @Test func bottlesFolderThatIsAFileIsAnErrorNotEmpty() throws {
        let sandbox = try Sandbox()
        try Data().write(to: sandbox.bottles)
        let manager = BottleManager(bottlesFolder: sandbox.bottles) { _ in }
        #expect(throws: BottleError.self) { try manager.list() }
    }

    @Test func ignoresFoldersWithNamesTheAppDoesNotAllow() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        try FileManager.default.createDirectory(
            at: sandbox.bottles.appendingPathComponent("a:b"), withIntermediateDirectories: false)
        try manager.create(name: "Real")
        #expect(try manager.list().map(\.name) == ["Real"])
        #expect(sandbox.exists(sandbox.bottles.appendingPathComponent("a:b")))
    }

    @Test func parentFolderWithoutAccessIsAnErrorNotEmpty() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        try manager.create(name: "Real")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: sandbox.root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sandbox.root.path) }
        #expect(throws: BottleError.self) { try manager.list() }
    }

    @Test func bottlesFolderThatIsALinkToNothingIsAnErrorNotEmpty() throws {
        let sandbox = try Sandbox()
        try FileManager.default.createSymbolicLink(
            at: sandbox.bottles, withDestinationURL: sandbox.root.appendingPathComponent("nothing"))
        let manager = BottleManager(bottlesFolder: sandbox.bottles) { _ in }
        #expect(throws: BottleError.self) { try manager.list() }
    }

    @Test func unreadableFolderIsAnErrorNotEmpty() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        try manager.create(name: "Real")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: sandbox.bottles.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sandbox.bottles.path) }
        #expect(throws: BottleError.self) { try manager.list() }
    }
}

@Suite struct BottleDeleteTests {
    @Test func movesBottleToTrashInsteadOfDeleting() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        let bottle = try manager.create(name: "Steam")
        try Data("x".utf8).write(to: bottle.url.appendingPathComponent("file.txt"))
        try manager.delete(bottle)
        #expect(sandbox.trashed.all.map(\.lastPathComponent) == ["Steam"])
        #expect(!sandbox.exists(bottle.url))
        #expect(try manager.list().isEmpty)
        // The fake trash still holds the content: it was moved, not erased.
        #expect(sandbox.exists(sandbox.root.appendingPathComponent("FakeTrash/Steam/file.txt")))
    }

    @Test func trashFailureIsReportedAndBottleStays() throws {
        let sandbox = try Sandbox()
        struct Boom: Error {}
        let manager = BottleManager(bottlesFolder: sandbox.bottles) { _ in throw Boom() }
        let bottle = try manager.create(name: "Steam")
        do {
            try manager.delete(bottle)
            Issue.record("expected failure")
        } catch let BottleError.cannotMoveToTrash(name, _) {
            #expect(name == "Steam")
        }
        #expect(sandbox.exists(bottle.url))
    }

    @Test func refusesTheBottlesFolderItself() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        try manager.create(name: "Steam")
        #expect(throws: BottleError.notInBottlesFolder) { try manager.delete(at: sandbox.bottles) }
        #expect(throws: BottleError.notInBottlesFolder) { try manager.delete(at: sandbox.bottles.appendingPathComponent(".")) }
        #expect(throws: BottleError.notInBottlesFolder) { try manager.delete(at: sandbox.bottles.appendingPathComponent("Steam/..")) }
        #expect(sandbox.trashed.all.isEmpty)
        #expect(sandbox.exists(sandbox.bottles.appendingPathComponent("Steam")))
    }

    @Test func refusesFoldersOutsideTheBottlesFolder() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        try manager.create(name: "Steam")
        let sibling = sandbox.root.appendingPathComponent("Bottles2", isDirectory: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)
        for url in [
            sandbox.outside, sandbox.root, sibling, URL(fileURLWithPath: "/"), URL(fileURLWithPath: NSHomeDirectory()),
            sandbox.bottles.appendingPathComponent("../Outside"),
            sandbox.bottles.appendingPathComponent("Steam/../../Outside"),
        ] {
            #expect(throws: BottleError.notInBottlesFolder) { try manager.delete(at: url) }
        }
        #expect(sandbox.trashed.all.isEmpty)
        #expect(sandbox.exists(sandbox.outside))
    }

    @Test func refusesNestedFolderInsideABottle() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        let bottle = try manager.create(name: "Steam")
        let nested = bottle.url.appendingPathComponent("drive_c", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        #expect(throws: BottleError.notInBottlesFolder) { try manager.delete(at: nested) }
        #expect(sandbox.trashed.all.isEmpty)
    }

    @Test func refusesAForgedBottleValueOutsideTheFolder() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        let forged = Bottle(name: "Outside", url: sandbox.outside)
        #expect(throws: BottleError.notInBottlesFolder) { try manager.delete(forged) }
        #expect(sandbox.exists(sandbox.outside))
    }

    @Test func refusesABottlePathThatIsASymlinkAndLeavesTargetAlone() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        try Data("precious".utf8).write(to: sandbox.outside.appendingPathComponent("save.dat"))
        let link = sandbox.bottles.appendingPathComponent("Linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: sandbox.outside)
        #expect(throws: BottleError.notABottleFolder("Linked")) { try manager.delete(at: link) }
        #expect(sandbox.trashed.all.isEmpty)
        #expect(sandbox.exists(link))
        #expect(sandbox.exists(sandbox.outside.appendingPathComponent("save.dat")))
    }

    @Test func refusesHiddenAndColonFoldersEvenThoughTheyAreRealFolders() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        for name in [".hidden", "a:b"] {
            try FileManager.default.createDirectory(
                at: sandbox.bottles.appendingPathComponent(name), withIntermediateDirectories: false)
            #expect(throws: BottleError.notInBottlesFolder) {
                try manager.delete(at: sandbox.bottles.appendingPathComponent(name))
            }
            #expect(sandbox.exists(sandbox.bottles.appendingPathComponent(name)))
        }
        #expect(sandbox.trashed.all.isEmpty)
    }

    @Test func unreadableBottlesFolderGivesACouldNotCheckErrorNotNotABottle() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        let bottle = try manager.create(name: "Steam")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: sandbox.bottles.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sandbox.bottles.path) }
        do {
            try manager.delete(bottle)
            Issue.record("expected failure")
        } catch let BottleError.cannotCheckBottle(name, _) {
            #expect(name == "Steam")
        } catch {
            Issue.record("wrong error \(error)")
        }
        #expect(sandbox.trashed.all.isEmpty)
    }

    @Test func worksWhenBottlesFolderUnderPrivateTmpIsCreatedAfterTheManager() throws {
        // /tmp is a link to /private/tmp; path cleanup differs for folders that
        // do not exist yet.
        let base = URL(fileURLWithPath: "/private/tmp/dombay-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let fakeTrash = base.appendingPathComponent("FakeTrash", isDirectory: true)
        let manager = BottleManager(bottlesFolder: base.appendingPathComponent("Bottles", isDirectory: true)) { url in
            try FileManager.default.createDirectory(at: fakeTrash, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: fakeTrash.appendingPathComponent(url.lastPathComponent))
        }
        let bottle = try manager.create(name: "Steam")
        try manager.delete(bottle)
        #expect(try manager.list().isEmpty)
        #expect(FileManager.default.fileExists(atPath: fakeTrash.appendingPathComponent("Steam").path))
    }

    @Test func refusesFilesAndMissingItems() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        let file = sandbox.bottles.appendingPathComponent("stray.txt")
        try Data().write(to: file)
        #expect(throws: BottleError.notABottleFolder("stray.txt")) { try manager.delete(at: file) }
        #expect(throws: BottleError.notABottleFolder("ghost")) {
            try manager.delete(at: sandbox.bottles.appendingPathComponent("ghost"))
        }
        #expect(sandbox.trashed.all.isEmpty)
        #expect(sandbox.exists(file))
    }

    @Test func linksInsideABottleAreNeverFollowed() throws {
        let sandbox = try Sandbox()
        let manager = try sandbox.manager()
        let fm = FileManager.default
        let important = sandbox.outside.appendingPathComponent("important.txt")
        try Data("keep me".utf8).write(to: important)

        let bottle = try manager.create(name: "Steam")
        let dosdevices = bottle.url.appendingPathComponent("dosdevices", isDirectory: true)
        try fm.createDirectory(at: dosdevices, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: dosdevices.appendingPathComponent("c:"), withDestinationURL: URL(fileURLWithPath: "../drive_c"))
        try fm.createSymbolicLink(at: dosdevices.appendingPathComponent("z:"), withDestinationURL: sandbox.outside)
        try fm.createSymbolicLink(at: bottle.url.appendingPathComponent("Documents"), withDestinationURL: sandbox.outside)
        try fm.createSymbolicLink(at: bottle.url.appendingPathComponent("file-link"), withDestinationURL: important)

        try manager.delete(bottle)

        #expect(!sandbox.exists(bottle.url))
        #expect(try Data(contentsOf: important) == Data("keep me".utf8))
        #expect(try fm.contentsOfDirectory(atPath: sandbox.outside.path) == ["important.txt"])
        // The links went with the bottle, unfollowed, into the (fake) trash.
        let moved = sandbox.root.appendingPathComponent("FakeTrash/Steam/dosdevices/z:")
        #expect((try? fm.destinationOfSymbolicLink(atPath: moved.path)) != nil)
    }
}
