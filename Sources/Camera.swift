import AVFoundation
import CoreVideo
import QuartzCore

enum CameraError: LocalizedError {
    case noCamera, cannotAddInput, cannotAddOutput
    var errorDescription: String? {
        switch self {
        case .noCamera: return "No camera found"
        case .cannotAddInput: return "Could not open the camera"
        case .cannotAddOutput: return "Could not read frames from the camera"
        }
    }
}

/// Captures frames from the chosen camera and hands a few per second to `onFrame` (on a background queue).
final class Camera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    /// Seconds between analysed frames. ~3 fps is plenty for posture and keeps CPU low.
    var interval: CFTimeInterval = 0.33
    var onFrame: ((CVPixelBuffer) -> Void)?
    /// Called on main when the camera stalls or recovers (true = not delivering frames).
    var onStallChange: ((Bool) -> Void)?
    /// Called on main after the camera was reconnected, possibly to a different device.
    var onReconnect: (() -> Void)?

    private let sessionQueue = DispatchQueue(label: "posturewatch.session")
    private let frameQueue = DispatchQueue(label: "posturewatch.frames")
    private var configured = false
    private var input: AVCaptureDeviceInput?
    private var lastFrame: CFTimeInterval = 0
    private let selectedKey = "cameraID"

    // Recovery. After sleep a USB camera comes back as a new device and the old input silently delivers
    // nothing (macOS still reports the session as running), so we watch the frames themselves.
    private let stallAfter: CFTimeInterval = 6
    private let retryEvery: CFTimeInterval = 10
    private var wantsRunning = false        // sessionQueue
    private var runningSince: CFTimeInterval = 0
    private var lastRecovery: CFTimeInterval = 0
    private var recoveryAttempts = 0
    private var lastDelivered: CFTimeInterval = 0 // frameQueue
    private var watchdog: Timer?
    private(set) var isStalled = false      // main
    private var observers: [NSObjectProtocol] = []

    /// All cameras currently connected (built-in, USB, Continuity Camera).
    var availableCameras: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video, position: .unspecified
        ).devices
    }

    var currentDevice: AVCaptureDevice? { input?.device }

    func requestAccess(_ done: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            done(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in DispatchQueue.main.async { done(ok) } }
        default:
            done(false)
        }
    }

    func configure() throws {
        guard !configured else { return }
        let saved = UserDefaults.standard.string(forKey: selectedKey)
        let cameras = availableCameras
        // Prefer the saved camera, then the built-in one, then whatever is there.
        guard let device = cameras.first(where: { $0.uniqueID == saved })
            ?? cameras.first(where: { $0.deviceType == .builtInWideAngleCamera })
            ?? AVCaptureDevice.default(for: .video)
        else { throw CameraError.noCamera }

        session.beginConfiguration()
        defer { session.commitConfiguration() }
        try attach(device)

        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.setSampleBufferDelegate(self, queue: frameQueue)
        guard session.canAddOutput(output) else { throw CameraError.cannotAddOutput }
        session.addOutput(output)
        configured = true
        Log.write("Camera configured: \(device.localizedName)")
        DispatchQueue.main.async { self.startWatching() }
    }

    private func startWatching() {
        guard watchdog == nil else { return }
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            self?.sessionQueue.async { self?.checkHealth() }
        }
        RunLoop.main.add(t, forMode: .common)
        watchdog = t

        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
            let err = note.userInfo?[AVCaptureSessionErrorKey] as? Error
            Log.write("Camera runtime error: \(err.map { "\($0)" } ?? "unknown")")
            self?.sessionQueue.async { self?.recover(reason: "runtime error", force: true) }
        })
        observers.append(nc.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: nil) { [weak self] note in
            guard let self, let device = note.object as? AVCaptureDevice else { return }
            self.sessionQueue.async {
                guard device.uniqueID == self.input?.device.uniqueID else { return }
                Log.write("Camera disconnected: \(device.localizedName)")
                self.recover(reason: "camera disconnected", force: true)
            }
        })
        observers.append(nc.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: nil) { [weak self] note in
            guard let self, let device = note.object as? AVCaptureDevice else { return }
            self.sessionQueue.async {
                // The chosen camera is back (e.g. after sleep, or plugged in again): switch back to it.
                let saved = UserDefaults.standard.string(forKey: self.selectedKey)
                guard device.uniqueID == saved, self.input?.device.uniqueID != saved || self.isStalledOnQueue else { return }
                Log.write("Camera connected: \(device.localizedName)")
                self.recover(reason: "chosen camera connected", force: true)
            }
        })
    }

    private var isStalledOnQueue: Bool {
        let last = max(frameQueue.sync { lastDelivered }, runningSince)
        return CACurrentMediaTime() - last > stallAfter
    }

    /// Runs every 2 s on the session queue.
    private func checkHealth() {
        guard configured, wantsRunning else { setStalled(false); return }
        guard isStalledOnQueue else {
            if recoveryAttempts > 0 {
                Log.write("Camera recovered after \(recoveryAttempts) attempt(s): \(input?.device.localizedName ?? "?")")
                recoveryAttempts = 0
            }
            setStalled(false)
            return
        }
        setStalled(true)
        recover(reason: "no frames for \(Int(CACurrentMediaTime() - max(frameQueue.sync { lastDelivered }, runningSince)))s", force: false)
    }

    /// Rebuilds the camera input from a fresh device list (what switching cameras by hand did) and restarts.
    private func recover(reason: String, force: Bool) {
        guard configured, wantsRunning else { return }
        let now = CACurrentMediaTime()
        guard force || now - lastRecovery >= retryEvery else { return }
        lastRecovery = now
        recoveryAttempts += 1
        // Log the first few attempts, then about once a minute.
        if recoveryAttempts <= 3 || recoveryAttempts % 6 == 0 {
            Log.write("Camera: reconnecting (\(reason), attempt \(recoveryAttempts))")
        }

        if session.isRunning { session.stopRunning() }
        let saved = UserDefaults.standard.string(forKey: selectedKey)
        let cameras = availableCameras
        // Fall back to another camera while the chosen one is missing, without changing the saved choice.
        if let device = cameras.first(where: { $0.uniqueID == saved })
            ?? cameras.first(where: { $0.uniqueID == input?.device.uniqueID })
            ?? cameras.first(where: { $0.deviceType == .builtInWideAngleCamera })
            ?? cameras.first {
            session.beginConfiguration()
            do {
                try attach(device)
            } catch {
                Log.write("Camera: could not open \(device.localizedName): \(error.localizedDescription)")
            }
            session.commitConfiguration()
        } else if recoveryAttempts <= 3 {
            Log.write("Camera: no camera available")
        }
        runningSince = CACurrentMediaTime()
        session.startRunning()
        DispatchQueue.main.async { self.onReconnect?() }
    }

    private func setStalled(_ stalled: Bool) {
        DispatchQueue.main.async {
            guard self.isStalled != stalled else { return }
            self.isStalled = stalled
            self.onStallChange?(stalled)
        }
    }

    /// Switch to another camera while running.
    func select(_ device: AVCaptureDevice) throws {
        UserDefaults.standard.set(device.uniqueID, forKey: selectedKey)
        // Same queue as the automatic recovery, so the two never rebuild the input at once.
        try sessionQueue.sync {
            guard configured, device.uniqueID != input?.device.uniqueID else { return }
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            try attach(device)
            runningSince = CACurrentMediaTime()
            Log.write("Switched camera to \(device.localizedName)")
        }
    }

    private func attach(_ device: AVCaptureDevice) throws {
        let newInput = try AVCaptureDeviceInput(device: device)
        let old = input
        if let old { session.removeInput(old) }
        guard session.canAddInput(newInput) else {
            if let old, session.canAddInput(old) { session.addInput(old) }
            throw CameraError.cannotAddInput
        }
        session.addInput(newInput)
        input = newInput
        if session.canSetSessionPreset(.vga640x480) {
            session.sessionPreset = .vga640x480
        } else if session.canSetSessionPreset(.medium) {
            session.sessionPreset = .medium
        }
    }

    func start() {
        sessionQueue.async {
            guard self.configured else { return }
            if !self.wantsRunning { self.runningSince = CACurrentMediaTime() }
            self.wantsRunning = true
            if !self.session.isRunning {
                self.runningSince = CACurrentMediaTime()
                self.session.startRunning()
            }
        }
    }

    func stop() {
        sessionQueue.async {
            self.wantsRunning = false
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let now = CACurrentMediaTime()
        lastDelivered = now
        guard now - lastFrame >= interval else { return }
        lastFrame = now
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        onFrame?(buffer)
    }
}
