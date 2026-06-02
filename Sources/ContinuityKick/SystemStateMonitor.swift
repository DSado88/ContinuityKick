import AppKit
import IOKit.ps
import ContinuityKickCore

class SystemStateMonitor {
    weak var delegate: ContinuityKickDelegate?

    private var pollTimer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?

    /// Background queue for the slow `system_profiler` USB probe so it never
    /// blocks the main thread / menu.
    private let probeQueue = DispatchQueue(label: "com.continuityKick.usbProbe", qos: .utility)
    private var lastConnectionMode: ConnectionMode = .unknown

    /// Set by AppDelegate to suppress auto-recovery after wake.
    var isStabilizing: Bool = false

    private(set) var currentState = SystemState() {
        didSet {
            if currentState != oldValue {
                delegate?.systemStateDidChange(currentState)
            }
        }
    }

    func start() {
        refresh()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            self?.refresh()
        }

        let center = NSWorkspace.shared.notificationCenter
        wakeObserver = center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleWake()
        }
        sleepObserver = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleSleep()
        }
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        let center = NSWorkspace.shared.notificationCenter
        if let obs = wakeObserver { center.removeObserver(obs) }
        if let obs = sleepObserver { center.removeObserver(obs) }
    }

    /// Fast synchronous bits (power + displays) update immediately on the main
    /// thread; the slow USB probe runs in the background and updates when done.
    func refresh() {
        let onPower = isOnExternalPower()
        let hasExternal = hasExternalDisplay()
        let builtInOff = !isBuiltInDisplayActive()

        currentState = SystemState(
            isClamshell: onPower && hasExternal && builtInOff,
            isOnExternalPower: onPower,
            connectionMode: lastConnectionMode
        )

        probeQueue.async { [weak self] in
            guard let self else { return }
            let mode = self.detectConnectionMode()
            DispatchQueue.main.async {
                self.lastConnectionMode = mode
                var state = self.currentState
                state.connectionMode = mode
                self.currentState = state
            }
        }
    }

    // MARK: - Sleep/Wake

    private func handleWake() {
        isStabilizing = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) { [weak self] in
            self?.isStabilizing = false
            self?.refresh()
        }
    }

    private func handleSleep() {
        // Nothing to do — health monitor will detect disconnection.
    }

    // MARK: - Power Detection

    private func isOnExternalPower() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return false
        }
        for source in sources {
            guard let desc = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            if let powerSource = desc[kIOPSPowerSourceStateKey as String] as? String,
               powerSource == kIOPSACPowerValue as String {
                return true
            }
        }
        if let adapter = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any],
           !adapter.isEmpty {
            return true
        }
        return false
    }

    // MARK: - Display Detection

    private func hasExternalDisplay() -> Bool {
        displays().contains { CGDisplayIsBuiltin($0) == 0 }
    }

    private func isBuiltInDisplayActive() -> Bool {
        displays().contains { CGDisplayIsBuiltin($0) != 0 }
    }

    private func displays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }

    // MARK: - Connection Mode Detection (runs on probeQueue)

    private func detectConnectionMode() -> ConnectionMode {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        task.arguments = ["SPUSBDataType", "-detailLevel", "mini"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            if let output = String(data: data, encoding: .utf8),
               output.lowercased().contains("iphone") {
                return .wired
            }
        } catch {
            return .unknown
        }
        return .wireless
    }
}
