import Foundation

public enum Backoff: Sendable {
    public static let baseMs = 1000
    public static let maxMs = 30_000

    /// Exponential wait from 1 s to 30 s, with jitter so that not everybody reconnects at once.
    public static func delayMs(attempt: Int, random: () -> Double = { Double.random(in: 0...1) }) -> Int {
        // Past 5 attempts the ceiling is already the maximum; shifting further would overflow.
        let ceiling = min(maxMs, baseMs * (1 << min(max(0, attempt), 5)))
        let jittered = Double(ceiling) / 2 + random() * (Double(ceiling) / 2)
        return Int(jittered.rounded())
    }
}

/// Order of the live stream. `ready` sets the start; each numbered event has to be the next one.
/// A jump means something was lost and the lists have to be loaded again.
public struct SeqTracker: Sendable, Equatable {
    public enum Decision: String, Sendable, Equatable {
        case ok
        case gap
        case stale
    }

    public private(set) var last: Int?

    public init(last: Int? = nil) {
        self.last = last
    }

    public mutating func reset(_ seq: Int?) {
        last = seq
    }

    public mutating func accept(_ seq: Int?) -> Decision {
        guard let seq else { return .ok }
        guard let current = last else {
            last = seq
            return .ok
        }
        if seq <= current { return .stale }
        last = seq
        return seq == current + 1 ? .ok : .gap
    }
}

public protocol ClockProviding: Sendable {
    func now() -> Date
    func sleep(milliseconds: Int) async throws
}

public struct SystemClock: ClockProviding {
    public init() {}
    public func now() -> Date { Date() }
    public func sleep(milliseconds: Int) async throws {
        try await Task.sleep(for: .milliseconds(milliseconds))
    }
}
