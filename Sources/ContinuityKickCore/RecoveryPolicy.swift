import Foundation

/// Pure decision logic for the recovery state machine: backoff, cooldown,
/// and whether a recovery attempt is allowed right now. No side effects.
public struct RecoveryPolicy {
    public let maxAutoAttempts: Int
    /// Sustained-health window after which the auto-attempt counter resets.
    public let healthResetWindow: TimeInterval

    public init(maxAutoAttempts: Int = 5, healthResetWindow: TimeInterval = 300) {
        self.maxAutoAttempts = maxAutoAttempts
        self.healthResetWindow = healthResetWindow
    }

    /// Escalating cooldown between automatic attempts.
    public func cooldownInterval(forAttemptCount attemptCount: Int) -> TimeInterval {
        switch attemptCount {
        case 0: return 0
        case 1: return 10
        case 2: return 30
        default: return 60
        }
    }

    /// Whether an *automatic* recovery may start.
    ///
    /// Automatic attempts respect both the attempt cap and any active cooldown.
    /// (Manual restarts bypass this entirely — see `ServiceRestarter.manualRestart`.)
    public func canAutoAttempt(state: RecoveryState, attemptCount: Int, now: Date) -> Bool {
        if state.isActive { return false }
        if attemptCount >= maxAutoAttempts { return false }
        if case .cooldown(let until) = state {
            return now >= until
        }
        return true
    }

    public func isAutoExhausted(attemptCount: Int) -> Bool {
        attemptCount >= maxAutoAttempts
    }
}
