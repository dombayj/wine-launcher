import DombayCore
import Foundation

/// Where the app keeps its data. Normally `~/Library/Application Support/Dombay`; for development,
/// `DOMBAY_DATA_FOLDER` names another folder. Nothing is created here.
public struct AppFolders: Equatable, Sendable {
    public static let variable = "DOMBAY_DATA_FOLDER"

    public let bottles: URL
    public let logs: URL
    /// Verified downloads that are kept, such as DXVK for DirectX 11.
    public let downloads: URL
    public let wine: WineInstall

    public struct InvalidFolder: Error, LocalizedError {
        public var errorDescription: String? { "\(AppFolders.variable) must be a full path that starts with a slash." }
    }

    /// Throws if the variable is set but is not a full path, so that a typing mistake during development
    /// never reaches the real data.
    public init(environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        guard let path = environment[Self.variable] else {
            bottles = BottleManager.productionBottlesFolder
            logs = WineRunner.productionLogsFolder
            downloads = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Dombay/Downloads", isDirectory: true)
            wine = .production
            return
        }
        guard path.hasPrefix("/") else { throw InvalidFolder() }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        bottles = root.appendingPathComponent("Bottles", isDirectory: true)
        logs = root.appendingPathComponent("Logs", isDirectory: true)
        downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        wine = WineInstall(appURL: root.appendingPathComponent("Wine/Wine Stable.app", isDirectory: true))
    }
}
