import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import Vision

typealias Joint = VNHumanBodyPoseObservation.JointName

/// Face-based measurements. Vision coordinates: normalized 0...1, origin bottom-left (y grows upward).
struct FaceMetrics: Codable {
    /// Face center height in the frame. Drops when slumping.
    var y: Double
    /// Face height as a fraction of the frame. Grows when leaning toward the screen.
    var size: Double
    /// Head roll in degrees (tilting ear toward shoulder).
    var roll: Double
    /// Head pitch in degrees (nodding up/down), if Vision provides it.
    var pitch: Double?
}

/// Shoulder measurements, taken from the top edge of the person's silhouette on each side of the face.
struct ShoulderMetrics: Codable {
    /// Shoulder line height in the frame.
    var y: Double
    /// Distance between the two measured shoulder points, as a fraction of the frame width.
    var width: Double
    /// Angle of the shoulder line in degrees.
    var tilt: Double
    /// Vertical distance from face center down to the shoulder line, in face widths.
    /// Shrinks with forward-head posture, shrugging and slumping into the shoulders.
    var headHeight: Double
}

struct PoseSample {
    var face: FaceMetrics?
    var shoulders: ShoulderMetrics?
    var faceRect: CGRect?
    /// Measured shoulder-contour points (Vision coords), left side then right side — for the overlay.
    var shoulderPoints: [CGPoint] = []
    var silhouette: CGImage?
    var joints: [Joint: CGPoint] = [:]
    var imageSize: CGSize = .zero

    func blended(with n: PoseSample, alpha a: Double) -> PoseSample {
        func mix(_ x: Double, _ y: Double) -> Double { x + (y - x) * a }
        var r = n
        if let f = face, let nf = n.face {
            var pitch = nf.pitch
            if let p = f.pitch, let np = nf.pitch { pitch = mix(p, np) }
            r.face = FaceMetrics(y: mix(f.y, nf.y), size: mix(f.size, nf.size), roll: mix(f.roll, nf.roll), pitch: pitch)
        }
        if let s = shoulders, let ns = n.shoulders {
            r.shoulders = ShoulderMetrics(y: mix(s.y, ns.y), width: mix(s.width, ns.width),
                                          tilt: mix(s.tilt, ns.tilt), headHeight: mix(s.headHeight, ns.headHeight))
        }
        return r
    }
}

/// Everything Vision found in one frame — the sample plus diagnostics for the dashboard.
struct Analysis {
    var sample: PoseSample?
    var faces = 0
    var bodies = 0
    var silhouette = false
    var leftShoulder = false
    var rightShoulder = false
    var error: String?
}

final class PoseAnalyzer {
    /// Set while the dashboard is open, so we only render the silhouette image when someone looks at it.
    var wantsSilhouetteImage = false

    private let faceRequest = VNDetectFaceRectanglesRequest()
    private let bodyRequest = VNDetectHumanBodyPoseRequest()
    private let segmentationRequest: VNGeneratePersonSegmentationRequest = {
        let r = VNGeneratePersonSegmentationRequest()
        r.qualityLevel = .balanced
        r.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return r
    }()
    private let ciContext = CIContext(options: [.cacheIntermediates: false])

    private static let overlayJoints: [Joint] = [
        .nose, .leftEye, .rightEye, .leftEar, .rightEar, .neck,
        .leftShoulder, .rightShoulder, .leftElbow, .rightElbow,
    ]

    func analyze(_ buffer: CVPixelBuffer) -> Analysis {
        var result = Analysis()
        let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up, options: [:])
        do {
            try handler.perform([faceRequest, segmentationRequest, bodyRequest])
        } catch {
            result.error = error.localizedDescription
            return result
        }
        let w = Double(CVPixelBufferGetWidth(buffer))
        let h = Double(CVPixelBufferGetHeight(buffer))
        let faces = faceRequest.results ?? []
        let bodies = bodyRequest.results ?? []
        let mask = segmentationRequest.results?.first?.pixelBuffer
        result.faces = faces.count
        result.bodies = bodies.count
        result.silhouette = mask != nil

        var sample = PoseSample(imageSize: CGSize(width: w, height: h))
        if let mask, wantsSilhouetteImage { sample.silhouette = tintedImage(mask) }

        // The user is the biggest face (closest to the camera).
        guard let face = faces.max(by: { $0.boundingBox.height < $1.boundingBox.height }) else {
            return result
        }
        let bb = face.boundingBox
        sample.faceRect = bb
        sample.face = FaceMetrics(
            y: Double(bb.midY),
            size: Double(bb.height),
            roll: (face.roll?.doubleValue ?? 0) * 180 / .pi,
            pitch: face.pitch.map { $0.doubleValue * 180 / .pi }
        )

        // Body pose: only used for the overlay and a smoother head roll from the eye line.
        if let body = bodies.first, let points = try? body.recognizedPoints(.all) {
            for j in Self.overlayJoints {
                if let p = points[j], p.confidence > 0.3 { sample.joints[j] = p.location }
            }
            if let le = points[.leftEye], let re = points[.rightEye], le.confidence > 0.4, re.confidence > 0.4 {
                let dy = Double(le.location.y - re.location.y) * h
                let dx = abs(Double(le.location.x - re.location.x)) * w
                sample.face?.roll = atan2(dy, dx) * 180 / .pi
            }
        }

        // Shoulders: from the silhouette.
        if let mask {
            let (left, right) = shoulderContour(mask: mask, face: bb)
            result.leftShoulder = left != nil
            result.rightShoulder = right != nil
            sample.shoulderPoints = (left?.points ?? []) + (right?.points ?? [])
            if let l = left?.point, let r = right?.point {
                let lx = Double(l.x) * w, ly = Double(l.y) * h
                let rx = Double(r.x) * w, ry = Double(r.y) * h
                let midY = (ly + ry) / 2
                let faceWidthPx = Double(bb.width) * w
                sample.shoulders = ShoulderMetrics(
                    y: midY / h,
                    width: abs(rx - lx) / w,
                    tilt: atan2(ly - ry, abs(rx - lx)) * 180 / .pi,
                    headHeight: (Double(bb.midY) * h - midY) / faceWidthPx
                )
            }
        }

        result.sample = sample
        return result
    }

    /// Scans the segmentation mask straight down at several x positions on each side of the face
    /// (0.85–1.35 face widths from its center). The first "person" pixel below the face is the top of the shoulder.
    /// Returns, per side, the median shoulder point plus all sampled points (Vision coordinates).
    private func shoulderContour(mask: CVPixelBuffer, face bb: CGRect)
        -> (left: (point: CGPoint, points: [CGPoint])?, right: (point: CGPoint, points: [CGPoint])?) {
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(mask)?.assumingMemoryBound(to: UInt8.self) else { return (nil, nil) }
        let mw = CVPixelBufferGetWidth(mask)
        let mh = CVPixelBufferGetHeight(mask)
        let rowBytes = CVPixelBufferGetBytesPerRow(mask)
        func isPerson(_ x: Int, _ y: Int) -> Bool { base[y * rowBytes + x] > 127 }

        // Mask rows run top → bottom; Vision y runs bottom → top.
        let startRow = Int((1 - Double(bb.midY)) * Double(mh))
        let maxRow = min(mh - 1, Int((1 - Double(bb.minY) + 2.5 * Double(bb.height)) * Double(mh)))
        guard startRow >= 0, startRow < maxRow else { return (nil, nil) }

        func side(_ dir: Double) -> (point: CGPoint, points: [CGPoint])? {
            var pts: [CGPoint] = []
            // 0.85–1.35 face widths out: past the neck/hood, but before the contour slopes down onto the arm.
            for k in Swift.stride(from: 0.85, through: 1.35, by: 0.1) {
                let xn = Double(bb.midX) + dir * k * Double(bb.width)
                guard xn > 0.01, xn < 0.99 else { continue }
                let x = Int(xn * Double(mw))
                // Something already there at face height (hair, raised arm, headrest merged in) → unreliable column.
                if isPerson(x, startRow) { continue }
                var y = startRow + 1
                while y <= maxRow && !isPerson(x, y) { y += 1 }
                guard y <= maxRow else { continue }
                pts.append(CGPoint(x: xn, y: 1 - Double(y) / Double(mh)))
            }
            guard pts.count >= 3 else { return nil }
            let ys = pts.map(\.y).sorted()
            let medianY = ys[ys.count / 2]
            let meanX = pts.map(\.x).reduce(0, +) / CGFloat(pts.count)
            return (CGPoint(x: meanX, y: medianY), pts)
        }
        // Face-relative "left"/"right" in image coordinates (not the person's anatomical side).
        return (side(-1), side(1))
    }

    /// Turns the grayscale mask into a translucent cyan image for the dashboard overlay.
    private func tintedImage(_ mask: CVPixelBuffer) -> CGImage? {
        let alpha = CIImage(cvPixelBuffer: mask).applyingFilter("CIMaskToAlpha")
        let tinted = CIImage(color: CIColor(red: 0.1, green: 0.8, blue: 1.0))
            .cropped(to: alpha.extent)
            .applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: alpha])
        return ciContext.createCGImage(tinted, from: alpha.extent)
    }
}
