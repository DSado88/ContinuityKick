import AppKit
import AVFoundation
import ContinuityKickCore

protocol MenuActions: AnyObject {
    func manualRestart(full: Bool)
    func toggleAutoRecovery()
    func refreshCameras()
    func quit()
}

class MenuBuilder {
    weak var actions: MenuActions?

    // State (updated by AppDelegate)
    var cameraHealth: CameraHealth = .disconnected
    var recoveryState: RecoveryState = .idle
    var systemState: SystemState = SystemState()
    var allDevices: [AVCaptureDevice] = []
    var autoRecoveryEnabled: Bool = true
    var restartStatusSummary: String?
    var lastActionSummary: String?

    func buildMenu() -> NSMenu {
        let menu = NSMenu()

        // --- Camera Health ---
        addHeader(menu, title: "Camera Health")

        if allDevices.isEmpty {
            addDisabledItem(menu, title: "  No cameras found")
        } else {
            for device in allDevices {
                let isContinuity = device.deviceType == .continuityCamera
                let healthStr = isContinuity ? " — \(cameraHealth.label)" : ""
                let icon = iconForDevice(device)
                let title = "\(icon) \(device.localizedName)\(healthStr)"
                addDisabledItem(menu, title: title)
            }
        }

        // --- Recovery state (if active) ---
        if recoveryState.isActive {
            menu.addItem(NSMenuItem.separator())
            addDisabledItem(menu, title: "Recovery: \(recoveryState.label)")
        }

        menu.addItem(NSMenuItem.separator())

        // --- System Info (when relevant) ---
        if systemState.isClamshell || systemState.connectionMode != .unknown {
            if systemState.connectionMode != .unknown {
                addDisabledItem(menu, title: "Connection: \(systemState.connectionMode.label)")
            }
            if systemState.isClamshell && systemState.connectionMode == .wireless {
                addDisabledItem(menu, title: "  Clamshell + Wireless — recommend USB")
            }
            menu.addItem(NSMenuItem.separator())
        }

        // --- Actions ---
        let refreshItem = NSMenuItem(
            title: "Refresh Cameras",
            action: #selector(MenuTarget.refreshCameras),
            keyEquivalent: "f"
        )
        refreshItem.keyEquivalentModifierMask = [.command]
        refreshItem.target = menuTarget
        menu.addItem(refreshItem)

        menu.addItem(NSMenuItem.separator())

        let restartItem = NSMenuItem(
            title: "Restart Camera Services",
            action: #selector(MenuTarget.restartServices),
            keyEquivalent: "r"
        )
        restartItem.keyEquivalentModifierMask = [.command]
        restartItem.target = menuTarget
        restartItem.isEnabled = !recoveryState.isActive
        menu.addItem(restartItem)

        let fullRestartItem = NSMenuItem(
            title: "Full Restart (+ Bluetooth)",
            action: #selector(MenuTarget.fullRestartServices),
            keyEquivalent: "R"
        )
        fullRestartItem.keyEquivalentModifierMask = [.command, .shift]
        fullRestartItem.target = menuTarget
        fullRestartItem.isEnabled = !recoveryState.isActive
        menu.addItem(fullRestartItem)

        // Restart status
        if let summary = restartStatusSummary {
            addDisabledItem(menu, title: summary)
        }
        if let action = lastActionSummary {
            addDisabledItem(menu, title: "  \(action)")
        }

        menu.addItem(NSMenuItem.separator())

        // Auto-recovery toggle
        let autoItem = NSMenuItem(
            title: "Auto-Recovery: \(autoRecoveryEnabled ? "On" : "Off")",
            action: #selector(MenuTarget.toggleAutoRecovery),
            keyEquivalent: "a"
        )
        autoItem.keyEquivalentModifierMask = [.command]
        autoItem.target = menuTarget
        if autoRecoveryEnabled {
            autoItem.state = .on
        }
        menu.addItem(autoItem)

        menu.addItem(NSMenuItem.separator())

        // Quit
        let quitItem = NSMenuItem(
            title: "Quit",
            action: #selector(MenuTarget.quit),
            keyEquivalent: "q"
        )
        quitItem.target = menuTarget
        menu.addItem(quitItem)

        return menu
    }

    // MARK: - Status Icon

    func statusIcon(for health: CameraHealth, recovery: RecoveryState) -> (symbolName: String, tintColor: NSColor?) {
        if recovery.isActive {
            return ("arrow.triangle.2.circlepath.camera", .systemOrange)
        }

        if case .cooldown = recovery {
            return ("camera.circle.fill", .systemYellow)
        }

        switch health {
        case .healthy:
            return ("camera.circle.fill", .systemGreen)
        case .blackFrames, .frozenFrame, .noFrames:
            return ("camera.circle.fill", .systemRed)
        case .disconnected:
            return ("camera.circle", nil)
        case .unknown:
            return ("camera.circle", .systemGray)
        }
    }

    // MARK: - Helpers

    private func addHeader(_ menu: NSMenu, title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        menu.addItem(item)
    }

    private func addDisabledItem(_ menu: NSMenu, title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        menu.addItem(item)
    }

    private func iconForDevice(_ device: AVCaptureDevice) -> String {
        switch device.deviceType {
        case .continuityCamera:
            switch cameraHealth {
            case .healthy: return "🟢"
            case .blackFrames, .frozenFrame, .noFrames: return "🔴"
            case .disconnected: return "⚪️"
            case .unknown: return "🟡"
            }
        case .builtInWideAngleCamera:
            return "💻"
        default:
            return "📷"
        }
    }

    // MARK: - Menu Target (NSObject for selector-based actions)

    private lazy var menuTarget = MenuTarget(builder: self)
}

/// NSObject subclass to handle menu item selectors
class MenuTarget: NSObject {
    weak var builder: MenuBuilder?

    init(builder: MenuBuilder) {
        self.builder = builder
    }

    @objc func restartServices() {
        builder?.actions?.manualRestart(full: false)
    }

    @objc func fullRestartServices() {
        builder?.actions?.manualRestart(full: true)
    }

    @objc func toggleAutoRecovery() {
        builder?.actions?.toggleAutoRecovery()
    }

    @objc func refreshCameras() {
        builder?.actions?.refreshCameras()
    }

    @objc func quit() {
        builder?.actions?.quit()
    }
}
