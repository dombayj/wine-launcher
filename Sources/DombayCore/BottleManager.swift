import Foundation

/// Creates, lists and deletes bottles inside one bottles folder.
///
/// A bottle is a plain folder; its name is the folder name. This type creates
/// no other metadata: Wine fills the folder later.
public struct BottleManager: Sendable {
    /// Moves a folder to the Trash. Injectable so tests never touch the real Trash.
    public typealias TrashAction = @Sendable (URL) throws -> Void

    /// `~/Library/Application Support/Dombay/Bottles`. Production only; tests must
    /// pass a temporary folder instead.
    public static var productionBottlesFolder: URL {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Dombay", isDirectory: true)
            .appendingPathComponent("Bottles", isDirectory: true)
    }

    /// Moves the item to the Trash. A folder is moved as one item; links inside
    /// it are not followed.
    public static let systemTrash: TrashAction = { url in
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    public let bottlesFolder: URL
    private let trash: TrashAction

    public init(bottlesFolder: URL, trash: @escaping TrashAction = BottleManager.systemTrash) {
        self.bottlesFolder = bottlesFolder.standardizedFileURL
        self.trash = trash
    }

    // MARK: - Names

    /// Returns the problem with `name`, or nil if it can be used.
    public static func problem(withName name: String) -> BottleNameProblem? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .empty }
        if name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
            return .controlCharacter
        }
        if name != name.trimmingCharacters(in: .whitespaces) { return .surroundingWhitespace }
        if name.contains("/") || name.contains("\\") { return .containsPathSeparator }
        if name.contains(":") { return .containsColon }
        if name == "." || name == ".." { return .dotOrDotDot }
        if name.hasPrefix(".") { return .leadingDot }
        // Mac disks store names in decomposed Unicode form, and the limit of
        // 255 bytes applies to that form, not to what was typed.
        if name.decomposedStringWithCanonicalMapping.utf8.count > 255 { return .tooLong }
        return nil
    }

    /// Case and Unicode form do not matter on Mac disks, so compare this way.
    private static func key(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    // MARK: - Create

    /// Creates an empty folder for a new bottle. Never overwrites anything.
    /// The only thing created is one folder (plus the bottles folder itself if
    /// it was missing), made in one step, so a failure leaves nothing behind.
    @discardableResult
    public func create(name: String) throws -> Bottle {
        if let problem = Self.problem(withName: name) {
            throw BottleError.invalidName(name, problem)
        }
        let fm = FileManager.default

        do {
            try fm.createDirectory(at: bottlesFolder, withIntermediateDirectories: true)
        } catch {
            throw BottleError.cannotCreate(name, reason: Self.reason(error))
        }

        let wanted = Self.key(name)
        let existing: [String]
        do {
            existing = try fm.contentsOfDirectory(atPath: bottlesFolder.path)
        } catch {
            throw BottleError.cannotReadBottlesFolder(reason: Self.reason(error))
        }
        if existing.contains(where: { Self.key($0) == wanted }) {
            throw BottleError.alreadyExists(name)
        }

        let url = bottlesFolder.appendingPathComponent(name, isDirectory: true)
        do {
            // Not recursive: fails if anything is already there, even if it
            // appeared since the check above.
            try fm.createDirectory(at: url, withIntermediateDirectories: false)
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            throw BottleError.alreadyExists(name)
        } catch {
            throw BottleError.cannotCreate(name, reason: Self.reason(error))
        }
        return Bottle(name: name, url: url)
    }

    // MARK: - List

    /// All bottles, sorted by name (case-insensitive, numbers in natural order,
    /// ties broken by exact name). Only a bottles folder that does not exist
    /// gives an empty list; any other problem reading it is thrown.
    ///
    /// Ignored, not listed: stray files, links, and folders whose names the app
    /// does not allow for bottles (see `problem(withName:)`, for example names
    /// starting with a dot or containing a colon). Such folders stay on disk
    /// untouched. An item that disappears while listing is skipped.
    public func list() throws -> [Bottle] {
        let fm = FileManager.default
        do {
            // lstat: a missing folder is the only "empty" case. A link to a
            // missing target, or a folder we may not look into, is an error.
            guard try Self.mode(atPath: bottlesFolder.path) != nil else { return [] }
        } catch {
            throw BottleError.cannotReadBottlesFolder(reason: Self.reason(error))
        }

        let names: [String]
        do {
            names = try fm.contentsOfDirectory(atPath: bottlesFolder.path)
        } catch {
            throw BottleError.cannotReadBottlesFolder(reason: Self.reason(error))
        }

        var bottles: [Bottle] = []
        for name in names where Self.problem(withName: name) == nil {
            let url = bottlesFolder.appendingPathComponent(name, isDirectory: true)
            let mode: mode_t?
            do {
                mode = try Self.mode(atPath: url.path)
            } catch {
                throw BottleError.cannotReadBottlesFolder(reason: Self.reason(error))
            }
            // nil: gone meanwhile. Links are not directories here (lstat).
            if let mode, mode & S_IFMT == S_IFDIR {
                bottles.append(Bottle(name: name, url: url))
            }
        }
        return bottles.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.name < $1.name : order == .orderedAscending
        }
    }

    // MARK: - Delete

    /// Moves a bottle to the Trash. It does not ask anything: **the caller (the UI)
    /// must get the user's confirmation first.**
    ///
    /// Refused, with nothing touched, unless the bottle is a real folder (not a
    /// link) that sits directly inside the bottles folder. Links inside the
    /// bottle, such as `dosdevices/c:`, are never followed, so files they point
    /// to outside the bottle are not affected.
    public func delete(_ bottle: Bottle) throws {
        try delete(at: bottle.url)
    }

    public func delete(at url: URL) throws {
        // Links are resolved only in the folder part of the path, never in the
        // last component (the bottle itself). Both sides are resolved now, the
        // same way, so the result does not depend on what existed earlier.
        let requested = url.standardizedFileURL
        let name = requested.lastPathComponent
        let parent = requested.deletingLastPathComponent().resolvingSymlinksInPath()
        guard parent.path == bottlesFolder.resolvingSymlinksInPath().path,
              Self.problem(withName: name) == nil
        else { throw BottleError.notInBottlesFolder }
        let target = parent.appendingPathComponent(name, isDirectory: true)

        let mode: mode_t?
        do {
            mode = try Self.mode(atPath: target.path)
        } catch {
            throw BottleError.cannotCheckBottle(name, reason: Self.reason(error))
        }
        guard let mode, mode & S_IFMT == S_IFDIR else {
            throw BottleError.notABottleFolder(name)
        }

        do {
            try trash(target)
        } catch {
            throw BottleError.cannotMoveToTrash(name, reason: Self.reason(error))
        }
    }

    /// File type bits of the item itself (a link is not followed), or nil if it
    /// does not exist. Any other failure is thrown.
    private static func mode(atPath path: String) throws -> mode_t? {
        var info = stat()
        if lstat(path, &info) == 0 { return info.st_mode }
        let code = errno
        if code == ENOENT { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    private static func reason(_ error: Error) -> String {
        let text = (error as NSError).localizedDescription
        return text.hasSuffix(".") ? text : text + "."
    }
}
