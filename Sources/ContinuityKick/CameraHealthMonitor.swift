import AVFoundation
import CoreVideo
import ContinuityKickCore

/// UI/recovery glue. References Core value types (`CameraHealth` etc.).
protocol ContinuityKickDelegate: AnyObject {
    func cameraHealthDidChange(_ health: CameraHealth)
    func recoveryStateDidChange(_ state: RecoveryState)
    func systemStateDidChange(_ state: SystemState)
}

// MARK: - Camera Health Monitor

class CameraHealthMonitor: NSObject {
    weak var delegate: ContinuityKickDelegate?

    // Session control (config / start / stop) runs here.
    private let sessionQueue = DispatchQueue(label: "com.continuityKick.camera.control", qos: .userInitiated)
    // The sample-buffer delegate runs on a SEPARATE queue. `stopRunning()` blocks
    // until in-flight delegate callbacks drain; calling it from the delegate's own
    // queue deadlocks (per Apple's docs), so the two must not be the same queue.
    private let outputQueue = DispatchQueue(label: "com.continuityKick.camera.output", qos: .userInitiated)
    private var captureSession: AVCaptureSession?
    private var videoOutput: AVCaptureVideoDataOutput?
    private var discoverySession: AVCaptureDevice.DiscoverySession!
    private var deviceObservation: NSKeyValueObservation?
    private var notificationTokens: [NSObjectProtocol] = []
    private var healthCheckTimer: Timer?

    // Frame analysis state (written on outputQueue, read on main via evaluateHealth)
    private let analysisLock = NSLock()
    private var _lastFrameTime: Date?
    private var _lastLuminance: Double = 0
    private var _currentHash: Int = 0
    private var _previousHash: Int = -1
    private var _frameCount: Int = 0
    // Bumped on every reset; lets an in-flight frame analysis detect that a reset
    // happened mid-analysis and drop its now-stale result instead of committing it.
    private var _analysisEpoch: Int = 0

    // Pure health logic (main thread only)
    private var evaluator = HealthEvaluator(
        thresholds: HealthThresholds(blackLuminance: 15.0, noFrameTimeout: 3.0, frozenMinFrameCount: 30)
    )

    // Public state
    private(set) var currentHealth: CameraHealth = .disconnected {
        didSet {
            guard currentHealth != oldValue else { return }
            delegate?.cameraHealthDidChange(currentHealth)
        }
    }

    private(set) var continuityDevice: AVCaptureDevice?
    private(set) var allDevices: [AVCaptureDevice] = []

    private let sampleGridSize = 4  // 4x4 = 16 sample points
    private let analyzeEveryNthFrame = 10

    /// Pause flag for recovery sequences (set on main, read on main in evaluateHealth).
    var isPaused: Bool = false

    override init() {
        super.init()

        discoverySession = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .continuityCamera, .external],
            mediaType: .video,
            position: .unspecified
        )

        deviceObservation = discoverySession.observe(\.devices, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.handleDeviceChange() }
        }

        // Block-based observers pinned to the main queue so device connect/disconnect
        // (posted from AVFoundation's internal threads) never mutates UI state off-main.
        let center = NotificationCenter.default
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.handleDeviceChange()
            }
            notificationTokens.append(token)
        }
    }

    deinit {
        stop()
        notificationTokens.forEach { NotificationCenter.default.removeObserver($0) }
    }

    func start() {
        // Invalidate any existing timer first so repeated start() calls
        // (e.g. "Refresh Cameras") don't stack up duplicate timers.
        healthCheckTimer?.invalidate()
        handleDeviceChange()
        healthCheckTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.evaluateHealth()
        }
    }

    func stop() {
        healthCheckTimer?.invalidate()
        healthCheckTimer = nil
        tearDownCaptureSession()
    }

    // MARK: - Device Discovery

    private func handleDeviceChange() {
        allDevices = discoverySession.devices
        let continuityCam = allDevices.first { $0.deviceType == .continuityCamera }

        if let cam = continuityCam {
            if continuityDevice?.uniqueID != cam.uniqueID {
                continuityDevice = cam
                setupCaptureSession(for: cam)
                currentHealth = .unknown
            }
        } else if continuityDevice != nil {
            continuityDevice = nil
            tearDownCaptureSession()
            resetAnalysisState()
            currentHealth = .disconnected
        }
    }

    // MARK: - Capture Session

    private func setupCaptureSession(for device: AVCaptureDevice) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.tearDownCaptureSessionSync()

            let session = AVCaptureSession()
            session.sessionPreset = .low
            session.beginConfiguration()

            guard let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input) else {
                session.commitConfiguration()
                return
            }
            session.addInput(input)

            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ]
            output.setSampleBufferDelegate(self, queue: self.outputQueue)

            guard session.canAddOutput(output) else {
                session.commitConfiguration()
                return
            }
            session.addOutput(output)
            session.commitConfiguration()

            self.captureSession = session
            self.videoOutput = output
            self.resetAnalysisState()
            session.startRunning()
        }
    }

    /// User-space recovery lever: rebuild our own capture session for the
    /// current device. Often unsticks a wedged stream without touching daemons.
    func restartCaptureSession() {
        guard let device = continuityDevice else { return }
        setupCaptureSession(for: device)
    }

    private func tearDownCaptureSession() {
        sessionQueue.async { [weak self] in
            self?.tearDownCaptureSessionSync()
        }
    }

    private func tearDownCaptureSessionSync() {
        guard let session = captureSession else { return }
        if session.isRunning { session.stopRunning() }
        for input in session.inputs { session.removeInput(input) }
        for output in session.outputs { session.removeOutput(output) }
        captureSession = nil
        videoOutput = nil
    }

    private func resetAnalysisState() {
        analysisLock.lock()
        _lastFrameTime = nil
        _lastLuminance = 0
        _currentHash = 0
        _previousHash = -1
        _frameCount = 0
        _analysisEpoch &+= 1
        analysisLock.unlock()
    }

    // MARK: - Health Evaluation (main thread, via timer)

    @discardableResult
    private func evaluateHealth() -> CameraHealth {
        guard continuityDevice != nil else {
            evaluator.reset()
            currentHealth = .disconnected
            return currentHealth
        }
        guard !isPaused else { return currentHealth }

        analysisLock.lock()
        let stats = FrameStats(
            lastFrameTime: _lastFrameTime,
            luminance: _lastLuminance,
            currentHash: _currentHash,
            previousHash: _previousHash,
            frameCount: _frameCount
        )
        analysisLock.unlock()

        currentHealth = evaluator.evaluate(stats, now: Date(), deviceConnected: true)
        return currentHealth
    }

    // MARK: - Validation (called by ServiceRestarter after a restart)

    /// Drop all stale frame data and resume monitoring so the next evaluation
    /// reflects *fresh* frames only — a pre-recovery frame must never make a
    /// dead camera read healthy.
    func resetForValidation() {
        evaluator.reset()
        resetAnalysisState()
        isPaused = false
    }

    /// Force a fresh evaluation now and return the result (main thread).
    @discardableResult
    func forceEvaluate() -> CameraHealth {
        evaluateHealth()
    }

    // MARK: - Convenience

    var hasContinuityCamera: Bool { continuityDevice != nil }

    /// Cheap presence check backed by the live, KVO-updated device list —
    /// no per-call DiscoverySession allocation.
    func checkDevicePresent() -> Bool {
        continuityDevice != nil
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

extension CameraHealthMonitor: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        analysisLock.lock()
        _frameCount += 1
        _lastFrameTime = Date()
        let shouldAnalyze = _frameCount % analyzeEveryNthFrame == 0
        let epoch = _analysisEpoch
        analysisLock.unlock()

        guard shouldAnalyze else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let (luminance, hash) = analyzeLuminance(pixelBuffer)

        analysisLock.lock()
        // If a reset happened while we were analyzing, this result is stale —
        // drop it so a pre-recovery frame can't pollute validation.
        if epoch == _analysisEpoch {
            _previousHash = _currentHash
            _currentHash = hash
            _lastLuminance = luminance
        }
        analysisLock.unlock()
    }

    private func analyzeLuminance(_ pixelBuffer: CVPixelBuffer) -> (mean: Double, hash: Int) {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        guard CVPixelBufferGetPlaneCount(pixelBuffer) > 0,
              let baseAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else {
            return (0, 0)
        }

        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let yPlane = baseAddress.assumingMemoryBound(to: UInt8.self)

        var totalLuminance: Int = 0
        var hash: Int = 0
        let stepX = max(1, width / sampleGridSize)
        let stepY = max(1, height / sampleGridSize)
        var sampleCount = 0

        for row in stride(from: stepY / 2, to: height, by: stepY) {
            for col in stride(from: stepX / 2, to: width, by: stepX) {
                let index = row * bytesPerRow + col
                let value = Int(yPlane[index])
                totalLuminance += value
                hash = hash &* 31 &+ value
                sampleCount += 1
            }
        }

        let mean = sampleCount > 0 ? Double(totalLuminance) / Double(sampleCount) : 0
        return (mean, hash)
    }
}
