import AppKit
import AVFoundation
import ServiceManagement
import UniformTypeIdentifiers

// MARK: - Menu helpers

final class ClosureTarget: NSObject {
    let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func fire() { action() }
}

extension NSMenu {
    @discardableResult
    func add(_ title: String, checked: Bool = false, enabled: Bool = true, key: String = "",
             _ action: (() -> Void)? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: key)
        if let action {
            let target = ClosureTarget(action)
            item.target = target
            item.action = #selector(ClosureTarget.fire)
            item.representedObject = target // keeps the target alive
        }
        item.state = checked ? .on : .off
        item.isEnabled = enabled && action != nil
        addItem(item)
        return item
    }

    func submenu(_ title: String) -> NSMenu {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let sub = NSMenu(title: title)
        sub.autoenablesItems = false
        item.submenu = sub
        addItem(item)
        return sub
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let camera = Camera()
    private let analyzer = PoseAnalyzer()
    private let notifier = Notifier()
    private let alarm = Alarm()
    private lazy var coach = Coach(notifier: notifier, alarm: alarm)
    private let state = DashboardState()
    private var dashboard: DashboardWindowController?
    private var stretchWindow: StretchWindowController?
    private let stretches = StretchSettings.shared
    private let banner = BreakBannerController()
    private var iconShowsBreak = false
    private var ticker: Timer?
    private var frameTimes: [Date] = []
    private var stats = (frames: 0, faces: 0, shoulders: 0, since: Date())

    private let dashboardOpenKey = "dashboardOpen"

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.write("PostureWatch started")
        setUpMainMenu()
        enableLaunchAtLoginOnFirstRun()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        updateIcon(coach.status)

        notifier.setup()
        notifier.onSnooze = { [weak self] in self?.coach.pause(for: 15 * 60) }
        notifier.onBreakSnooze = { [weak self] in self?.coach.snoozeBreak(for: 10 * 60) }
        notifier.onStartStretches = { [weak self] in self?.startStretches() }
        notifier.onShowBreakBanner = { [weak self] minutes, tip in self?.showBreakBanner(minutes: minutes, tip: tip) }
        notifier.onHideBreakBanner = { [weak self] in self?.banner.hide() }
        banner.onStretch = { [weak self] in self?.startStretches() }
        banner.onSnooze = { [weak self] in self?.coach.snoozeBreak(for: 10 * 60) }

        coach.onStatusChange = { [weak self] in self?.statusChanged($0) }
        coach.onUpdate = { [weak self] in self?.refreshDashboard() }
        camera.onFrame = { [weak self] buffer in
            guard let self else { return }
            let analysis = self.analyzer.analyze(buffer)
            DispatchQueue.main.async { self.frameAnalysed(analysis) }
        }

        observeScreenLock()
        camera.onStallChange = { [weak self] stalled in
            guard let self else { return }
            Log.write(stalled ? "Camera not delivering frames" : "Camera delivering frames again")
            self.updateIcon(self.coach.status)
            self.refreshDashboard()
        }
        camera.onReconnect = { [weak self] in self?.refreshCameras() }

        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.coach.tick()
            if self.coach.breakDue != self.iconShowsBreak { self.updateIcon(self.coach.status) }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer

        camera.requestAccess { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.coach.status = .cameraError("No camera access — allow it in System Settings › Privacy & Security › Camera")
                Log.write("Camera access denied")
                return
            }
            do {
                try self.camera.configure()
            } catch {
                self.coach.status = .cameraError(error.localizedDescription)
                Log.write("Camera error: \(error)")
                return
            }
            self.coach.cameraReady = true
            self.camera.start()
            self.coach.tick()
            self.refreshCameras()
        }

        // Open the dashboard unless the user closed it last time.
        if UserDefaults.standard.object(forKey: dashboardOpenKey) as? Bool ?? true {
            showDashboard()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showDashboard()
        return true
    }

    private func frameAnalysed(_ analysis: Analysis) {
        let now = Date()
        frameTimes.append(now)
        frameTimes.removeAll { now.timeIntervalSince($0) > 3 }
        stats.frames += 1
        if analysis.faces > 0 { stats.faces += 1 }
        if analysis.sample?.shoulders != nil { stats.shoulders += 1 }
        if now.timeIntervalSince(stats.since) >= 60 {
            Log.write("Last minute: \(stats.frames) frames, \(stats.faces) with face, \(stats.shoulders) with shoulders"
                      + (analysis.error.map { ", error: \($0)" } ?? ""))
            stats = (0, 0, 0, now)
        }
        coach.ingest(analysis)
    }

    private func statusChanged(_ status: CoachStatus) {
        updateIcon(status)
        switch status {
        case .paused, .locked, .stretching:
            // Camera (and its green light) fully off.
            camera.stop()
        case .absent:
            // Nobody there: look about once a second, just enough to notice when they're back.
            camera.interval = 1.0
            if coach.cameraReady { camera.start() }
        default:
            camera.interval = 0.33
            if coach.cameraReady { camera.start() }
        }
    }

    /// Pause while the screen is locked, asleep, or another user is active; resume afterwards.
    private func observeScreenLock() {
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            self?.coach.screenLocked = true
        }
        distributed.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            self?.coach.screenLocked = false
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.coach.screenLocked = true
            }
        }
        // Waking the display doesn't mean unlocked (the lock screen may be up), so only the
        // explicit unlock notification and switching back to this user resume watching.
        workspace.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.coach.screenLocked = false
        }
    }

    // MARK: Stretches

    private func showBreakBanner(minutes: Int, tip: String) {
        banner.show(minutes: minutes, tip: tip, stretchMinutes: stretches.enabled ? stretches.totalMinutes : nil)
    }

    private func startStretches() {
        banner.hide()
        if let w = stretchWindow {
            w.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let session = StretchSession(steps: stretches.steps, chime: stretches.chime)
        session.onFinish = { [weak self] countsAsBreak in
            guard let self else { return }
            if countsAsBreak { self.coach.breakTaken(reason: "stretch routine") }
            self.coach.stretching = false
        }
        let controller = StretchWindowController(session: session)
        controller.onClose = { [weak self] in self?.stretchWindow = nil }
        stretchWindow = controller
        coach.stretching = true
        controller.show()
    }

    // MARK: Dashboard

    private func showDashboard() {
        if dashboard == nil {
            let actions = DashboardActions(
                calibrate: { [weak self] in self?.coach.startCalibration() },
                togglePause: { [weak self] in
                    guard let self else { return }
                    if self.coach.isPaused { self.coach.resume() } else { self.coach.pause(for: 15 * 60) }
                },
                setSensitivity: { [weak self] in self?.coach.sensitivity = $0; self?.refreshDashboard() },
                selectCamera: { [weak self] id in self?.selectCamera(id: id) },
                testAlarm: { [weak self] in self?.alarm.test() },
                stopAlarm: { [weak self] in self?.alarm.stop(); self?.refreshDashboard() },
                startStretches: { [weak self] in self?.startStretches() },
                setStretchesEnabled: { [weak self] in self?.stretches.enabled = $0; self?.refreshDashboard() },
                setSound: { [weak self] kind, choice in
                    Sounds.set(choice, for: kind)
                    Sounds.play(choice)
                    self?.refreshDashboard()
                },
                chooseSoundFile: { [weak self] kind in Sounds.chooseFile(for: kind); self?.refreshDashboard() },
                setBreakBanner: { [weak self] in Notifier.breakBanner = $0; self?.refreshDashboard() },
                previewBreak: { [weak self] in self?.previewBreakReminder() },
                openNotificationSettings: {
                    let id = Bundle.main.bundleIdentifier ?? ""
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
                        NSWorkspace.shared.open(url)
                    }
                }
            )
            let controller = DashboardWindowController(state: state, session: camera.session, actions: actions)
            controller.onVisibilityChange = { [weak self] visible in
                UserDefaults.standard.set(visible, forKey: self?.dashboardOpenKey ?? "")
                self?.analyzer.wantsSilhouetteImage = visible
                if visible { self?.refreshDashboard() }
            }
            dashboard = controller
        }
        notifier.refreshAuthorization()
        refreshCameras()
        dashboard?.show()
    }

    /// Copies the coach's state into the SwiftUI model (only while the window is open).
    private func refreshDashboard() {
        guard dashboard?.isVisible == true else { return }
        let now = Date()
        state.status = coach.status
        state.analysis = coach.lastAnalysis
        state.sample = coach.smoothed
        state.baseline = coach.baseline
        state.metrics = coach.metrics
        state.issues = coach.isCalibrating ? [] : coach.currentIssues
        state.escalation = coach.escalation
        state.calibration = coach.calibrationProgress
        state.paused = coach.isPaused
        state.sensitivity = coach.sensitivity
        state.fps = Double(frameTimes.filter { now.timeIntervalSince($0) <= 2 }.count) / 2
        state.shoulderRate = coach.shoulderRate
        state.sittingFor = coach.sittingFor
        state.breakEvery = coach.breakEvery
        state.stretchesEnabled = stretches.enabled
        state.stretchMinutes = stretches.totalMinutes
        state.postureSound = Sounds.choice(for: .posture)
        state.breakSound = Sounds.choice(for: .breakTime)
        state.breakBanner = Notifier.breakBanner
        state.notificationsAllowed = notifier.authorized
        state.cameraReady = coach.cameraReady
        state.cameraStalled = camera.isStalled && coach.cameraReady
    }

    private func refreshCameras() {
        state.cameras = camera.availableCameras.map { CameraOption(id: $0.uniqueID, name: $0.localizedName) }
        state.cameraID = camera.currentDevice?.uniqueID
    }

    private func selectCamera(id: String) {
        guard let device = camera.availableCameras.first(where: { $0.uniqueID == id }),
              device.uniqueID != camera.currentDevice?.uniqueID else { return }
        do {
            try camera.select(device)
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            NSAlert(error: error).runModal()
        }
        refreshCameras()
        // A baseline from another camera angle is meaningless — measure again.
        if coach.cameraReady {
            showDashboard()
            coach.startCalibration()
        }
    }

    // MARK: Main menu (visible while the dashboard is open)

    private func setUpMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.add("Hide PostureWatch Window", key: "h") { [weak self] in self?.dashboard?.close() }
        appMenu.addItem(.separator())
        appMenu.add("Quit PostureWatch", key: "q") { NSApp.terminate(nil) }
        appItem.submenu = appMenu

        let windowItem = NSMenuItem()
        main.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        windowMenu.addItem(NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        windowItem.submenu = windowMenu
        NSApp.mainMenu = main
    }

    // MARK: Status icon

    private func updateIcon(_ status: CoachStatus) {
        guard let button = statusItem?.button else { return }
        let symbol: String
        var color: NSColor?
        switch status {
        case _ where camera.isStalled && coach.cameraReady:
            symbol = "video.slash"; color = .systemOrange
        case .starting: symbol = "hourglass"
        case .cameraError: symbol = "video.slash"; color = .systemOrange
        case .uncalibrated, .calibrating: symbol = "scope"
        case .paused: symbol = "pause.circle"
        case .locked: symbol = "lock"
        case .stretching: symbol = "figure.cooldown"
        case .absent: symbol = "moon.zzz"
        case .good where coach.breakDue: symbol = "figure.walk"; color = .systemTeal
        case .good: symbol = "figure.stand"
        case .bad(_, let alerting): symbol = "figure.fall"; color = alerting ? .systemRed : .systemOrange
        }
        var image = NSImage(systemSymbolName: symbol, accessibilityDescription: "PostureWatch")
            ?? NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "PostureWatch")
        if let color, let tinted = image?.withSymbolConfiguration(.init(paletteColors: [color])) {
            tinted.isTemplate = false
            image = tinted
        } else {
            image?.isTemplate = true
        }
        button.image = image
        button.title = image == nil ? "PW" : ""
        button.toolTip = (camera.isStalled ? "Camera not responding — reconnecting… · " : "")
            + statusText(status) + (coach.breakDue ? " · time for a break" : "")
        iconShowsBreak = coach.breakDue
    }

    private func statusText(_ status: CoachStatus) -> String {
        switch status {
        case .starting: return "Starting camera…"
        case .cameraError(let m): return "⚠️ \(m)"
        case .uncalibrated: return "Not calibrated yet"
        case .calibrating(let m): return "Calibrating — \(m)"
        case .paused(let until):
            guard let until else { return "Paused" }
            return "Paused until \(until.formatted(date: .omitted, time: .shortened))"
        case .locked: return "Screen locked — camera off"
        case .stretching: return "Stretch break — posture checks paused"
        case .absent: return "Nobody in view — checking once a second"
        case .good: return "Posture looks good ✓"
        case .bad: return "Posture needs fixing"
        }
    }

    // MARK: Status bar menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let status = coach.status
        if camera.isStalled && coach.cameraReady {
            menu.add("⚠️ Camera not responding — reconnecting…", enabled: false)
        }
        menu.add(statusText(status), enabled: false)
        if case .bad(let issues, _) = status {
            for issue in issues { menu.add("   • \(issue.rawValue)", enabled: false) }
        }
        if let sat = coach.sittingFor {
            var line = "Sitting for \(Int(sat / 60)) min"
            if coach.breakDue { line += " · time for a break!" }
            else if coach.breakEvery > 0 { line += " · break at \(Int(coach.breakEvery / 60)) min" }
            menu.add(line, enabled: false)
        }
        menu.addItem(.separator())

        menu.add("Open Dashboard…") { [weak self] in self?.showDashboard() }
        if stretches.enabled {
            menu.add("Start Stretch Break (\(stretches.totalMinutes) min)…") { [weak self] in self?.startStretches() }
        }
        menu.add(coach.baseline == nil ? "Calibrate…" : "Recalibrate (sit up straight first)",
                 enabled: coach.cameraReady && !coach.isCalibrating) { [weak self] in
            self?.showDashboard()
            self?.coach.startCalibration()
        }
        menu.addItem(.separator())

        if coach.isPaused {
            menu.add("Resume") { [weak self] in self?.coach.resume() }
        } else {
            let pause = menu.submenu("Pause")
            pause.add("15 minutes") { [weak self] in self?.coach.pause(for: 15 * 60) }
            pause.add("1 hour") { [weak self] in self?.coach.pause(for: 60 * 60) }
            pause.add("Until I resume") { [weak self] in self?.coach.pause(for: nil) }
        }

        let cams = menu.submenu("Camera")
        for device in camera.availableCameras {
            cams.add(device.localizedName, checked: device.uniqueID == camera.currentDevice?.uniqueID) { [weak self] in
                self?.selectCamera(id: device.uniqueID)
            }
        }

        let sens = menu.submenu("Sensitivity")
        for s in Sensitivity.allCases {
            sens.add(s.title, checked: coach.sensitivity == s) { [weak self] in self?.coach.sensitivity = s }
        }

        let nag = menu.submenu("Notify After Slouching For")
        for secs in [10.0, 20, 30, 60] {
            nag.add("\(Int(secs)) seconds", checked: coach.nagAfter == secs) { [weak self] in self?.coach.nagAfter = secs }
        }

        let alarmMenu = menu.submenu("Play Alarm If Ignored For")
        for (secs, title) in [(30.0, "30 seconds"), (60, "1 minute"), (120, "2 minutes"), (300, "5 minutes"), (-1, "Never")] {
            alarmMenu.add(title, checked: coach.alarmAfter == secs) { [weak self] in self?.coach.alarmAfter = secs }
        }

        let breaks = menu.submenu("Break Reminders")
        breaks.add("Remind Me Every:", enabled: false)
        let breakOptions: [(TimeInterval, String)] = [
            (1800, "30 minutes"), (2700, "45 minutes"), (3600, "1 hour"), (5400, "90 minutes"), (-1, "Off"),
        ]
        for (secs, title) in breakOptions {
            breaks.add("   " + title, checked: coach.breakEvery == secs) { [weak self] in self?.coach.breakEvery = secs }
        }
        breaks.addItem(.separator())
        breaks.add("Show as Banner (Stays on Screen)", checked: Notifier.breakBanner) {
            Notifier.breakBanner.toggle()
        }
        breaks.add("Preview Break Reminder") { [weak self] in self?.previewBreakReminder() }

        let stretchMenu = menu.submenu("Stretch Routine")
        stretchMenu.add("Offer Stretches", checked: stretches.enabled) { [weak self] in
            guard let self else { return }
            self.stretches.enabled.toggle()
        }
        if stretches.enabled {
            stretchMenu.add("Start Now (\(stretches.totalMinutes) min)") { [weak self] in self?.startStretches() }
            stretchMenu.addItem(.separator())
            let hold = stretchMenu.submenu("Hold Each Stretch")
            for secs in [20.0, 30, 45, 60] {
                hold.add("\(Int(secs)) seconds", checked: stretches.hold == secs) { [weak self] in self?.stretches.hold = secs }
            }
            stretchMenu.add("Chime Between Stretches", checked: stretches.chime) { [weak self] in
                guard let self else { return }
                self.stretches.chime.toggle()
            }
            stretchMenu.addItem(.separator())
            stretchMenu.add("Include:", enabled: false)
            let onlyOne = stretches.selected.count <= 1
            for s in StretchCatalog.all {
                let on = stretches.isIncluded(s)
                stretchMenu.add("\(s.name)  (\(s.area)\(s.sided ? ", both sides" : ""))", checked: on,
                                enabled: !(on && onlyOne)) { [weak self] in
                    self?.stretches.setIncluded(s, !on)
                }
            }
        }

        let sounds = menu.submenu("Sounds")
        for kind in ReminderKind.allCases {
            let sub = sounds.submenu(kind.title)
            let current = Sounds.choice(for: kind)
            var options = SoundChoice.builtIn
            if case .file = current { options.append(current) }
            for option in options {
                sub.add(option.title, checked: option == current) {
                    Sounds.set(option, for: kind)
                    Sounds.play(option)
                }
            }
            sub.addItem(.separator())
            sub.add("Choose Audio File…") { Sounds.chooseFile(for: kind) }
        }
        let sound = sounds.submenu("Alarm If Ignored")
        sound.add("Chime + voice reminder", checked: alarm.customURL == nil) { [weak self] in self?.alarm.customURL = nil }
        if let url = alarm.customURL {
            sound.add(url.lastPathComponent, checked: true) {}
        }
        sound.add("Choose Audio File…") { [weak self] in self?.chooseAlarmFile() }
        sound.addItem(.separator())
        if alarm.isPlaying {
            sound.add("Stop Alarm") { [weak self] in self?.alarm.stop() }
        } else {
            sound.add("Test Alarm") { [weak self] in self?.alarm.test() }
        }

        menu.addItem(.separator())
        menu.add("Launch at Login", checked: SMAppService.mainApp.status == .enabled) { [weak self] in
            self?.toggleLaunchAtLogin()
        }
        menu.add("Open Log") {
            NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs/PostureWatch.log"))
        }
        menu.add("Quit PostureWatch") { NSApp.terminate(nil) }
    }

    /// Shows the break reminder exactly as it would appear, without touching the break timer.
    private func previewBreakReminder() {
        let mins = Int((coach.sittingFor ?? coach.breakEvery) / 60)
        notifier.breakReminder(minutes: max(mins, 1))
    }

    private func chooseAlarmFile() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        panel.message = "Pick a sound to play when you keep ignoring posture reminders"
        if panel.runModal() == .OK, let url = panel.url {
            alarm.customURL = url
            alarm.test()
        }
    }

    /// Turn on "Launch at Login" once, the first time the app runs. After that the menu toggle is the user's choice.
    private func enableLaunchAtLoginOnFirstRun() {
        let key = "launchAtLoginInitialized"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        do {
            try SMAppService.mainApp.register()
            UserDefaults.standard.set(true, forKey: key)
            Log.write("Launch at login enabled (status: \(SMAppService.mainApp.status.rawValue))")
        } catch {
            Log.write("Could not enable launch at login: \(error)")
        }
    }

    private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Couldn't change Launch at Login"
            alert.informativeText = "\(error.localizedDescription)\n\nTip: add PostureWatch manually in System Settings › General › Login Items."
            alert.runModal()
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
