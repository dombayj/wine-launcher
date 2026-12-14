import Foundation

/// Where the app's own copy of Wine is. Copying Wine there is not done here.
public struct WineInstall: Sendable, Equatable {
    public let appURL: URL

    public init(appURL: URL) { self.appURL = appURL }

    /// `~/Library/Application Support/Dombay/Wine/Wine Stable.app`. Production only;
    /// tests must pass a temporary folder instead.
    public static var production: WineInstall {
        WineInstall(appURL: FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Dombay/Wine/Wine Stable.app", isDirectory: true))
    }

    private var bin: URL {
        appURL.appendingPathComponent("Contents/Resources/wine/bin", isDirectory: true)
    }
    public var wine: URL { bin.appendingPathComponent("wine") }
    public var wineserver: URL { bin.appendingPathComponent("wineserver") }

    /// Throws `wineMissing` unless both commands are executable files.
    public func validate() throws {
        for url in [wine, wineserver] {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue,
                  FileManager.default.isExecutableFile(atPath: url.path)
            else { throw WineError.wineMissing(path: url.path) }
        }
    }
}
