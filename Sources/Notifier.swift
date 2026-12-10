import AppKit
import UserNotifications

final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    var onSnooze: (() -> Void)?
    private let center = UNUserNotificationCenter.current()
    private(set) var authorized = false
    private let nagID = "posture-nag"
    private let breakID = "break-reminder"
    var onBreakSnooze: (() -> Void)?
    var onStartStretches: (() -> Void)?
    /// Show / hide the on-screen break banner (when the banner style is on).
    var onShowBreakBanner: ((_ minutes: Int, _ tip: String) -> Void)?
    var onHideBreakBanner: (() -> Void)?

    /// Break reminders as a banner that stays on screen until answered (default), or as a normal notification.
    static var breakBanner: Bool {
        get { UserDefaults.standard.object(forKey: "breakBanner") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "breakBanner") }
    }

    static let breakTips = [
        "Stand up, walk around and get some water.",
        "Stand up and stretch: reach overhead, open up your chest.",
        "Take a short walk and look at something far away to rest your eyes.",
        "Stand up, roll your shoulders and do a few chin tucks.",
    ]

    /// Re-reads the permission (the user may have changed it in System Settings).
    func refreshAuthorization() {
        center.getNotificationSettings { settings in
            let ok = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            DispatchQueue.main.async { self.authorized = ok }
        }
    }

    func setup() {
        center.delegate = self
        let snooze = UNNotificationAction(identifier: "SNOOZE", title: "Snooze 15 min", options: [])
        let category = UNNotificationCategory(identifier: "POSTURE", actions: [snooze], intentIdentifiers: [], options: [])
        let breakSnooze = UNNotificationAction(identifier: "SNOOZE_BREAK", title: "Remind me in 10 min", options: [])
        let breakCategory = UNNotificationCategory(identifier: "BREAK", actions: [breakSnooze], intentIdentifiers: [], options: [])
        let stretch = UNNotificationAction(identifier: "START_STRETCH", title: "Start stretches", options: [.foreground])
        let stretchCategory = UNNotificationCategory(identifier: "BREAK_STRETCH", actions: [stretch, breakSnooze],
                                                     intentIdentifiers: [], options: [])
        center.setNotificationCategories([category, breakCategory, stretchCategory])
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            DispatchQueue.main.async { self.authorized = granted }
            Log.write("Notifications authorized: \(granted) \(error.map { "\($0)" } ?? "")")
        }
    }

    func nag(_ issues: [Issue], level: Int) {
        let title: String
        switch level {
        case 1: title = "Check your posture"
        case 2: title = "Still slouching 👀"
        default: title = "Seriously — sit up straight!"
        }
        var body = issues.map(\.rawValue).joined(separator: " · ")
        if let first = issues.first { body += "\n" + first.tip }
        post(id: nagID, title: title, body: body, category: "POSTURE", sound: .posture)
    }

    func breakReminder(minutes: Int) {
        let tip = Self.breakTips.randomElement()!
        if Self.breakBanner, let show = onShowBreakBanner {
            show(minutes, tip)
            Sounds.play(.breakTime)
            return
        }
        let stretches = StretchSettings.shared
        if stretches.enabled {
            post(id: breakID, title: "Time for a break",
                 body: "You've been sitting for \(minutes) min. \(tip) "
                     + "Or click to start a \(stretches.totalMinutes)-min stretch routine.",
                 category: "BREAK_STRETCH", sound: .breakTime)
        } else {
            post(id: breakID, title: "Time for a break",
                 body: "You've been sitting for \(minutes) min. \(tip) A couple of minutes is enough.",
                 category: "BREAK", sound: .breakTime)
        }
    }

    func clearBreakReminder() {
        center.removeDeliveredNotifications(withIdentifiers: [breakID])
        onHideBreakBanner?()
    }

    func info(title: String, body: String) {
        post(id: UUID().uuidString, title: title, body: body, category: nil, sound: nil)
    }

    func clearNags() {
        center.removeDeliveredNotifications(withIdentifiers: [nagID])
    }

    /// `sound`: which reminder's sound setting to use; nil = the Mac's alert sound.
    private func post(id: String, title: String, body: String, category: String?, sound kind: ReminderKind?) {
        let choice = kind.map(Sounds.choice(for:)) ?? .systemDefault
        // Built-in and custom sounds are played by the app itself; the notification stays silent then.
        switch choice {
        case .system, .file: Sounds.play(choice)
        case .systemDefault, .none: break
        }
        guard authorized else {
            fallback(title: title, body: body, sound: choice)
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = choice == .systemDefault ? .default : nil
        if let category { content.categoryIdentifier = category }
        // Same id for nags → each new one replaces the previous instead of piling up.
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) { error in
            if let error { Log.write("Notification error: \(error)") }
        }
    }

    /// Used if the user denied notification permission for the app: AppleScript notifications still show up.
    private func fallback(title: String, body: String, sound: SoundChoice) {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        let soundPart = sound == .systemDefault ? " sound name \"Funk\"" : "" // other choices are played by the app
        p.arguments = ["-e", "display notification \"\(esc(body))\" with title \"\(esc(title))\"" + soundPart]
        try? p.run()
    }

    // Show banners even when the app is "active".
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.actionIdentifier == "SNOOZE" {
            DispatchQueue.main.async { self.onSnooze?() }
        } else if response.actionIdentifier == "SNOOZE_BREAK" {
            DispatchQueue.main.async { self.onBreakSnooze?() }
        } else if response.actionIdentifier == "START_STRETCH"
                    || (response.actionIdentifier == UNNotificationDefaultActionIdentifier
                        && response.notification.request.content.categoryIdentifier == "BREAK_STRETCH") {
            DispatchQueue.main.async { self.onStartStretches?() }
        }
        completionHandler()
    }
}
