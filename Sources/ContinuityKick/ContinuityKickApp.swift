import SwiftUI
import AppKit
import UserNotifications
import ContinuityKickCore

@main
struct ContinuityKickApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate, ContinuityKickDelegate, MenuActions {
    private var statusItem: NSStatusItem?
    private var healthMonitor: CameraHealthMonitor!
    private var restarter: ServiceRestarter!
    private var systemMonitor: SystemStateMonitor!
    private var menuBuilder: MenuBuilder!

    private var autoRecoveryEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "autoRecoveryEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoRecoveryEnabled") }
    }

    // MARK: - App Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }

        // Setup components
        healthMonitor = CameraHealthMonitor()
        healthMonitor.delegate = self

        restarter = ServiceRestarter()
        restarter.delegate = self
        restarter.healthMonitor = healthMonitor

        systemMonitor = SystemStateMonitor()
        systemMonitor.delegate = self

        menuBuilder = MenuBuilder()
        menuBuilder.actions = self
        menuBuilder.autoRecoveryEnabled = autoRecoveryEnabled

        // Setup menu bar
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "camera.circle", accessibilityDescription: "ContinuityKick")
        }

        // Start monitoring
        healthMonitor.start()
        systemMonitor.start()

        updateUI()
    }

    func applicationWillTerminate(_ notification: Notification) {
        healthMonitor.stop()
        systemMonitor.stop()
    }

    // MARK: - ContinuityKickDelegate

    func cameraHealthDidChange(_ health: CameraHealth) {
        menuBuilder.cameraHealth = health
        menuBuilder.allDevices = healthMonitor.allDevices

        // Auto-recovery logic
        if autoRecoveryEnabled && !systemMonitor.isStabilizing {
            switch health {
            case .blackFrames(let duration) where duration > 3.0:
                restarter.attemptRecoveryIfAllowed()
            case .frozenFrame(let duration) where duration > 15.0:
                restarter.attemptRecoveryIfAllowed()
            case .noFrames(let duration) where duration > 5.0:
                restarter.attemptRecoveryIfAllowed()
            case .healthy:
                restarter.reportHealthy()
            default:
                break
            }

            if health.isProblematic {
                restarter.reportUnhealthy()
            }
        }

        updateUI()
    }

    func recoveryStateDidChange(_ state: RecoveryState) {
        menuBuilder.recoveryState = state
        menuBuilder.restartStatusSummary = restarter.statusSummary
        menuBuilder.lastActionSummary = restarter.lastActionSummary
        updateUI()
    }

    func systemStateDidChange(_ state: SystemState) {
        menuBuilder.systemState = state
        updateUI()
    }

    // MARK: - MenuActions

    func manualRestart(full: Bool) {
        restarter.manualRestart(full: full)
    }

    func toggleAutoRecovery() {
        autoRecoveryEnabled.toggle()
        menuBuilder.autoRecoveryEnabled = autoRecoveryEnabled
        if autoRecoveryEnabled {
            restarter.resetAttemptCount()
        }
        updateUI()
    }

    func refreshCameras() {
        healthMonitor.start()
        systemMonitor.refresh()
        updateUI()
    }

    func quit() {
        NSApp.terminate(nil)
    }

    // MARK: - UI Updates

    private func updateUI() {
        let (symbolName, tintColor) = menuBuilder.statusIcon(
            for: menuBuilder.cameraHealth,
            recovery: menuBuilder.recoveryState
        )

        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "ContinuityKick")
            button.contentTintColor = tintColor
        }

        statusItem?.menu = menuBuilder.buildMenu()
    }
}
