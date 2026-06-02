import Foundation

// MARK: - Camera Health

public enum CameraHealth: Equatable {
    case unknown
    case healthy
    case blackFrames(duration: TimeInterval)
    case frozenFrame(duration: TimeInterval)
    case noFrames(duration: TimeInterval)
    case disconnected

    public var label: String {
        switch self {
        case .unknown: return "Checking..."
        case .healthy: return "Healthy"
        case .blackFrames(let d): return "Black Frames (\(Int(d))s)"
        case .frozenFrame(let d): return "Frozen (\(Int(d))s)"
        case .noFrames(let d): return "No Frames (\(Int(d))s)"
        case .disconnected: return "Disconnected"
        }
    }

    public var isProblematic: Bool {
        switch self {
        case .blackFrames, .frozenFrame, .noFrames: return true
        default: return false
        }
    }
}

// MARK: - Recovery State

public enum RecoveryState: Equatable {
    case idle
    case killingServices
    case waitingForDisappearance
    case waitingForReappearance
    case validatingFrames
    case succeeded
    case failed(reason: String)
    case cooldown(until: Date)

    public var label: String {
        switch self {
        case .idle: return "Idle"
        case .killingServices: return "Killing services..."
        case .waitingForDisappearance: return "Waiting for device to drop..."
        case .waitingForReappearance: return "Waiting for reconnect..."
        case .validatingFrames: return "Validating camera output..."
        case .succeeded: return "Succeeded"
        case .failed(let reason): return "Failed: \(reason)"
        case .cooldown(let until):
            let remaining = max(0, Int(until.timeIntervalSinceNow))
            return "Cooldown (\(remaining)s)"
        }
    }

    /// True while a recovery sequence is mid-flight (kills / waits / validation).
    public var isActive: Bool {
        switch self {
        case .killingServices, .waitingForDisappearance, .waitingForReappearance, .validatingFrames:
            return true
        default:
            return false
        }
    }

    public var isCooldown: Bool {
        if case .cooldown = self { return true }
        return false
    }
}

// MARK: - System State

public enum ConnectionMode: Equatable {
    case wireless
    case wired
    case unknown

    public var label: String {
        switch self {
        case .wireless: return "Wireless"
        case .wired: return "Wired (USB)"
        case .unknown: return "Unknown"
        }
    }
}

public struct SystemState: Equatable {
    public var isClamshell: Bool
    public var isOnExternalPower: Bool
    public var connectionMode: ConnectionMode

    public init(isClamshell: Bool = false,
                isOnExternalPower: Bool = false,
                connectionMode: ConnectionMode = .unknown) {
        self.isClamshell = isClamshell
        self.isOnExternalPower = isOnExternalPower
        self.connectionMode = connectionMode
    }
}
