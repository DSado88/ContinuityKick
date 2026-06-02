import XCTest
@testable import ContinuityKickCore

final class HealthEvaluatorTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    func testDisconnectedShortCircuits() {
        var e = HealthEvaluator()
        XCTAssertEqual(e.evaluate(FrameStats(lastFrameTime: t0, luminance: 200), now: t0, deviceConnected: false),
                       .disconnected)
    }

    func testHealthyWhenFreshBrightChangingFrames() {
        var e = HealthEvaluator()
        let stats = FrameStats(lastFrameTime: t0, luminance: 120, currentHash: 1, previousHash: 2, frameCount: 100)
        XCTAssertEqual(e.evaluate(stats, now: t0, deviceConnected: true), .healthy)
    }

    func testNoFramesAfterTimeout() {
        var e = HealthEvaluator()
        let last = t0
        let now = t0.addingTimeInterval(4)
        let stats = FrameStats(lastFrameTime: last, luminance: 120, frameCount: 100)
        if case .noFrames(let d) = e.evaluate(stats, now: now, deviceConnected: true) {
            XCTAssertEqual(d, 4, accuracy: 0.01)
        } else {
            XCTFail("expected noFrames")
        }
    }

    func testNeverReceivedFrameIsUnknownThenNoFrames() {
        var e = HealthEvaluator()
        let stats = FrameStats(lastFrameTime: nil)
        XCTAssertEqual(e.evaluate(stats, now: t0, deviceConnected: true), .unknown)
        XCTAssertEqual(e.evaluate(stats, now: t0.addingTimeInterval(5), deviceConnected: true),
                       .noFrames(duration: 5))
    }

    func testBlackFrames() {
        var e = HealthEvaluator()
        let stats = FrameStats(lastFrameTime: t0, luminance: 5, frameCount: 100)
        if case .blackFrames = e.evaluate(stats, now: t0, deviceConnected: true) {} else {
            XCTFail("expected blackFrames")
        }
    }

    func testFrozenRequiresEnoughFramesAndAccumulatesDuration() {
        var e = HealthEvaluator()
        // Same hash but too few frames -> not frozen yet.
        let early = FrameStats(lastFrameTime: t0, luminance: 120, currentHash: 7, previousHash: 7, frameCount: 5)
        XCTAssertEqual(e.evaluate(early, now: t0, deviceConnected: true), .healthy)

        let frozen = FrameStats(lastFrameTime: t0, luminance: 120, currentHash: 7, previousHash: 7, frameCount: 200)
        XCTAssertEqual(e.evaluate(frozen, now: t0, deviceConnected: true), .frozenFrame(duration: 0))
        // Frames are still arriving (lastFrameTime advances) — content just isn't changing.
        let stillFrozen = FrameStats(lastFrameTime: t0.addingTimeInterval(10), luminance: 120,
                                     currentHash: 7, previousHash: 7, frameCount: 350)
        if case .frozenFrame(let d) = e.evaluate(stillFrozen, now: t0.addingTimeInterval(10), deviceConnected: true) {
            XCTAssertEqual(d, 10, accuracy: 0.01)
        } else {
            XCTFail("expected frozenFrame accumulating duration")
        }
    }

    // Regression: after the capture session restarts we must reset, so a stale
    // pre-recovery frame timestamp can't make a dead camera read healthy.
    func testResetClearsTimers() {
        var e = HealthEvaluator()
        _ = e.evaluate(FrameStats(lastFrameTime: nil), now: t0, deviceConnected: true) // starts noFrame clock
        e.reset()
        // After reset, "never received a frame" clock restarts from `now`, so it's unknown again.
        XCTAssertEqual(e.evaluate(FrameStats(lastFrameTime: nil), now: t0.addingTimeInterval(5), deviceConnected: true),
                       .unknown)
    }
}
