import AppKit
import AVFoundation

/// The "you've ignored me long enough" sound. Either a chime + spoken reminder, or a user-chosen audio file on loop.
final class Alarm {
    private(set) var isPlaying = false
    private var player: AVAudioPlayer?
    private var testPlayer: AVAudioPlayer?
    private var timer: Timer?
    private let synth = AVSpeechSynthesizer()
    private var generation = 0

    private let phrases = [
        "Sit up straight!",
        "Shoulders back, chin in.",
        "Fix your posture, please.",
        "Your neck called. It wants a break.",
        "Hey! Posture!",
        "Ears over shoulders.",
    ]

    var customURL: URL? {
        get { UserDefaults.standard.string(forKey: "alarmPath").map { URL(fileURLWithPath: $0) } }
        set { UserDefaults.standard.set(newValue?.path, forKey: "alarmPath") }
    }

    func start() {
        guard !isPlaying else { return }
        isPlaying = true
        generation += 1
        if let url = customURL, let p = try? AVAudioPlayer(contentsOf: url) {
            p.numberOfLoops = -1
            p.play()
            player = p
        } else {
            cycle(generation)
            let gen = generation
            let t = Timer(timeInterval: 6, repeats: true) { [weak self] _ in self?.cycle(gen) }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    func stop() {
        guard isPlaying else { return }
        isPlaying = false
        generation += 1
        player?.stop()
        player = nil
        timer?.invalidate()
        timer = nil
        synth.stopSpeaking(at: .immediate)
    }

    /// Plays one short round so the user can hear what the alarm sounds like.
    func test() {
        if let url = customURL, let p = try? AVAudioPlayer(contentsOf: url) {
            testPlayer = p
            p.play()
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                self?.testPlayer?.stop()
                self?.testPlayer = nil
            }
        } else {
            cycle(generation)
        }
    }

    private func cycle(_ gen: Int) {
        guard gen == generation else { return }
        NSSound(named: "Sosumi")?.play()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            guard let self, gen == self.generation, let text = self.phrases.randomElement() else { return }
            self.synth.speak(AVSpeechUtterance(string: text))
        }
    }
}
