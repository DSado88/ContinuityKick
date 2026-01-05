import SwiftUI
import AppKit
import UserNotifications
import AVFoundation

@main
struct ContinuityKickApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

struct CameraInfo {
    let name: String
    let type: CameraType
    let isConnected: Bool
    let uniqueID: String

    enum CameraType {
        case builtIn
        case continuity
        case external

        var icon: String {
            switch self {
            case .builtIn: return "laptopcomputer"
            case .continuity: return "iphone"
            case .external: return "web.camera"
            }
        }

        var label: String {
            switch self {
            case .builtIn: return "Built-in"
            case .continuity: return "Continuity"
            case .external: return "External"
            }
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem?
    var lastRestartTime: Date?
    var refreshTimer: Timer?
    var cameras: [CameraInfo] = []
    var deviceObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Hide dock icon
        NSApp.setActivationPolicy(.accessory)

        // Request notification permission
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }

        setupMenuBar()
        refreshCameras()

        // Observe device connections/disconnections
        deviceObserver = NotificationCenter.default.addObserver(
            forName: .AVCaptureDeviceWasConnected,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshCameras()
        }

        NotificationCenter.default.addObserver(
            forName: .AVCaptureDeviceWasDisconnected,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshCameras()
        }

        // Also refresh periodically (every 10 seconds) as backup
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [weak self] _ in
            self?.refreshCameras()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        refreshTimer?.invalidate()
        if let observer = deviceObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "camera.circle", accessibilityDescription: "Continuity Kick")
        }

        updateMenu()
    }

    func refreshCameras() {
        let discoverySession = AVCaptureDevice.DiscoverySession(
            deviceTypes: [
                .builtInWideAngleCamera,
                .continuityCamera,
                .external
            ],
            mediaType: .video,
            position: .unspecified
        )

        cameras = discoverySession.devices.map { device in
            let type: CameraInfo.CameraType
            switch device.deviceType {
            case .builtInWideAngleCamera:
                type = .builtIn
            case .continuityCamera:
                type = .continuity
            default:
                type = .external
            }

            return CameraInfo(
                name: device.localizedName,
                type: type,
                isConnected: device.isConnected,
                uniqueID: device.uniqueID
            )
        }

        updateStatusIcon()
        updateMenu()
    }

    func updateStatusIcon() {
        let hasContinuity = cameras.contains { $0.type == .continuity && $0.isConnected }

        DispatchQueue.main.async {
            if let button = self.statusItem?.button {
                let symbolName = hasContinuity ? "camera.circle.fill" : "camera.circle"
                button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Continuity Kick")

                // Add green tint when continuity camera is connected
                if hasContinuity {
                    button.contentTintColor = .systemGreen
                } else {
                    button.contentTintColor = nil
                }
            }
        }
    }

    func updateMenu() {
        let menu = NSMenu()

        // Connected Cameras section
        let camerasHeader = NSMenuItem(title: "Connected Cameras", action: nil, keyEquivalent: "")
        camerasHeader.isEnabled = false
        menu.addItem(camerasHeader)

        if cameras.isEmpty {
            let noCameras = NSMenuItem(title: "  No cameras found", action: nil, keyEquivalent: "")
            noCameras.isEnabled = false
            menu.addItem(noCameras)
        } else {
            for camera in cameras {
                let statusEmoji = camera.isConnected ? "🟢" : "⚪️"
                let item = NSMenuItem(
                    title: "\(statusEmoji) \(camera.name) (\(camera.type.label))",
                    action: nil,
                    keyEquivalent: ""
                )
                item.isEnabled = false
                menu.addItem(item)
            }
        }

        menu.addItem(NSMenuItem.separator())

        // Refresh cameras
        let refreshItem = NSMenuItem(
            title: "Refresh Cameras",
            action: #selector(refreshCamerasAction),
            keyEquivalent: "f"
        )
        refreshItem.keyEquivalentModifierMask = [.command]
        refreshItem.target = self
        menu.addItem(refreshItem)

        menu.addItem(NSMenuItem.separator())

        // Quick restart (most common)
        let quickRestart = NSMenuItem(
            title: "Restart Camera Services",
            action: #selector(restartCameraServices),
            keyEquivalent: "r"
        )
        quickRestart.keyEquivalentModifierMask = [.command]
        quickRestart.target = self
        menu.addItem(quickRestart)

        // Full restart including Bluetooth
        let fullRestart = NSMenuItem(
            title: "Full Restart (+ Bluetooth)",
            action: #selector(fullRestartServices),
            keyEquivalent: "R"
        )
        fullRestart.keyEquivalentModifierMask = [.command, .shift]
        fullRestart.target = self
        menu.addItem(fullRestart)

        menu.addItem(NSMenuItem.separator())

        // Status
        if let lastRestart = lastRestartTime {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .abbreviated
            let relativeTime = formatter.localizedString(for: lastRestart, relativeTo: Date())
            let statusItem = NSMenuItem(title: "Last restart: \(relativeTime)", action: nil, keyEquivalent: "")
            statusItem.isEnabled = false
            menu.addItem(statusItem)
            menu.addItem(NSMenuItem.separator())
        }

        // Quit
        let quitItem = NSMenuItem(title: "Quit", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem?.menu = menu
    }

    @objc func refreshCamerasAction() {
        refreshCameras()
    }

    @objc func restartCameraServices() {
        setStatusIcon(restarting: true)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let services = [
                "ContinuityCaptureAgent",
                "rapportd",
                "sharingd",
                "mediacontinuityd"
            ]

            for service in services {
                self?.killProcess(named: service)
            }

            // Wait for services to restart
            Thread.sleep(forTimeInterval: 2.0)

            DispatchQueue.main.async {
                self?.lastRestartTime = Date()
                self?.refreshCameras()
                self?.showNotification(title: "Continuity Kick", body: "Camera services restarted")
            }
        }
    }

    @objc func fullRestartServices() {
        setStatusIcon(restarting: true)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Kill camera services
            let services = [
                "ContinuityCaptureAgent",
                "rapportd",
                "sharingd",
                "mediacontinuityd",
                "VDCAssistant",
                "AppleCameraAssistant"
            ]

            for service in services {
                self?.killProcess(named: service)
            }

            // Signal bluetoothd to refresh (HUP signal)
            self?.signalProcess(named: "bluetoothd", signal: SIGHUP)

            // Wait for services to restart
            Thread.sleep(forTimeInterval: 3.0)

            DispatchQueue.main.async {
                self?.lastRestartTime = Date()
                self?.refreshCameras()
                self?.showNotification(title: "Continuity Kick", body: "Full restart complete (including Bluetooth refresh)")
            }
        }
    }

    func killProcess(named name: String) {
        let task = Process()
        task.launchPath = "/usr/bin/killall"
        task.arguments = [name]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try? task.run()
        task.waitUntilExit()
    }

    func signalProcess(named name: String, signal: Int32) {
        let task = Process()
        task.launchPath = "/usr/bin/pkill"
        task.arguments = ["-\(signal)", name]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try? task.run()
        task.waitUntilExit()
    }

    func setStatusIcon(restarting: Bool) {
        DispatchQueue.main.async {
            if let button = self.statusItem?.button {
                button.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath.camera", accessibilityDescription: "Restarting...")
                button.contentTintColor = .systemOrange
            }
        }
    }

    func showNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )

        UNUserNotificationCenter.current().add(request)
    }

    @objc func quitApp() {
        NSApp.terminate(nil)
    }
}
