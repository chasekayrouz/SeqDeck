import Foundation

/// A held test event that did not arrive before its deadline. Throwing it fails the test instead
/// of leaving `swift test` waiting forever on a regression.
struct EventDeadlinePassed: Error, CustomStringConvertible {
    let what: String
    let seconds: Double
    var description: String { "\(what) did not happen within \(seconds) s" }
}

/// Waits for the stream's next element, or throws `EventDeadlinePassed` after `seconds`. A stream
/// that finishes without an element counts as a missed deadline too.
func nextEvent(of stream: AsyncStream<Void>, within seconds: Double = 10, _ what: String) async throws {
    let arrived = await withTaskGroup(of: Bool.self) { group in
        group.addTask { for await _ in stream { return true }; return false }
        group.addTask { try? await Task.sleep(for: .seconds(seconds)); return false }
        let first = await group.next() ?? false
        group.cancelAll()
        return first
    }
    if !arrived { throw EventDeadlinePassed(what: what, seconds: seconds) }
}
