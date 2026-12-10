import AppKit
import AVFoundation

/// Which reminder a sound setting belongs to. (The escalation alarm has its own setting in `Alarm`.)
enum ReminderKind: String, CaseIterable {
    case posture
    case breakTime = "break"

    var title: String { self == .posture ? "Posture Reminder" : "Break Reminder" }
    /// A different default per kind, so the two are easy to tell apart by ear.
    var defaultChoice: SoundChoice { self == .posture ? .systemDefault : .system("Hero") }
}

/// A reminder sound: the Mac's alert sound, nothing, one of the built-in macOS sounds, or an audio file.
enum SoundChoice: Equatable, Hashable {
    case systemDefault
    case none
    case system(String)
    case file(URL)

    static let systemNames = ["Basso", "Blow", "Bottle", "Frog", "Funk", "Glass", "Hero", "Morse",
                              "Ping", "Pop", "Purr", "Sosumi", "Submarine", "Tink"]

    /// Everything offered in pickers (a chosen file is added separately).
    static let builtIn: [SoundChoice] = [.systemDefault, .none] + systemNames.map { .system($0) }

    var title: String {
        switch self {
        case .systemDefault: return "Mac default"
        case .none: return "No sound"
        case .system(let n): return n
        case .file(let url): return url.deletingPathExtension().lastPathComponent
        }
    }

    fileprivate var stored: String {
        switch self {
        case .systemDefault: return "default"
        case .none: return "none"
        case .system(let n): return "system:" + n
        case .file(let url): return "file:" + url.path
        }
    }

    fileprivate init(stored: String) {
        if stored == "none" { self = .none }
        else if stored.hasPrefix("system:") { self = .system(String(stored.dropFirst(7))) }
        else if stored.hasPrefix("file:") { self = .file(URL(fileURLWithPath: String(stored.dropFirst(5)))) }
        else { self = .systemDefault }
    }
}

enum Sounds {
    static func choice(for kind: ReminderKind) -> SoundChoice {
        guard let s = UserDefaults.standard.string(forKey: "sound." + kind.rawValue) else { return kind.defaultChoice }
        let c = SoundChoice(stored: s)
        if case .file(let url) = c, !FileManager.default.fileExists(atPath: url.path) { return kind.defaultChoice }
        return c
    }

    static func set(_ choice: SoundChoice, for kind: ReminderKind) {
        UserDefaults.standard.set(choice.stored, forKey: "sound." + kind.rawValue)
    }

    private static var player: AVAudioPlayer? // kept alive while a file plays

    /// Plays a choice right away. `.systemDefault` plays the Mac's alert sound.
    static func play(_ choice: SoundChoice) {
        switch choice {
        case .none:
            break
        case .systemDefault:
            NSSound.beep()
        case .system(let name):
            NSSound(named: NSSound.Name(name))?.play()
        case .file(let url):
            player?.stop()
            player = try? AVAudioPlayer(contentsOf: url)
            player?.play()
        }
    }

    static func play(_ kind: ReminderKind) { play(choice(for: kind)) }

    /// Lets the user pick an audio file for a reminder; returns true if one was chosen.
    @discardableResult
    static func chooseFile(for kind: ReminderKind) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        panel.message = "Pick a sound for the \(kind.title.lowercased())"
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        set(.file(url), for: kind)
        play(.file(url))
        return true
    }
}
