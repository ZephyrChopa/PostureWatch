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

    private let sessionQueue = DispatchQueue(label: "posturewatch.session")
    private let frameQueue = DispatchQueue(label: "posturewatch.frames")
    private var configured = false
    private var input: AVCaptureDeviceInput?
    private var lastFrame: CFTimeInterval = 0
    private let selectedKey = "cameraID"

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
    }

    /// Switch to another camera while running.
    func select(_ device: AVCaptureDevice) throws {
        UserDefaults.standard.set(device.uniqueID, forKey: selectedKey)
        guard configured, device.uniqueID != currentDevice?.uniqueID else { return }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        try attach(device)
        Log.write("Switched camera to \(device.localizedName)")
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
        sessionQueue.async { if self.configured && !self.session.isRunning { self.session.startRunning() } }
    }

    func stop() {
        sessionQueue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let now = CACurrentMediaTime()
        guard now - lastFrame >= interval else { return }
        lastFrame = now
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        onFrame?(buffer)
    }
}
