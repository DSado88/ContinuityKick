import Foundation

/// Snapshot of frame-analysis state, captured under lock on the capture queue
/// and handed to the evaluator. Pure data — no AVFoundation types.
public struct FrameStats: Equatable {
    /// Timestamp of the most recent frame delivered, or nil if none yet.
    public var lastFrameTime: Date?
    /// Mean luminance (0–255) of the most recently analyzed frame.
    public var luminance: Double
    /// Hash of the most recently analyzed frame.
    public var currentHash: Int
    /// Hash of the previous analyzed frame.
    public var previousHash: Int
    /// Total frames delivered since the session (re)started.
    public var frameCount: Int

    public init(lastFrameTime: Date? = nil,
                luminance: Double = 0,
                currentHash: Int = 0,
                previousHash: Int = -1,
                frameCount: Int = 0) {
        self.lastFrameTime = lastFrameTime
        self.luminance = luminance
        self.currentHash = currentHash
        self.previousHash = previousHash
        self.frameCount = frameCount
    }
}

public struct HealthThresholds {
    /// Mean-luminance below this is considered a black frame.
    public var blackLuminance: Double
    /// No frame for longer than this (seconds) is "no frames".
    public var noFrameTimeout: TimeInterval
    /// Frozen detection requires at least this many frames analyzed first,
    /// so a freshly started stream isn't flagged.
    public var frozenMinFrameCount: Int

    public init(blackLuminance: Double = 15.0,
                noFrameTimeout: TimeInterval = 3.0,
                frozenMinFrameCount: Int = 30) {
        self.blackLuminance = blackLuminance
        self.noFrameTimeout = noFrameTimeout
        self.frozenMinFrameCount = frozenMinFrameCount
    }
}

/// Pure, deterministic translation of frame statistics into a `CameraHealth`.
///
/// Holds the "problem started at" timestamps so durations accumulate across
/// calls, but takes `now` as a parameter so it is fully testable without a clock.
/// Reset it (`reset()`) whenever the capture session restarts so stale frame
/// data can't make a dead camera read as healthy.
public struct HealthEvaluator {
    public var thresholds: HealthThresholds

    private var blackStartTime: Date?
    private var frozenStartTime: Date?
    private var noFrameStartTime: Date?

    public init(thresholds: HealthThresholds = HealthThresholds()) {
        self.thresholds = thresholds
    }

    public mutating func reset() {
        blackStartTime = nil
        frozenStartTime = nil
        noFrameStartTime = nil
    }

    /// Evaluate health from a frame snapshot. `deviceConnected == false` short-circuits
    /// to `.disconnected`.
    public mutating func evaluate(_ stats: FrameStats, now: Date, deviceConnected: Bool) -> CameraHealth {
        guard deviceConnected else {
            reset()
            return .disconnected
        }

        // 1) No frames arriving.
        if let last = stats.lastFrameTime {
            let elapsed = now.timeIntervalSince(last)
            if elapsed > thresholds.noFrameTimeout {
                if noFrameStartTime == nil { noFrameStartTime = last }
                return .noFrames(duration: now.timeIntervalSince(noFrameStartTime!))
            }
        } else {
            // Never received a frame.
            if noFrameStartTime == nil { noFrameStartTime = now }
            let duration = now.timeIntervalSince(noFrameStartTime!)
            return duration > thresholds.noFrameTimeout ? .noFrames(duration: duration) : .unknown
        }
        noFrameStartTime = nil

        // 2) Black frames.
        if stats.luminance < thresholds.blackLuminance {
            if blackStartTime == nil { blackStartTime = now }
            frozenStartTime = nil
            return .blackFrames(duration: now.timeIntervalSince(blackStartTime!))
        }
        blackStartTime = nil

        // 3) Frozen frames — identical content hash across analyzed frames,
        // once enough frames have been seen to trust the comparison.
        if stats.currentHash == stats.previousHash && stats.frameCount > thresholds.frozenMinFrameCount {
            if frozenStartTime == nil { frozenStartTime = now }
            return .frozenFrame(duration: now.timeIntervalSince(frozenStartTime!))
        }
        frozenStartTime = nil

        return .healthy
    }
}
