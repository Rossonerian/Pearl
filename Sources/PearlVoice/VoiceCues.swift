import AppKit
import Foundation

/// Soft audio cues for voice turn boundaries. Off-by-flag, low volume, main queue only.
public enum VoiceCues {
    /// Set to false to silence all cues.
    public static var enabled = true
    /// Playback volume, 0...1.
    public static var volume: Float = 0.25

    private static var current: NSSound?

    /// Plays the "listening started" cue (system "Tink").
    public static func playStart() {
        play(named: "Tink")
    }

    /// Plays the "utterance captured" cue (system "Pop").
    public static func playStop() {
        play(named: "Pop")
    }

    private static func play(named name: String) {
        guard enabled else { return }
        DispatchQueue.main.async {
            guard let sound = NSSound(named: NSSound.Name(name)) else { return }
            sound.volume = volume
            current = sound
            sound.play()
        }
    }
}
