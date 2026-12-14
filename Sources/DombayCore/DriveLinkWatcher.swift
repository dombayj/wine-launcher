import Foundation

public typealias DriveLinkProblemHandler = @Sendable (WineError) -> Void

/// Wine recreates links to mounted disks (`d:`, `d::`) shortly after it starts
/// (measured 45 to 214 ms after a start), and again when a disk is mounted
/// later. This removes every `dosdevices` link except `c:` again and again
/// until cancelled, then once more. A new link can be visible until the next
/// check: at most 50 ms in the first 3 seconds, then at most 250 ms.
enum DriveLinkWatcher {
    static func delay(afterPasses count: Int) -> Duration {
        count < 60 ? .milliseconds(50) : .milliseconds(250)
    }

    /// Cancel the task to stop; it then does a last pass and returns the first
    /// problem it met (nil if none). `onProblem` is called once, as soon as
    /// that first problem happens, while Wine is still running.
    static func start(_ bottle: Bottle, onProblem: DriveLinkProblemHandler? = nil) -> Task<WineError?, Never> {
        Task {
            var problem: WineError?
            func pass() {
                do { try BottleSecurity.removeDriveLinks(bottle) }
                catch {
                    guard problem == nil else { return }
                    let found = error as? WineError ?? .cannotSecure("dosdevices", reason: "\(error)")
                    problem = found
                    onProblem?(found)
                }
            }
            var count = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: delay(afterPasses: count))
                count += 1
                if Task.isCancelled { break }
                pass()
            }
            pass()
            return problem
        }
    }
}
