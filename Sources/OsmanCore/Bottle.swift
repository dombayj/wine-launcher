import Foundation

/// A bottle on disk: one folder directly inside the bottles folder.
/// The folder name is the name the user sees.
public struct Bottle: Equatable, Hashable, Sendable, Identifiable {
    public let name: String
    public let url: URL

    public var id: String { name }

    public init(name: String, url: URL) {
        self.name = name
        self.url = url
    }
}
