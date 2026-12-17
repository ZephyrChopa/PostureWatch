import AppKit
import AVFoundation
import SwiftUI

// MARK: - State shared with the UI

final class DashboardState: ObservableObject {
    @Published var status: CoachStatus = .starting
    @Published var analysis = Analysis()
    @Published var sample: PoseSample?
    @Published var baseline: Baseline?
    @Published var metrics: [Metric] = []
    @Published var issues: [Issue] = []
    @Published var escalation = EscalationInfo()
    @Published var calibration: CalibrationProgress?
    @Published var paused = false
    @Published var sensitivity: Sensitivity = .normal
    @Published var fps: Double = 0
    @Published var shoulderRate: Double = 0
    @Published var sittingFor: TimeInterval?
    @Published var breakEvery: TimeInterval = 45 * 60
    @Published var stretchesEnabled = true
    @Published var stretchMinutes = 5
    @Published var postureSound: SoundChoice = ReminderKind.posture.defaultChoice
    @Published var breakSound: SoundChoice = ReminderKind.breakTime.defaultChoice
    @Published var breakBanner = true
    @Published var notificationsAllowed = true
    @Published var cameraReady = false
    @Published var cameraStalled = false
    @Published var cameras: [CameraOption] = []
    @Published var cameraID: String?
}

struct CameraOption: Identifiable, Hashable {
    let id: String
    let name: String
}

struct DashboardActions {
    var calibrate: () -> Void
    var togglePause: () -> Void
    var setSensitivity: (Sensitivity) -> Void
    var selectCamera: (String) -> Void
    var testAlarm: () -> Void
    var stopAlarm: () -> Void
    var startStretches: () -> Void
    var setStretchesEnabled: (Bool) -> Void
    var setSound: (ReminderKind, SoundChoice) -> Void
    var chooseSoundFile: (ReminderKind) -> Void
    var setBreakBanner: (Bool) -> Void
    var previewBreak: () -> Void
    var openNotificationSettings: () -> Void
}

// MARK: - Window

final class DashboardWindowController: NSWindowController, NSWindowDelegate {
    var onVisibilityChange: ((Bool) -> Void)?

    init(state: DashboardState, session: AVCaptureSession, actions: DashboardActions) {
        let host = NSHostingController(rootView: DashboardView(state: state, session: session, actions: actions))
        host.sizingOptions = []
        let window = NSWindow(contentViewController: host)
        window.title = "PostureWatch"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 1020, height: 640))
        window.minSize = NSSize(width: 820, height: 520)
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("PostureWatchDashboard")
        super.init(window: window)
        window.delegate = self
        if !window.setFrameUsingName("PostureWatchDashboard") { window.center() }
    }

    required init?(coder: NSCoder) { fatalError() }

    var isVisible: Bool { window?.isVisible ?? false }

    func show() {
        // Show in the Dock / Cmd-Tab while the window is open.
        NSApp.setActivationPolicy(.regular)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        onVisibilityChange?(true)
    }

    func windowWillClose(_ notification: Notification) {
        AppWindows.windowClosing(window)
        onVisibilityChange?(false)
    }
}

// MARK: - Camera preview

final class CameraLayerView: NSView {
    let previewLayer: AVCaptureVideoPreviewLayer

    init(session: AVCaptureSession) {
        previewLayer = AVCaptureVideoPreviewLayer(session: session)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        previewLayer.videoGravity = .resizeAspect
        layer?.addSublayer(previewLayer)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.frame = bounds
        // Show the raw (unmirrored) image, same as what Vision analyses; SwiftUI mirrors preview + overlay together.
        // Re-applied on layout because switching cameras creates a new connection.
        if let c = previewLayer.connection, c.isVideoMirroringSupported,
           c.automaticallyAdjustsVideoMirroring || c.isVideoMirrored {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = false
        }
        CATransaction.commit()
    }
}

struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession
    func makeNSView(context: Context) -> CameraLayerView { CameraLayerView(session: session) }
    func updateNSView(_ view: CameraLayerView, context: Context) { view.needsLayout = true }
}

/// Draws what Vision detected: face box, head/shoulder skeleton, and dashed "good posture" guide lines.
struct SkeletonOverlay: View {
    let sample: PoseSample?
    let baseline: Baseline?
    let bad: Bool

    private static let pairs: [(Joint, Joint)] = [
        (.leftShoulder, .neck), (.neck, .rightShoulder), (.neck, .nose),
        (.leftEar, .leftEye), (.leftEye, .nose), (.nose, .rightEye), (.rightEye, .rightEar),
        (.leftShoulder, .leftElbow), (.rightShoulder, .rightElbow),
    ]

    var body: some View {
        Canvas { ctx, size in
            guard let s = sample, s.imageSize.width > 0 else { return }
            let video = AVMakeRect(aspectRatio: s.imageSize, insideRect: CGRect(origin: .zero, size: size))
            let color: Color = bad ? .red : .green
            // Vision: origin bottom-left. Screen: origin top-left. (Mirroring is applied to the whole view.)
            func pt(_ p: CGPoint) -> CGPoint {
                CGPoint(x: video.minX + p.x * video.width, y: video.minY + (1 - p.y) * video.height)
            }
            func yLine(_ y: Double) -> Path {
                var p = Path()
                let sy = video.minY + (1 - y) * video.height
                p.move(to: CGPoint(x: video.minX, y: sy))
                p.addLine(to: CGPoint(x: video.maxX, y: sy))
                return p
            }
            let dash = StrokeStyle(lineWidth: 1.5, dash: [6, 6])
            if let bf = baseline?.face {
                ctx.stroke(yLine(bf.y), with: .color(.white.opacity(0.7)), style: dash)
            }
            if let bs = baseline?.shoulders {
                ctx.stroke(yLine(bs.y), with: .color(.cyan.opacity(0.7)), style: dash)
            }
            if let sil = s.silhouette {
                ctx.drawLayer { layer in
                    layer.opacity = 0.28
                    layer.draw(Image(decorative: sil, scale: 1), in: video)
                }
            }
            // Shoulder contour the silhouette scan found (one polyline per side of the face).
            if !s.shoulderPoints.isEmpty, let fr = s.faceRect {
                var contour = Path()
                for sidePoints in [s.shoulderPoints.filter { $0.x < fr.midX }, s.shoulderPoints.filter { $0.x >= fr.midX }] {
                    let sorted = sidePoints.sorted { $0.x < $1.x }
                    guard let first = sorted.first else { continue }
                    contour.move(to: pt(first))
                    for p in sorted.dropFirst() { contour.addLine(to: pt(p)) }
                }
                ctx.stroke(contour, with: .color(color), style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                for p in s.shoulderPoints {
                    let c = pt(p)
                    ctx.fill(Path(ellipseIn: CGRect(x: c.x - 4, y: c.y - 4, width: 8, height: 8)), with: .color(.white))
                }
            }
            if let r = s.faceRect {
                let rect = CGRect(x: video.minX + r.minX * video.width,
                                  y: video.minY + (1 - r.maxY) * video.height,
                                  width: r.width * video.width, height: r.height * video.height)
                ctx.stroke(Path(roundedRect: rect, cornerRadius: 10), with: .color(color), lineWidth: 2.5)
            }
            var lines = Path()
            for (a, b) in Self.pairs {
                if let pa = s.joints[a], let pb = s.joints[b] {
                    lines.move(to: pt(pa))
                    lines.addLine(to: pt(pb))
                }
            }
            ctx.stroke(lines, with: .color(color), style: StrokeStyle(lineWidth: 4, lineCap: .round))
            for p in s.joints.values {
                let c = pt(p)
                ctx.fill(Path(ellipseIn: CGRect(x: c.x - 5, y: c.y - 5, width: 10, height: 10)), with: .color(color))
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Main view

struct DashboardView: View {
    @ObservedObject var state: DashboardState
    let session: AVCaptureSession
    let actions: DashboardActions

    var body: some View {
        HStack(spacing: 0) {
            ZStack {
                Color.black
                // Mirror image + overlay together so it feels like a mirror and always lines up.
                ZStack {
                    CameraPreview(session: session)
                    SkeletonOverlay(sample: state.sample, baseline: state.baseline, bad: !state.issues.isEmpty)
                }
                .scaleEffect(x: -1, y: 1)
                VStack {
                    HStack { statusPill; Spacer() }
                    Spacer()
                    if state.baseline != nil { legend }
                }
                .padding(12)
                if let c = state.calibration { calibrationOverlay(c) }
            }
            .frame(minWidth: 480, maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    statusSection
                    calibrationSection
                    measurementsSection
                    remindersSection
                    detectionSection
                    settingsSection
                }
                .padding(16)
            }
            .frame(width: 340)
        }
    }

    // MARK: Video overlays

    private var statusInfo: (String, String, Color) {
        if state.cameraStalled { return ("video.slash", "Camera not responding — reconnecting…", .orange) }
        switch state.status {
        case .starting: return ("hourglass", "Starting camera…", .gray)
        case .cameraError(let m): return ("video.slash", m, .orange)
        case .uncalibrated: return ("scope", "Not calibrated", .blue)
        case .calibrating: return ("scope", "Calibrating…", .blue)
        case .paused: return ("pause.circle.fill", "Paused", .gray)
        case .locked: return ("lock.fill", "Screen locked — camera off", .gray)
        case .stretching: return ("figure.cooldown", "Stretch break — checks paused", .blue)
        case .absent: return ("moon.zzz.fill", "Nobody in view", .gray)
        case .good, .bad:
            return state.issues.isEmpty
                ? ("checkmark.circle.fill", "Good posture", .green)
                : ("exclamationmark.triangle.fill", "Fix your posture", .red)
        }
    }

    private var statusPill: some View {
        let (icon, text, color) = statusInfo
        return Label(text, systemImage: icon)
            .font(.headline)
            .foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(Capsule().fill(color.opacity(0.85)))
    }

    private var legend: some View {
        HStack(spacing: 14) {
            legendItem(.white, "calibrated face height")
            if state.baseline?.shoulders != nil { legendItem(.cyan, "calibrated shoulder height") }
            Spacer()
        }
        .font(.caption)
        .foregroundStyle(.white)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(.black.opacity(0.5)))
    }

    private func legendItem(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 5) {
            Rectangle().fill(color).frame(width: 18, height: 2)
            Text(text)
        }
    }

    private func calibrationOverlay(_ c: CalibrationProgress) -> some View {
        VStack(spacing: 12) {
            Text(c.phase).font(.title2.bold()).multilineTextAlignment(.center)
            ProgressView(value: c.fraction).frame(width: 260)
            Text("\(c.samples) frames captured").font(.callout)
        }
        .foregroundStyle(.white)
        .padding(24)
        .background(RoundedRectangle(cornerRadius: 16).fill(.black.opacity(0.65)))
    }

    // MARK: Sidebar sections

    private var statusSection: some View {
        let (icon, text, color) = statusInfo
        return Card {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.title).foregroundStyle(color)
                Text(text).font(.title3.bold())
            }
            ForEach(state.issues, id: \.self) { issue in
                VStack(alignment: .leading, spacing: 2) {
                    Text(issue.rawValue).font(.callout.weight(.semibold))
                    Text(issue.tip).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var calibrationSection: some View {
        Card(title: "Calibration") {
            if let c = state.calibration {
                ProgressView(value: c.fraction)
                Text(c.phase).font(.callout)
                Text("\(c.samples) frames · \(c.shoulderSamples) with shoulders visible")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                if let b = state.baseline {
                    Text("Calibrated ✓").font(.callout.weight(.medium))
                    Text(b.shoulders == nil
                         ? "Using your face only — shoulders weren't visible during calibration."
                         : "Using your face and shoulders.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Sit up straight with relaxed shoulders, look at the screen, then press Calibrate.")
                        .font(.callout)
                }
                Button(state.baseline == nil ? "Calibrate" : "Recalibrate", action: actions.calibrate)
                    .buttonStyle(.borderedProminent)
                    .disabled(!state.cameraReady)
            }
        }
    }

    private var measurementsSection: some View {
        Card(title: "Measurements vs. your good posture") {
            if state.metrics.isEmpty {
                Text(state.baseline == nil ? "Calibrate first to see measurements." : "Waiting for you to be in view…")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(state.metrics) { MetricRow(metric: $0) }
                Text("A bar that reaches the line counts as bad posture.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private var remindersSection: some View {
        let e = state.escalation
        return Card(title: "Reminders") {
            if state.paused {
                Row(icon: "pause.circle", text: "Paused — no reminders")
            } else if let bad = e.badFor {
                Row(icon: "timer", text: "Bad posture for \(Int(bad))s", color: .orange)
                if e.nagCount == 0 {
                    Row(icon: "bell", text: "Notification in \(Int(max(0, e.nagAfter - bad).rounded(.up)))s")
                } else {
                    Row(icon: "bell.fill", text: "\(e.nagCount) notification\(e.nagCount == 1 ? "" : "s") sent", color: .orange)
                }
                if e.alarmPlaying {
                    Row(icon: "speaker.wave.3.fill", text: "Alarm playing — sit up straight to stop it", color: .red)
                    Button("Stop alarm", action: actions.stopAlarm)
                } else if let a = e.alarmIn {
                    Row(icon: "speaker.wave.2", text: "Alarm in \(Int(a.rounded(.up)))s")
                } else if e.alarmAfter < 0 {
                    Row(icon: "speaker.slash", text: "Alarm disabled")
                }
            } else {
                Row(icon: "checkmark.circle", text: "Nothing pending", color: .green)
                Text("Notification after \(Int(e.nagAfter))s of bad posture" +
                     (e.alarmAfter >= 0 ? ", alarm \(Int(e.alarmAfter))s after that if you ignore it." : "."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            breakRow
        }
    }

    @ViewBuilder private var breakRow: some View {
        if let sat = state.sittingFor {
            let mins = Int(sat / 60)
            if state.breakEvery > 0 {
                let due = sat >= state.breakEvery
                Row(icon: due ? "figure.walk" : "chair",
                    text: due ? "Sitting for \(mins) min — time for a break"
                              : "Sitting for \(mins) min · break in \(Int(((state.breakEvery - sat) / 60).rounded(.up))) min",
                    color: due ? .orange : .secondary)
                ProgressView(value: min(sat / state.breakEvery, 1))
                    .tint(due ? .orange : .accentColor)
            } else {
                Row(icon: "chair", text: "Sitting for \(mins) min (break reminders off)")
            }
            Text("Being away for 2+ minutes counts as a break.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Row(icon: "figure.walk", text: "Away — break timer resets after 2 min")
        }
        if state.stretchesEnabled {
            Button {
                actions.startStretches()
            } label: {
                Label("Start stretch break (\(state.stretchMinutes) min)", systemImage: "figure.cooldown")
            }
        }
    }

    private var detectionSection: some View {
        let a = state.analysis
        return Card(title: "What the camera sees") {
            if state.cameraStalled {
                Row(icon: "video.slash", text: "Camera not responding — reconnecting…", color: .orange)
                Text("This can happen after sleep. PostureWatch keeps retrying; if it doesn't come back, unplug and replug the camera.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Row(icon: "speedometer", text: String(format: "Analysing %.1f frames/s", state.fps))
            Row(icon: a.faces > 0 ? "face.smiling" : "face.dashed",
                text: a.faces > 0 ? "Face detected" : "No face detected",
                color: a.faces > 0 ? .green : .orange)
            Row(icon: "person.crop.rectangle",
                text: a.silhouette ? "Body outline found (blue overlay)" : "No body outline",
                color: a.silhouette ? .green : .orange)
            Row(icon: "figure.arms.open",
                text: shoulderText(a),
                color: a.leftShoulder && a.rightShoulder ? .green : state.sample?.shoulders != nil ? .orange : .red)
            Text("Shoulders found in \(Int(state.shoulderRate * 100))% of recent frames")
                .font(.caption).foregroundStyle(.secondary)
            if a.faces > 0 && !(a.leftShoulder && a.rightShoulder) {
                Text("Tip: both shoulders need to be in view with some background above them. Tilt the camera down a little or sit a bit further back.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let err = a.error {
                Text(err).font(.caption).foregroundStyle(.red)
            }
        }
    }

    private func shoulderText(_ a: Analysis) -> String {
        switch (a.leftShoulder, a.rightShoulder) {
        case (true, true): return "Both shoulders detected"
        case (true, false), (false, true):
            return "Only one shoulder visible" + (state.sample?.shoulders != nil ? " (holding last position)" : "")
        default:
            return state.sample?.shoulders != nil ? "Shoulders lost — holding last position" : "Shoulders not visible"
        }
    }

    private var settingsSection: some View {
        Card(title: "Settings") {
            Picker("Camera", selection: Binding(
                get: { state.cameraID ?? "" },
                set: { actions.selectCamera($0) }
            )) {
                ForEach(state.cameras) { Text($0.name).tag($0.id) }
            }
            Text("Sensitivity").font(.callout)
            Picker("Sensitivity", selection: Binding(get: { state.sensitivity }, set: actions.setSensitivity)) {
                ForEach(Sensitivity.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text("Reminder sounds").font(.callout)
            soundPicker(.posture, label: "Posture")
            soundPicker(.breakTime, label: "Break")
            Toggle("Show break reminders as a banner that stays on screen", isOn: Binding(
                get: { state.breakBanner },
                set: actions.setBreakBanner
            ))
            Button("Preview break reminder", action: actions.previewBreak)
            Divider()
            Toggle("Offer a stretch routine with breaks", isOn: Binding(
                get: { state.stretchesEnabled },
                set: actions.setStretchesEnabled
            ))
            HStack {
                Button(state.paused ? "Resume" : "Pause 15 min", action: actions.togglePause)
                Button("Test alarm", action: actions.testAlarm)
            }
            if !state.notificationsAllowed {
                Label("Notifications are blocked for PostureWatch — using basic alerts instead.", systemImage: "bell.slash")
                    .font(.caption).foregroundStyle(.orange)
                Button("Open Notification Settings", action: actions.openNotificationSettings)
            }
            Text("Timers, alarm sound and which stretches to include are in the menu bar icon.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }
}

extension DashboardView {
    fileprivate func soundPicker(_ kind: ReminderKind, label: String) -> some View {
        let current = kind == .posture ? state.postureSound : state.breakSound
        var options = SoundChoice.builtIn
        if case .file = current { options.append(current) }
        return HStack(spacing: 6) {
            Picker(label, selection: Binding(get: { current }, set: { actions.setSound(kind, $0) })) {
                ForEach(options, id: \.self) { Text($0.title).tag($0) }
            }
            Button { Sounds.play(current) } label: { Image(systemName: "speaker.wave.2") }
                .help("Play")
                .accessibilityLabel("Play \(label.lowercased()) sound")
            Button { actions.chooseSoundFile(kind) } label: { Image(systemName: "folder") }
                .help("Choose an audio file…")
                .accessibilityLabel("Choose audio file for \(label.lowercased()) sound")
        }
    }
}

// MARK: - Small components

private struct Card<Content: View>: View {
    var title: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title { Text(title.uppercased()).font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08)))
    }
}

private struct Row: View {
    let icon: String
    let text: String
    var color: Color = .secondary

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(color).frame(width: 18)
            Text(text).font(.callout)
        }
    }
}

private struct MetricRow: View {
    let metric: Metric

    private var color: Color {
        metric.ratio >= 1 ? .red : metric.ratio >= 0.7 ? .orange : .green
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(metric.name).font(.callout.weight(.medium))
                Spacer()
                Text(metric.ratio >= 1 ? "bad" : metric.ratio >= 0.7 ? "close" : "ok")
                    .font(.caption.weight(.semibold)).foregroundStyle(color)
            }
            GeometryReader { g in
                let maxRatio = 1.5
                let fill = min(max(metric.ratio, 0), maxRatio) / maxRatio
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.1))
                    Capsule().fill(color).frame(width: max(4, g.size.width * fill))
                    Rectangle().fill(Color.primary.opacity(0.7))
                        .frame(width: 2)
                        .offset(x: g.size.width / maxRatio - 1)
                }
            }
            .frame(height: 8)
            Text(metric.detail).font(.caption).foregroundStyle(.secondary)
        }
        .animation(.easeOut(duration: 0.25), value: metric.ratio)
    }
}
