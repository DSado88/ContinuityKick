import Foundation
import UserNotifications
import ContinuityKickCore

class ServiceRestarter {
    weak var delegate: ContinuityKickDelegate?
    weak var healthMonitor: CameraHealthMonitor?

    private let policy = RecoveryPolicy()
    private let reaper: DaemonReaper
    /// Returns true when `avconferenced` is carrying a live call we shouldn't disrupt.
    private let isCallActive: @Sendable () -> Bool

    private var recoveryTask: Task<Void, Never>?
    private var cooldownTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    private var attemptCount: Int = 0
    private var lastHealthyTime: Date?
    private var lastRestartTime: Date?
    private var lastRestartOutcome: RecoveryState = .idle
    private var lastReapSummary: String?

    init(runner: CommandRunning = SystemCommandRunner(),
         isCallActive: @escaping @Sendable () -> Bool = { CallAudioProbe.isAvconferencedInCall() }) {
        self.reaper = DaemonReaper(runner: runner)
        self.isCallActive = isCallActive
    }

    /// All mutations happen on the main thread, so the didSet delegate call is
    /// always main-thread.
    private(set) var currentState: RecoveryState = .idle {
        didSet {
            guard currentState != oldValue else { return }
            delegate?.recoveryStateDidChange(currentState)
        }
    }

    // MARK: - Public Interface

    /// Automatic recovery — respects the attempt cap and any active cooldown.
    func attemptRecoveryIfAllowed() {
        guard policy.canAutoAttempt(state: currentState, attemptCount: attemptCount, now: Date()) else { return }
        attemptRecovery(full: false)
    }

    /// Manual restart — bypasses the auto-attempt limit and any pending cooldown,
    /// but won't interrupt a sequence already in flight.
    func manualRestart(full: Bool) {
        guard !currentState.isActive else { return }
        cancelCooldown()
        attemptRecovery(full: full)
    }

    /// Camera has been healthy — reset backoff once health is sustained.
    func reportHealthy() {
        if lastHealthyTime == nil {
            lastHealthyTime = Date()
        } else if let since = lastHealthyTime,
                  Date().timeIntervalSince(since) > policy.healthResetWindow {
            attemptCount = 0
            lastHealthyTime = Date()
        }
    }

    func reportUnhealthy() {
        lastHealthyTime = nil
    }

    // MARK: - Recovery Sequence

    private func attemptRecovery(full: Bool) {
        guard recoveryTask == nil else { return }

        cancelCooldown()
        idleTask?.cancel()
        idleTask = nil
        healthMonitor?.isPaused = true

        recoveryTask = Task { [weak self] in
            await self?.runRecoverySequence(full: full)
            // Always clear the in-flight task and *always* unpause monitoring,
            // even on the failure path — otherwise health monitoring would stay
            // paused forever after a failed reconnect.
            guard let self else { return }
            await MainActor.run {
                self.recoveryTask = nil
                self.healthMonitor?.isPaused = false
            }
        }
    }

    private func runRecoverySequence(full: Bool) async {
        await MainActor.run {
            self.attemptCount += 1
            self.lastRestartTime = Date()
        }

        // Phase 1: kill services. The blocking `killall`/`osascript` calls run on a
        // detached task (off the main thread); the Sendable result comes back and is
        // stored on main, so no shared state is mutated concurrently.
        await setState(.killingServices)
        let reaper = self.reaper
        let isCallActive = self.isCallActive
        let summary: String = await Task.detached {
            // Spare avconferenced if it's carrying a live call — killing it would
            // break another app's call-audio capture (e.g. Orchid) and the call's
            // PID would change underneath it. The other daemons + session bounce
            // still run, so camera recovery is only mildly weakened.
            let skip: [String: String] = isCallActive() ? ["avconferenced": "call active"] : [:]
            if full {
                let u = ReapSummary.describe(reaper.reapUserSpace(skip: skip))
                let p = ReapSummary.describe(reaper.reapPrivileged())
                return "\(u); \(p)"
            } else {
                return ReapSummary.describe(reaper.reapUserSpace(skip: skip))
            }
        }.value
        await MainActor.run {
            self.lastReapSummary = summary
            // Bounce our own capture session too (pure user-space lever).
            self.healthMonitor?.restartCaptureSession()
        }

        // Phase 2: wait for the device to drop (best-effort; wired may persist).
        await setState(.waitingForDisappearance)
        _ = await waitForCondition(timeout: 5.0, interval: 0.25) { [weak self] in
            guard let self else { return false }
            return await MainActor.run { self.healthMonitor?.checkDevicePresent() == false }
        }

        // Phase 3: wait for the device to come back.
        await setState(.waitingForReappearance)
        let reappeared = await waitForCondition(timeout: 15.0, interval: 0.5) { [weak self] in
            guard let self else { return false }
            return await MainActor.run { self.healthMonitor?.checkDevicePresent() == true }
        }

        guard reappeared else {
            await finishFailure(reason: "Camera did not reconnect")
            await enterCooldown()
            return
        }

        // Phase 4: validate *fresh* frames. Reset stale analysis state first.
        await setState(.validatingFrames)
        await MainActor.run { self.healthMonitor?.resetForValidation() }

        let healthy = await waitForCondition(timeout: 10.0, interval: 0.5) { [weak self] in
            guard let self else { return false }
            return await MainActor.run { self.healthMonitor?.forceEvaluate() == .healthy }
        }
        let health = await MainActor.run { self.healthMonitor?.forceEvaluate() ?? .unknown }

        if healthy {
            let body = "Camera restored (\(lastReapSummary ?? "restart")). If your video app still shows black, switch cameras or restart the app."
            await MainActor.run {
                // Set outcome BEFORE the state change so the didSet→delegate→menu
                // read sees the fresh "Succeeded", not the previous outcome.
                self.lastRestartOutcome = .succeeded
                self.attemptCount = 0
                self.currentState = .succeeded
                self.scheduleReturnToIdle()
            }
            sendNotification(title: "ContinuityKick", body: body)
        } else {
            await finishFailure(reason: "Camera back but producing \(health.label.lowercased())")
            sendNotification(
                title: "ContinuityKick",
                body: "Recovery failed: \(health.label). Will retry after cooldown."
            )
            await enterCooldown()
        }
    }

    // MARK: - Helpers

    @MainActor
    private func setState(_ state: RecoveryState) {
        currentState = state
    }

    @MainActor
    private func finishFailure(reason: String) {
        // Outcome before state so the menu reads the new failure, not the old outcome.
        lastRestartOutcome = .failed(reason: reason)
        currentState = .failed(reason: reason)
    }

    /// Show ".succeeded" briefly, then return to idle. Runs as a detached deferred
    /// task so `runRecoverySequence` can return immediately — otherwise the in-flight
    /// `recoveryTask` would stay non-nil and silently swallow a manual restart during
    /// the success window.
    @MainActor
    private func scheduleReturnToIdle() {
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, let self else { return }
            await MainActor.run {
                if case .succeeded = self.currentState { self.currentState = .idle }
                self.idleTask = nil
            }
        }
    }

    private func waitForCondition(timeout: TimeInterval, interval: TimeInterval,
                                  condition: @escaping () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        let intervalNanos = UInt64(interval * 1_000_000_000)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: intervalNanos)
        }
        return false
    }

    private func enterCooldown() async {
        let interval = policy.cooldownInterval(forAttemptCount: attemptCount)
        guard interval > 0 else {
            await setState(.idle)
            return
        }
        let until = Date().addingTimeInterval(interval)
        await setState(.cooldown(until: until))

        await MainActor.run {
            self.cooldownTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                await MainActor.run {
                    if case .cooldown = self.currentState { self.currentState = .idle }
                    self.cooldownTask = nil
                }
            }
        }
    }

    private func cancelCooldown() {
        cooldownTask?.cancel()
        cooldownTask = nil
    }

    private func sendNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - Status for Menu

    var statusSummary: String? {
        guard let time = lastRestartTime else { return nil }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        let relative = formatter.localizedString(for: time, relativeTo: Date())
        return "Last restart: \(relative) — \(lastRestartOutcome.label)"
    }

    var lastActionSummary: String? { lastReapSummary }

    var isAutoRecoveryExhausted: Bool { policy.isAutoExhausted(attemptCount: attemptCount) }

    func resetAttemptCount() { attemptCount = 0 }
}
