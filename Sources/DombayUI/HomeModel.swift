import Foundation
import Observation

/// The whole app: its stores and its logs.
@MainActor @Observable
public final class HomeModel {
    public let stores: [StoreModel]
    public let logs: LogModel
    public private(set) var isQuitting = false

    public init(stores: [StoreModel], logs: LogModel) {
        self.stores = stores
        self.logs = logs
    }

    /// What is being closed for quitting; nil when nothing is left.
    public var quitting: ClosingModel? { isQuitting ? stores.lazy.compactMap(\.closing).first : nil }

    /// Closes all stores. `done` is called once, when Dombay may quit.
    public func closeForQuitting(done: @escaping @MainActor () -> Void) {
        guard !isQuitting else { return }
        isQuitting = true
        var left = stores.count
        guard left > 0 else { return done() }
        for store in stores {
            store.closeForQuitting {
                left -= 1
                if left == 0 { done() }
            }
        }
    }
}
