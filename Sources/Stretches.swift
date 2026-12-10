import AppKit
import SwiftUI

// MARK: - Catalogue

/// One desk-friendly stretch. `sided` stretches are done once per side, each for the full hold time.
struct Stretch: Identifiable {
    let id: String
    let name: String
    let area: String
    let symbol: String
    var sided = false
    /// Fixed length instead of the user's hold time (for things that aren't really a "hold").
    var fixedDuration: TimeInterval?
    var onByDefault = true
    let steps: [String]
}

enum StretchCatalog {
    static let all: [Stretch] = [
        Stretch(id: "chin-tucks", name: "Chin tucks", area: "Neck", symbol: "figure.mind.and.body", steps: [
            "Sit tall and look straight ahead.",
            "Slide your chin straight back, as if making a double chin. Don't tip your head down.",
            "Hold for 2–3 seconds, relax, and repeat until the timer runs out.",
        ]),
        Stretch(id: "neck-side", name: "Neck side stretch", area: "Neck", symbol: "figure.cooldown", sided: true, steps: [
            "Sit tall and let your shoulders drop.",
            "Slowly tilt your head so your ear moves toward the shoulder on this side.",
            "For a bit more, rest the same hand lightly on your head. Don't pull.",
            "Keep the other shoulder down and breathe.",
        ]),
        Stretch(id: "neck-diagonal", name: "Upper neck & shoulder", area: "Neck", symbol: "figure.cooldown",
                sided: true, onByDefault: false, steps: [
            "Turn your head about 45° to one side.",
            "Look down toward your armpit until you feel the back of your neck.",
            "Optionally rest that hand on the back of your head. No pulling.",
        ]),
        Stretch(id: "shoulder-rolls", name: "Shoulder rolls", area: "Shoulders", symbol: "figure.arms.open", steps: [
            "Lift your shoulders up toward your ears…",
            "…roll them back, squeezing your shoulder blades together…",
            "…and let them drop down. Slow, big circles.",
            "Halfway through, roll the other way.",
        ]),
        Stretch(id: "chest-opener", name: "Chest opener", area: "Chest & shoulders", symbol: "figure.arms.open", steps: [
            "Sit or stand tall and clasp your hands behind your back (or hold the back of the chair).",
            "Draw your shoulder blades together and lift your chest.",
            "Keep your chin level and breathe slowly.",
        ]),
        Stretch(id: "upper-back", name: "Upper back stretch", area: "Upper back", symbol: "figure.rower", steps: [
            "Stretch both arms straight out in front of you at shoulder height and interlace your fingers.",
            "Reach your hands forward, as if hugging a big ball, so your shoulder blades spread apart and your upper back rounds like a C.",
            "Tuck your chin and look down at your lap.",
            "You should feel it between your shoulder blades. It's the opposite of the chest opener.",
        ]),
        Stretch(id: "wrists", name: "Wrist & forearm stretch", area: "Wrists", symbol: "hand.raised", sided: true, steps: [
            "Hold your arm straight out in front of you, palm up.",
            "With the other hand, gently pull your fingers down and back.",
            "Halfway through, turn the palm down and gently press the back of your hand toward you.",
        ]),
        Stretch(id: "side-reach", name: "Standing side reach", area: "Sides & back", symbol: "figure.flexibility",
                sided: true, onByDefault: false, steps: [
            "Stand up with your feet hip-width apart.",
            "Reach one arm overhead and lean gently to the opposite side.",
            "Keep both feet planted and breathe into your side.",
        ]),
        Stretch(id: "hip-flexor", name: "Hip flexor stretch", area: "Hips", symbol: "figure.strengthtraining.functional",
                sided: true, steps: [
            "Stand up and step one foot back into a small lunge. Hold the desk for balance.",
            "Tuck your pelvis under and shift your weight forward slightly.",
            "You should feel it at the front of the back hip. Keep your upper body upright.",
        ]),
        Stretch(id: "eyes", name: "Eye rest", area: "Eyes", symbol: "eye", fixedDuration: 20, steps: [
            "Look at something at least 6 metres away, out of a window if you can.",
            "Let your eyes relax and blink slowly a few times.",
        ]),
    ]
}

// MARK: - Settings

final class StretchSettings {
    static let shared = StretchSettings()
    private let defaults = UserDefaults.standard

    /// Off = no stretch routine offered anywhere (break reminders still work).
    var enabled: Bool {
        get { defaults.object(forKey: "stretchesEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "stretchesEnabled") }
    }
    /// Seconds to hold each stretch (per side).
    var hold: TimeInterval {
        get { defaults.object(forKey: "stretchHold") as? Double ?? 30 }
        set { defaults.set(newValue, forKey: "stretchHold") }
    }
    var chime: Bool {
        get { defaults.object(forKey: "stretchChime") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "stretchChime") }
    }

    /// Stores the user's explicit choices, so stretches added in later versions get their default.
    private var choices: [String: Bool] {
        get { defaults.dictionary(forKey: "stretchChoices") as? [String: Bool] ?? [:] }
        set { defaults.set(newValue, forKey: "stretchChoices") }
    }

    func isIncluded(_ s: Stretch) -> Bool { choices[s.id] ?? s.onByDefault }

    func setIncluded(_ s: Stretch, _ on: Bool) {
        // Never allow an empty routine.
        if !on && selected.count <= 1 && isIncluded(s) { return }
        choices[s.id] = on
    }

    var selected: [Stretch] { StretchCatalog.all.filter(isIncluded) }

    var steps: [StretchStep] {
        selected.flatMap { s -> [StretchStep] in
            let d = s.fixedDuration ?? hold
            return s.sided
                ? [StretchStep(stretch: s, side: "Left side", duration: d), StretchStep(stretch: s, side: "Right side", duration: d)]
                : [StretchStep(stretch: s, side: nil, duration: d)]
        }
    }

    /// Rough length of the whole routine, including the short "get ready" pauses.
    var totalMinutes: Int {
        let s = steps
        let secs = s.reduce(0) { $0 + $1.duration } + Double(s.count) * StretchSession.prepareTime
        return max(1, Int((secs / 60).rounded()))
    }
}

struct StretchStep {
    let stretch: Stretch
    let side: String?
    let duration: TimeInterval
}

// MARK: - Timer

final class StretchSession: ObservableObject {
    static let prepareTime: TimeInterval = 5

    enum Phase: Equatable { case prepare, hold, done }

    let steps: [StretchStep]
    private let chime: Bool
    @Published private(set) var index = 0
    @Published private(set) var phase: Phase = .prepare
    @Published private(set) var remaining: TimeInterval = StretchSession.prepareTime
    @Published private(set) var paused = false
    /// Called once when the routine ends: true if it counts as a break.
    var onFinish: ((Bool) -> Void)?

    private let startedAt = Date()
    /// A finished routine counts as a break if it took at least a minute (skipping straight through doesn't).
    @Published private(set) var countsAsBreak = false
    private var phaseEnd = Date()
    private var timer: Timer?
    private var finished = false

    init(steps: [StretchStep], chime: Bool) {
        self.steps = steps
        self.chime = chime
    }

    var step: StretchStep? { steps.indices.contains(index) ? steps[index] : nil }
    var phaseLength: TimeInterval { phase == .hold ? (step?.duration ?? 1) : Self.prepareTime }
    /// 0…1 through the whole routine.
    var overall: Double {
        guard !steps.isEmpty else { return 1 }
        if phase == .done { return 1 }
        let within = phase == .hold ? 1 - remaining / phaseLength : 0
        return (Double(index) + within) / Double(steps.count)
    }

    func start() {
        begin(index: 0, phase: .prepare)
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func togglePause() {
        guard phase != .done else { return }
        if paused {
            phaseEnd = Date().addingTimeInterval(remaining)
            paused = false
        } else {
            paused = true
        }
    }

    func skip() {
        guard phase != .done else { return }
        if index + 1 < steps.count { begin(index: index + 1, phase: .prepare) } else { finish(completed: true) }
    }

    func back() {
        guard phase != .done else { return }
        // First press restarts the current stretch; pressing again early goes to the previous one.
        if phase == .hold && remaining < phaseLength - 2 {
            begin(index: index, phase: .prepare)
        } else {
            begin(index: max(0, index - 1), phase: .prepare)
        }
    }

    /// Window closed before the end.
    func cancel() {
        timer?.invalidate()
        timer = nil
        if !finished { finished = true; onFinish?(false) }
    }

    private func begin(index: Int, phase: Phase) {
        self.index = index
        self.phase = phase
        paused = false
        // The second side of a stretch needs less time to get into position.
        var length = phase == .hold ? (steps[index].duration) : Self.prepareTime
        if phase == .prepare, index > 0, steps[index].stretch.id == steps[index - 1].stretch.id { length = 3 }
        remaining = length
        phaseEnd = Date().addingTimeInterval(length)
    }

    private func tick() {
        guard !paused, phase != .done else { return }
        remaining = max(0, phaseEnd.timeIntervalSinceNow)
        guard remaining <= 0 else { return }
        switch phase {
        case .prepare:
            begin(index: index, phase: .hold)
        case .hold:
            if index + 1 < steps.count {
                if chime { NSSound(named: "Tink")?.play() }
                begin(index: index + 1, phase: .prepare)
            } else {
                finish(completed: true)
            }
        case .done:
            break
        }
    }

    private func finish(completed: Bool) {
        phase = .done
        remaining = 0
        if chime { NSSound(named: "Glass")?.play() }
        countsAsBreak = completed && Date().timeIntervalSince(startedAt) >= 60
        if !finished { finished = true; onFinish?(countsAsBreak) }
    }

    deinit { timer?.invalidate() }
}

// MARK: - Window

final class StretchWindowController: NSWindowController, NSWindowDelegate {
    private let session: StretchSession
    var onClose: (() -> Void)?

    init(session: StretchSession) {
        self.session = session
        let host = NSHostingController(rootView: StretchView(session: session, close: {}))
        let window = NSWindow(contentViewController: host)
        window.title = "Stretch Break"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 440, height: 620))
        window.isReleasedWhenClosed = false
        // Stays visible above the editor while you stretch.
        window.level = .floating
        super.init(window: window)
        host.rootView = StretchView(session: session, close: { [weak window] in window?.performClose(nil) })
        window.delegate = self
        window.center()
    }

    required init?(coder: NSCoder) { fatalError() }

    func show() {
        NSApp.setActivationPolicy(.regular)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        session.start()
    }

    func windowWillClose(_ notification: Notification) {
        session.cancel()
        AppWindows.windowClosing(window)
        onClose?()
    }
}

/// Keeps the app in the Dock only while one of its windows is open.
enum AppWindows {
    static func windowClosing(_ closing: NSWindow?) {
        let othersOpen = NSApp.windows.contains {
            $0 !== closing && $0.isVisible && $0.styleMask.contains(.titled)
        }
        if !othersOpen { NSApp.setActivationPolicy(.accessory) }
    }
}

// MARK: - View

private struct StretchView: View {
    @ObservedObject var session: StretchSession
    let close: () -> Void
    var body: some View {
        VStack(spacing: 18) {
            if session.phase == .done {
                doneView
            } else if let step = session.step {
                header
                ring(step)
                VStack(spacing: 4) {
                    Text(step.stretch.name).font(.title2.weight(.semibold))
                    Text([step.side, step.stretch.area].compactMap { $0 }.joined(separator: " · "))
                        .font(.callout).foregroundStyle(.secondary)
                }
                instructions(step)
                Spacer(minLength: 0)
                controls
                Text("Move gently: a mild stretch, never pain. Skip anything that hurts.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
        .padding(24)
        .frame(width: 440, height: 620)
    }

    private var header: some View {
        VStack(spacing: 8) {
            HStack {
                Text(session.phase == .prepare ? "Get ready" : session.paused ? "Paused" : "Hold")
                    .font(.headline)
                    .foregroundStyle(session.phase == .prepare ? Color.secondary : Color.accentColor)
                Spacer()
                Text("\(session.index + 1) of \(session.steps.count)")
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            ProgressView(value: session.overall)
        }
    }

    private func ring(_ step: StretchStep) -> some View {
        let fraction = session.phaseLength > 0 ? session.remaining / session.phaseLength : 0
        let color: Color = session.phase == .prepare ? .orange : .accentColor
        return ZStack {
            Circle().stroke(Color.primary.opacity(0.08), lineWidth: 10)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(color, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.1), value: fraction)
            VStack(spacing: 6) {
                Image(systemName: step.stretch.symbol)
                    .font(.system(size: 54))
                    .foregroundStyle(color)
                Text("\(Int(session.remaining.rounded(.up)))")
                    .font(.system(size: 34, weight: .semibold, design: .rounded).monospacedDigit())
            }
        }
        .frame(width: 190, height: 190)
    }

    private func instructions(_ step: StretchStep) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(step.stretch.steps.enumerated()), id: \.offset) { i, line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(i + 1).").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    Text(line).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var controls: some View {
        HStack(spacing: 28) {
            Button(action: session.back) { Image(systemName: "backward.fill").font(.title3) }
                .buttonStyle(.borderless)
                .keyboardShortcut(.leftArrow, modifiers: [])
                .help("Restart this stretch / previous stretch")
            Button(action: session.togglePause) {
                Image(systemName: session.paused ? "play.circle.fill" : "pause.circle.fill").font(.system(size: 44))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(Color.accentColor)
            .keyboardShortcut(.space, modifiers: [])
            .help(session.paused ? "Resume (space)" : "Pause (space)")
            Button(action: session.skip) { Image(systemName: "forward.fill").font(.title3) }
                .buttonStyle(.borderless)
                .keyboardShortcut(.rightArrow, modifiers: [])
                .help("Skip to the next stretch")
        }
    }

    private var doneView: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: session.countsAsBreak ? "checkmark.circle.fill" : "forward.end.circle.fill")
                .font(.system(size: 72))
                .foregroundStyle(session.countsAsBreak ? Color.green : Color.secondary)
            Text(session.countsAsBreak ? "Nice work!" : "Routine finished").font(.title.weight(.semibold))
            Text(session.countsAsBreak ? "That counts as a break, so your sitting timer starts over."
                                       : "Skipped through quickly, so this one doesn't count as a break.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Spacer()
            Button("Close", action: close)
                .keyboardShortcut(.defaultAction)
        }
    }
}
