import Foundation

/// Outcome of attempting to kill one daemon.
public struct DaemonKillResult: Equatable {
    public enum Status: Equatable {
        case killed            // process existed and was signalled
        case notRunning        // nothing to kill (benign)
        case permissionDenied  // owned by another user / root
        case skipped(String)   // deliberately not killed (e.g. active call audio)
        case error(String)     // anything else
    }

    public let name: String
    public let status: Status

    public init(name: String, status: Status) {
        self.name = name
        self.status = status
    }

    public var didSomething: Bool { status == .killed }
}

/// Result of the privileged ("Full Restart") sweep.
public struct PrivilegedReapResult: Equatable {
    public enum Status: Equatable {
        case ran               // admin script executed
        case cancelled         // user dismissed the auth prompt
        case error(String)
    }

    /// Daemons the script targeted (best-effort, discovered at call time).
    public let targeted: [String]
    public let status: Status

    public init(targeted: [String], status: Status) {
        self.targeted = targeted
        self.status = status
    }
}

/// Knows *which* processes to kill on modern macOS and how to kill them.
///
/// Two tiers:
///  - user-space daemons we own (uid 501) and can `killall` directly,
///  - the camera-HW daemons (`cameracaptured`, `applehNNcamerad`) and `bluetoothd`,
///    which are root / `_cmiodalassistants`-owned and require an admin prompt.
public struct DaemonReaper: Sendable {
    private let runner: CommandRunning

    /// User-owned Continuity daemons. `launchd` respawns them; bouncing
    /// `avconferenced` in particular forces the Continuity video transport to
    /// rebuild. These are the daemons actually present & killable on macOS 14–26.
    public static let userSpaceDaemons = [
        "avconferenced",
        "ContinuityCaptureAgent",
        "sharingd",
        "rapportd",
    ]

    public init(runner: CommandRunning) {
        self.runner = runner
    }

    // MARK: - Tier 1: user-space

    /// Kill the user-space daemons, except any named in `skip` (which are reported
    /// `.skipped`). Used to spare `avconferenced` when it's actively carrying a
    /// FaceTime/Phone call so we don't clobber another app's call-audio capture.
    public func reapUserSpace(skip: [String: String] = [:]) -> [DaemonKillResult] {
        Self.userSpaceDaemons.map { name in
            if let reason = skip[name] {
                return DaemonKillResult(name: name, status: .skipped(reason))
            }
            return DaemonKillResult(name: name, status: Self.classifyKillall(runner.run("/usr/bin/killall", [name])))
        }
    }

    static func classifyKillall(_ result: CommandResult) -> DaemonKillResult.Status {
        if result.exitCode == 0 { return .killed }
        let err = result.stderr.lowercased()
        if err.contains("no matching processes") || err.contains("no such process") {
            return .notRunning
        }
        if err.contains("operation not permitted") || err.contains("not permitted") {
            return .permissionDenied
        }
        return .error(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - Tier 2: privileged camera-HW reset

    /// Discover the running camera-HW daemons by exact name so we kill whatever
    /// this chip/OS actually uses (`appleh13camerad`, `appleh16camerad`, …)
    /// rather than a hardcoded guess.
    public func discoverCameraHWDaemons() -> [String] {
        let result = runner.run("/bin/ps", ["-axo", "comm="])
        guard result.succeeded else { return [] }
        return Self.parseCameraHWDaemons(fromPSOutput: result.stdout)
    }

    static func parseCameraHWDaemons(fromPSOutput output: String) -> [String] {
        var names: [String] = []
        var seen = Set<String>()
        for line in output.split(whereSeparator: \.isNewline) {
            let path = line.trimmingCharacters(in: .whitespaces)
            guard !path.isEmpty else { continue }
            // `comm=` yields the full executable path; take the last component.
            let name = String(path.split(separator: "/").last ?? Substring(path))
            guard isCameraHWDaemon(name), !seen.contains(name) else { continue }
            seen.insert(name)
            names.append(name)
        }
        return names
    }

    static func isCameraHWDaemon(_ name: String) -> Bool {
        if name == "cameracaptured" { return true }
        // appleh<digits>camerad, e.g. appleh13camerad / appleh16camerad
        guard name.hasPrefix("appleh"), name.hasSuffix("camerad") else { return false }
        let middle = name.dropFirst("appleh".count).dropLast("camerad".count)
        return !middle.isEmpty && middle.allSatisfy(\.isNumber)
    }

    /// Run the privileged sweep: kill the camera-HW daemons and bounce Bluetooth.
    /// Triggers a single admin auth prompt. `launchd` respawns the daemons clean.
    public func reapPrivileged() -> PrivilegedReapResult {
        var targets = discoverCameraHWDaemons()
        // Fall back to the common modern names if discovery came up empty
        // (e.g. ps blocked) so the sweep still attempts something useful.
        if targets.isEmpty {
            targets = ["cameracaptured", "appleh16camerad", "appleh13camerad"]
        }

        // `; true` so the script exits 0 even when a target is already gone —
        // otherwise osascript reports a spurious failure for the whole sweep.
        let killCmd = "/usr/bin/killall \(targets.joined(separator: " ")) 2>/dev/null"
        let btCmd = "/usr/bin/pkill -HUP bluetoothd 2>/dev/null"
        let script = "\(killCmd); \(btCmd); true"

        let result = runner.runPrivileged(shellScript: script)
        let reported = targets + ["bluetoothd"]

        if result.succeeded {
            return PrivilegedReapResult(targeted: reported, status: .ran)
        }
        // osascript reports user cancellation as -128.
        let combined = (result.stdout + result.stderr).lowercased()
        if combined.contains("-128") || combined.contains("user canceled") || combined.contains("user cancelled") {
            return PrivilegedReapResult(targeted: reported, status: .cancelled)
        }
        return PrivilegedReapResult(
            targeted: reported,
            status: .error(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        )
    }
}

// MARK: - Summarizing for the menu / notifications

public enum ReapSummary {
    /// One-line human summary of a user-space sweep.
    public static func describe(_ results: [DaemonKillResult]) -> String {
        let killed = results.filter { $0.status == .killed }.map(\.name)
        let denied = results.filter { $0.status == .permissionDenied }.map(\.name)
        let skipped = results.compactMap { r -> String? in
            if case .skipped = r.status { return r.name }
            return nil
        }
        var parts: [String] = []
        if killed.isEmpty {
            parts.append("no daemons needed killing")
        } else {
            parts.append("killed \(killed.joined(separator: ", "))")
        }
        if !skipped.isEmpty {
            parts.append("skipped \(skipped.joined(separator: ", ")) (call active)")
        }
        if !denied.isEmpty {
            parts.append("denied: \(denied.joined(separator: ", "))")
        }
        return parts.joined(separator: "; ")
    }

    public static func describe(_ result: PrivilegedReapResult) -> String {
        switch result.status {
        case .ran:
            return "reset \(result.targeted.joined(separator: ", "))"
        case .cancelled:
            return "admin prompt cancelled"
        case .error(let msg):
            return "privileged reset failed: \(msg)"
        }
    }
}
