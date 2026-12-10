import Foundation

enum Sensitivity: Int, CaseIterable, Hashable {
    case relaxed, normal, strict
    /// Multiplier on all thresholds — bigger = more tolerant.
    var factor: Double { [1.4, 1.0, 0.7][rawValue] }
    var title: String { ["Relaxed", "Normal", "Strict"][rawValue] }
}

enum Issue: String, CaseIterable, Hashable {
    case headForward = "Head pushed forward"
    case neckBent = "Neck bent down"
    case slumping = "Slumping down"
    case leaningIn = "Leaning toward the screen"
    case shouldersUneven = "Shoulders uneven"
    case headTilted = "Head tilted to the side"

    var tip: String {
        switch self {
        case .headForward: return "Pull your chin back and lift the top of your head."
        case .neckBent: return "Raise your eyes to the screen instead of dropping your head."
        case .slumping: return "Sit back in your chair and lengthen your spine."
        case .leaningIn: return "Lean back — bring the screen to you, not you to the screen."
        case .shouldersUneven: return "Level your shoulders and let them drop away from your ears."
        case .headTilted: return "Straighten your neck — ears over shoulders."
        }
    }
}

/// The user's "good posture" reference, captured during calibration.
struct Baseline: Codable {
    var face: FaceMetrics?
    var shoulders: ShoulderMetrics?
}

/// One measurement compared to the baseline. `ratio` ≥ 1 means "over the threshold".
struct Metric: Identifiable {
    var id: String { name }
    let name: String
    let detail: String
    let ratio: Double
    let issue: Issue
}

struct EscalationInfo {
    var badFor: TimeInterval?
    var nagAfter: TimeInterval = 20
    var nagCount = 0
    var alarmIn: TimeInterval?
    var alarmAfter: TimeInterval = 60
    var alarmPlaying = false
}

struct CalibrationProgress {
    var phase: String
    var fraction: Double
    var samples: Int
    var shoulderSamples: Int
}

enum CoachStatus: Equatable {
    case starting
    case cameraError(String)
    case uncalibrated
    case calibrating(String)
    case paused(until: Date?)
    case locked
    case stretching
    case absent
    case good
    case bad([Issue], alerting: Bool)
}

/// Decides when posture is bad, and escalates: notification → repeated notifications → audio alarm.
final class Coach {
    var onStatusChange: ((CoachStatus) -> Void)?
    /// Called after every frame and every clock tick, for the dashboard.
    var onUpdate: (() -> Void)?

    var status: CoachStatus = .starting {
        didSet { if status != oldValue { onStatusChange?(status) } }
    }
    var cameraReady = false

    // MARK: Settings (persisted)

    private let defaults = UserDefaults.standard
    private let baselineKey = "baseline.v3" // v3: shoulders measured from the silhouette

    var baseline: Baseline? {
        didSet {
            if let b = baseline, let data = try? JSONEncoder().encode(b) {
                defaults.set(data, forKey: baselineKey)
            } else {
                defaults.removeObject(forKey: baselineKey)
            }
        }
    }
    var sensitivity: Sensitivity {
        get { Sensitivity(rawValue: defaults.object(forKey: "sensitivity") as? Int ?? 1) ?? .normal }
        set { defaults.set(newValue.rawValue, forKey: "sensitivity") }
    }
    /// Seconds of continuous bad posture before the first notification.
    var nagAfter: TimeInterval {
        get { defaults.object(forKey: "nagAfter") as? Double ?? 20 }
        set { defaults.set(newValue, forKey: "nagAfter") }
    }
    /// Seconds after the first notification (while still slouching) before the alarm plays. <0 = never.
    var alarmAfter: TimeInterval {
        get { defaults.object(forKey: "alarmAfter") as? Double ?? 60 }
        set { defaults.set(newValue, forKey: "alarmAfter") }
    }
    /// Remind to take a break after this long at the desk without one. <0 = off.
    var breakEvery: TimeInterval {
        get { defaults.object(forKey: "breakEvery") as? Double ?? 45 * 60 }
        set { defaults.set(newValue, forKey: "breakEvery") }
    }
    /// Being away (out of view, screen locked, paused) at least this long counts as a break.
    let breakCountsAfter: TimeInterval = 2 * 60
    /// If they ignore the break reminder, nudge again this often.
    let breakRenotifyEvery: TimeInterval = 15 * 60
    let renotifyEvery: TimeInterval = 30
    let goodHold: TimeInterval = 3
    let absentAfter: TimeInterval = 4
    let calibrationCountdown: TimeInterval = 3
    let calibrationDuration: TimeInterval = 5
    let shoulderHold: TimeInterval = 4

    private var recentShoulders: [Bool] = []
    private var lastShoulderSeen: Date?
    /// Fraction of recent frames in which shoulders were actually detected.
    var shoulderRate: Double {
        recentShoulders.isEmpty ? 0 : Double(recentShoulders.filter { $0 }.count) / Double(recentShoulders.count)
    }

    // MARK: State (readable by the UI)

    private(set) var lastAnalysis = Analysis()
    private(set) var smoothed: PoseSample?
    private(set) var metrics: [Metric] = []
    private(set) var currentIssues: [Issue] = []

    private let notifier: Notifier
    private let alarm: Alarm
    private var lastSeen: Date?
    private var badStart: Date?
    private var goodStart: Date?
    private var firstAlert: Date?
    private var lastNotify: Date?
    private var nagCount = 0
    private var pausedUntil: Date?
    private var pausedIndefinitely = false
    private var calibration: (start: Date, samples: [PoseSample])?

    // Break tracking
    private var sittingSince: Date?
    private var awaySince: Date?
    private var lastBreakNudge: Date?
    private var breakSnoozedUntil: Date?

    /// How long they've been at the desk since their last real break (nil while away).
    var sittingFor: TimeInterval? {
        guard awaySince == nil, let s = sittingSince else { return nil }
        return Date().timeIntervalSince(s)
    }

    /// A break reminder went out and they haven't taken the break yet.
    var breakDue: Bool { lastBreakNudge != nil && sittingFor != nil }

    /// Finishing the stretch routine counts as a break, however long it took.
    func breakTaken(reason: String) {
        if lastBreakNudge != nil { notifier.clearBreakReminder() }
        if let s = sittingSince { Log.write("Break taken (\(reason)) after \(Int(Date().timeIntervalSince(s) / 60)) min of sitting") }
        sittingSince = nil
        awaySince = nil
        lastBreakNudge = nil
        breakSnoozedUntil = nil
    }

    func snoozeBreak(for seconds: TimeInterval) {
        breakSnoozedUntil = Date().addingTimeInterval(seconds)
        Log.write("Break reminder snoozed for \(Int(seconds / 60)) min")
    }

    /// `present`: true = at the desk, false = away/locked/paused.
    private func updateBreakTimer(present: Bool, now: Date) {
        if present {
            if let away = awaySince {
                awaySince = nil
                if now.timeIntervalSince(away) >= breakCountsAfter { sittingSince = nil }
            }
            if sittingSince == nil { sittingSince = now }
        } else {
            if awaySince == nil { awaySince = now }
            if let away = awaySince, now.timeIntervalSince(away) >= breakCountsAfter, sittingSince != nil {
                if lastBreakNudge != nil { notifier.clearBreakReminder() }
                Log.write("Break taken after \(Int(away.timeIntervalSince(sittingSince!) / 60)) min of sitting")
                sittingSince = nil
                lastBreakNudge = nil
                breakSnoozedUntil = nil
            }
            return
        }

        guard breakEvery > 0, let since = sittingSince else { return }
        let sat = now.timeIntervalSince(since)
        guard sat >= breakEvery else { return }
        if let snooze = breakSnoozedUntil, now < snooze { return }
        if let last = lastBreakNudge, now.timeIntervalSince(last) < breakRenotifyEvery, breakSnoozedUntil == nil { return }
        breakSnoozedUntil = nil
        lastBreakNudge = now
        notifier.breakReminder(minutes: Int(sat / 60))
        Log.write("Break reminder after \(Int(sat / 60)) min")
    }

    init(notifier: Notifier, alarm: Alarm) {
        self.notifier = notifier
        self.alarm = alarm
        if let data = defaults.data(forKey: baselineKey) {
            baseline = try? JSONDecoder().decode(Baseline.self, from: data)
        }
    }

    var isPaused: Bool {
        pausedIndefinitely || (pausedUntil.map { $0 > Date() } ?? false)
    }
    var isCalibrating: Bool { calibration != nil }

    /// Set while the stretch routine is open: no posture checks (stretches look like bad posture),
    /// camera off, and the time counts as being away from the desk.
    var stretching = false {
        didSet {
            guard stretching != oldValue else { return }
            if stretching { calibration = nil }
            resetEpisode()
            smoothed = nil
            metrics = []
            lastSeen = nil
            Log.write(stretching ? "Stretch routine started" : "Stretch routine ended")
            tick()
        }
    }

    /// Set while the screen is locked or asleep. Separate from the user's own pause, so unlocking
    /// never overrides a pause they chose.
    var screenLocked = false {
        didSet {
            guard screenLocked != oldValue else { return }
            if screenLocked { calibration = nil }
            resetEpisode()
            smoothed = nil
            metrics = []
            lastSeen = nil
            Log.write(screenLocked ? "Screen locked — watching paused" : "Screen unlocked — watching resumed")
            tick()
        }
    }

    var escalation: EscalationInfo {
        let now = Date()
        var e = EscalationInfo(nagAfter: nagAfter, nagCount: nagCount, alarmAfter: alarmAfter, alarmPlaying: alarm.isPlaying)
        guard !currentIssues.isEmpty, let bs = badStart else { return e }
        let badFor = now.timeIntervalSince(bs)
        e.badFor = badFor
        if alarmAfter >= 0 && !alarm.isPlaying {
            if let fa = firstAlert {
                e.alarmIn = max(0, alarmAfter - now.timeIntervalSince(fa))
            } else {
                e.alarmIn = max(0, nagAfter - badFor) + alarmAfter
            }
        }
        return e
    }

    var calibrationProgress: CalibrationProgress? {
        guard let c = calibration else { return nil }
        let t = Date().timeIntervalSince(c.start) // negative during the countdown
        let total = calibrationCountdown + calibrationDuration
        let phase = t < 0
            ? "Sit up straight and look at the screen… \(Int((-t).rounded(.up)))"
            : "Hold still — measuring your good posture…"
        return CalibrationProgress(
            phase: phase,
            fraction: min(1, max(0, (t + calibrationCountdown) / total)),
            samples: c.samples.count,
            shoulderSamples: c.samples.filter { $0.shoulders != nil }.count
        )
    }

    // MARK: Controls

    func pause(for seconds: TimeInterval?) {
        if let seconds {
            pausedUntil = Date().addingTimeInterval(seconds)
            pausedIndefinitely = false
        } else {
            pausedIndefinitely = true
        }
        calibration = nil
        resetEpisode()
        tick()
        Log.write("Paused \(seconds.map { "for \(Int($0))s" } ?? "indefinitely")")
    }

    func resume() {
        pausedUntil = nil
        pausedIndefinitely = false
        lastSeen = nil
        tick()
    }

    func startCalibration() {
        pausedUntil = nil
        pausedIndefinitely = false
        resetEpisode()
        calibration = (Date().addingTimeInterval(calibrationCountdown), [])
        Log.write("Calibration started")
        tick()
    }

    // MARK: Input

    /// Called (on main) for every analysed frame.
    func ingest(_ analysis: Analysis) {
        lastAnalysis = analysis
        defer { onUpdate?() }
        let now = Date()
        guard !screenLocked, !stretching, let original = analysis.sample else { return }
        lastSeen = now

        // Body-pose only finds shoulders in some frames at webcam distance: remember them for a few seconds.
        recentShoulders.append(original.shoulders != nil)
        if recentShoulders.count > 30 { recentShoulders.removeFirst() }
        var raw = original
        if raw.shoulders != nil {
            lastShoulderSeen = now
        } else if let prev = smoothed?.shoulders, let seen = lastShoulderSeen,
                  now.timeIntervalSince(seen) < shoulderHold {
            raw.shoulders = prev
        }
        smoothed = smoothed.map { $0.blended(with: raw, alpha: 0.35) } ?? raw

        if var c = calibration {
            if now >= c.start { c.samples.append(original) }
            calibration = c
            return
        }
        guard let s = smoothed, let b = baseline, !isPaused else {
            metrics = []
            return
        }

        metrics = computeMetrics(s, b)
        let bad = Set(metrics.filter { $0.ratio >= 1 }.map(\.issue))
        currentIssues = Issue.allCases.filter { bad.contains($0) }
        if currentIssues.isEmpty {
            if goodStart == nil { goodStart = now }
            alarm.stop() // stop immediately once they straighten up
        } else {
            goodStart = nil
            if badStart == nil { badStart = now }
        }
    }

    /// Leaning back into the backrest moves you away from the camera (your face gets smaller) and lowers your
    /// head and shoulders in the frame. That's a fine resting position, not slumping, so the two height checks
    /// allow extra drop in proportion to how far you moved back. Sliding down in the chair barely changes the
    /// distance to the camera, so it still counts as slumping.
    static func reclineAllowance(faceSize: Double, baseline: Double) -> Double {
        guard baseline > 0 else { return 0 }
        let shrink = 1 - faceSize / baseline - 0.05   // ignore normal jitter in face size
        return min(max(shrink, 0) * 0.6, 0.2)          // frame heights of extra drop allowed
    }

    func computeMetrics(_ s: PoseSample, _ b: Baseline) -> [Metric] {
        let k = sensitivity.factor
        func pct(_ v: Double) -> String { String(format: "%.0f%%", v * 100) }
        var m: [Metric] = []
        let recline = s.face.flatMap { f in b.face.map { Self.reclineAllowance(faceSize: f.size, baseline: $0.size) } } ?? 0
        let reclineNote = recline > 0.005 ? " · leaning back, \(pct(recline)) extra allowed" : ""
        if let f = s.face, let bf = b.face {
            m.append(Metric(name: "Head height",
                            detail: "face at \(pct(f.y)) of frame height · good: \(pct(bf.y))" + reclineNote,
                            ratio: (bf.y - f.y - recline) / (0.07 * k), issue: .slumping))
            let grow = f.size / bf.size - 1
            m.append(Metric(name: "Distance to screen",
                            detail: String(format: "face %.0f%% %@ than calibrated", abs(grow) * 100, grow >= 0 ? "bigger" : "smaller"),
                            ratio: grow / (0.18 * k), issue: .leaningIn))
            m.append(Metric(name: "Head tilt (side)",
                            detail: String(format: "%+.0f° vs calibrated", f.roll - bf.roll),
                            ratio: abs(f.roll - bf.roll) / (12 * k), issue: .headTilted))
            if let p = f.pitch, let bp = bf.pitch {
                m.append(Metric(name: "Head nod (up/down)",
                                detail: String(format: "%+.0f° vs calibrated", p - bp),
                                ratio: abs(p - bp) / (15 * k), issue: .neckBent))
            }
        }
        if let sh = s.shoulders, let bs = b.shoulders {
            let drop = (bs.headHeight - sh.headHeight) / max(abs(bs.headHeight), 0.2)
            m.append(Metric(name: "Neck length (head above shoulders)",
                            detail: String(format: "%.2f face-widths · good: %.2f", sh.headHeight, bs.headHeight),
                            ratio: drop / (0.18 * k), issue: .headForward))
            m.append(Metric(name: "Shoulder height",
                            detail: "at \(pct(sh.y)) of frame height · good: \(pct(bs.y))" + reclineNote,
                            ratio: (bs.y - sh.y - recline) / (0.07 * k), issue: .slumping))
            m.append(Metric(name: "Shoulders level",
                            detail: String(format: "%+.0f° vs calibrated", sh.tilt - bs.tilt),
                            ratio: abs(sh.tilt - bs.tilt) / (7 * k), issue: .shouldersUneven))
        }
        return m
    }

    // MARK: Clock (called every second on main)

    func tick() {
        defer { onUpdate?() }
        let now = Date()
        guard cameraReady else { return }

        if let until = pausedUntil, now >= until {
            pausedUntil = nil
            lastSeen = nil
        }
        let present = !screenLocked && !isPaused && !stretching && (lastSeen.map { now.timeIntervalSince($0) < absentAfter } ?? false)
        updateBreakTimer(present: present, now: now)

        if screenLocked {
            status = .locked
            return
        }
        if stretching {
            status = .stretching
            return
        }
        if isPaused {
            resetEpisode()
            status = .paused(until: pausedIndefinitely ? nil : pausedUntil)
            return
        }
        if let c = calibration {
            finishCalibrationIfReady(c, now: now)
            return
        }
        guard baseline != nil else {
            status = .uncalibrated
            return
        }
        guard let seen = lastSeen, now.timeIntervalSince(seen) < absentAfter else {
            smoothed = nil
            metrics = []
            resetEpisode()
            status = .absent
            return
        }

        if let g = goodStart, now.timeIntervalSince(g) >= goodHold {
            if firstAlert != nil { Log.write("Posture fixed after \(nagCount) notification(s)") }
            resetEpisode()
        }
        status = currentIssues.isEmpty ? .good : .bad(currentIssues, alerting: firstAlert != nil)

        // Escalation only while currently bad.
        guard !currentIssues.isEmpty, let bs = badStart, now.timeIntervalSince(bs) >= nagAfter else { return }

        if firstAlert == nil {
            firstAlert = now
            lastNotify = now
            nagCount = 1
            notifier.nag(currentIssues, level: 1)
            Log.write("Nag 1: \(currentIssues.map(\.rawValue))")
            status = .bad(currentIssues, alerting: true)
        } else if let ln = lastNotify, now.timeIntervalSince(ln) >= renotifyEvery {
            lastNotify = now
            nagCount += 1
            notifier.nag(currentIssues, level: nagCount)
            Log.write("Nag \(nagCount): \(currentIssues.map(\.rawValue))")
        }
        if let fa = firstAlert, alarmAfter >= 0, now.timeIntervalSince(fa) >= alarmAfter, !alarm.isPlaying {
            Log.write("Alarm started")
            alarm.start()
        }
    }

    private func finishCalibrationIfReady(_ c: (start: Date, samples: [PoseSample]), now: Date) {
        status = .calibrating(calibrationProgress?.phase ?? "Calibrating…")
        guard now.timeIntervalSince(c.start) >= calibrationDuration else { return }
        calibration = nil

        let faces = c.samples.compactMap(\.face)
        let shoulders = c.samples.compactMap(\.shoulders)
        func avg(_ xs: [Double]) -> Double { xs.reduce(0, +) / Double(max(xs.count, 1)) }

        var b = Baseline()
        if faces.count >= 4 {
            let pitches = faces.compactMap(\.pitch)
            b.face = FaceMetrics(y: avg(faces.map(\.y)), size: avg(faces.map(\.size)), roll: avg(faces.map(\.roll)),
                                 pitch: pitches.count >= 4 ? avg(pitches) : nil)
        }
        if shoulders.count >= 3 {
            b.shoulders = ShoulderMetrics(y: avg(shoulders.map(\.y)), width: avg(shoulders.map(\.width)),
                                          tilt: avg(shoulders.map(\.tilt)), headHeight: avg(shoulders.map(\.headHeight)))
        }
        Log.write("Calibration: \(c.samples.count) frames, \(faces.count) with face, \(shoulders.count) with shoulders")

        guard b.face != nil || b.shoulders != nil else {
            notifier.info(title: "Calibration failed",
                          body: "Couldn't see your face. Make sure you're in front of the camera with some light, then try again.")
            status = baseline == nil ? .uncalibrated : .absent
            return
        }
        baseline = b
        Log.write("Baseline: \(b)")
        smoothed = nil
        resetEpisode()
        lastSeen = now
        status = .good
    }

    private func resetEpisode() {
        if firstAlert != nil { notifier.clearNags() }
        firstAlert = nil
        lastNotify = nil
        nagCount = 0
        badStart = nil
        goodStart = nil
        currentIssues = []
        alarm.stop()
    }
}
