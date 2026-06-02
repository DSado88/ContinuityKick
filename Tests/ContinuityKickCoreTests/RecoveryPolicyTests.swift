import XCTest
@testable import ContinuityKickCore

final class RecoveryPolicyTests: XCTestCase {
    let policy = RecoveryPolicy()
    let now = Date(timeIntervalSince1970: 1_000_000)

    func testCooldownEscalates() {
        XCTAssertEqual(policy.cooldownInterval(forAttemptCount: 0), 0)
        XCTAssertEqual(policy.cooldownInterval(forAttemptCount: 1), 10)
        XCTAssertEqual(policy.cooldownInterval(forAttemptCount: 2), 30)
        XCTAssertEqual(policy.cooldownInterval(forAttemptCount: 3), 60)
        XCTAssertEqual(policy.cooldownInterval(forAttemptCount: 9), 60)
    }

    func testNoAutoAttemptWhileActive() {
        XCTAssertFalse(policy.canAutoAttempt(state: .killingServices, attemptCount: 0, now: now))
        XCTAssertFalse(policy.canAutoAttempt(state: .validatingFrames, attemptCount: 0, now: now))
    }

    func testNoAutoAttemptWhenExhausted() {
        XCTAssertFalse(policy.canAutoAttempt(state: .idle, attemptCount: 5, now: now))
    }

    func testAutoAttemptBlockedDuringCooldownWindow() {
        let until = now.addingTimeInterval(30)
        XCTAssertFalse(policy.canAutoAttempt(state: .cooldown(until: until), attemptCount: 2, now: now))
        XCTAssertTrue(policy.canAutoAttempt(state: .cooldown(until: until),
                                            attemptCount: 2,
                                            now: until.addingTimeInterval(1)))
    }

    func testIdleAllowsAttempt() {
        XCTAssertTrue(policy.canAutoAttempt(state: .idle, attemptCount: 0, now: now))
    }

    func testExhaustion() {
        XCTAssertFalse(policy.isAutoExhausted(attemptCount: 4))
        XCTAssertTrue(policy.isAutoExhausted(attemptCount: 5))
    }
}
