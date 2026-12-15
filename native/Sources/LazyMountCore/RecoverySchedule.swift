import Foundation

public struct RecoverySchedule: Codable, Sendable {
    private var failures = 0
    private var retryAt: Date?
    private var requiresAction = false

    public init() {}

    public func permitsAttempt(at now: Date) -> Bool {
        !requiresAction && (retryAt.map { now >= $0 } ?? true)
    }

    /// The caller supplies jitter so policy is deterministic in tests.
    public mutating func recordFailure(_ failure: FailureKind, now: Date, cooldown: Int, jitter: Double) {
        switch failure {
        case .transport:
            failures = min(max(failures, 0), 7) + 1
            let delay = failures >= 5 ? max(300, cooldown) : 5 * (1 << (failures - 1))
            retryAt = now.addingTimeInterval(Double(min(delay, 3600)) * (1 + min(0.25, max(0, jitter))))
        default:
            requiresAction = true
        }
    }

    public var nextRetry: Date? { requiresAction ? nil : retryAt }

    public mutating func recordRecoveryFailure(now: Date, transient: Bool) {
        if !transient && failures >= 2 {
            requiresAction = true
            return
        }
        recordFailure(.transport, now: now, cooldown: 300, jitter: Double.random(in: 0...0.2))
    }

    public mutating func reset() { self = Self() }
}
