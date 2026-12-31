// Part of Live USB Audio, GPL-3.0-or-later. Added 2026-12-31.
import CRouterCore
import Foundation

public enum VoiceEffect: Int, Codable, CaseIterable, Identifiable, Sendable {
    case none = 0, studio, ballad, echo, double, radio, gentle, popStar, harmony, chipmunk, robot
    public var id: Int { rawValue }

    public var title: String {
        ["Off", "Studio", "Ballad", "Echo", "Double", "Radio", "Gentle Tuning", "Pop Star", "Harmony", "Chipmunk", "Robot"][rawValue]
    }
    public var help: String {
        ["Your plain voice.",
         "Light reverb, so your voice sits in the music.",
         "Bigger, longer reverb for slow songs.",
         "One soft repeat of what you sing.",
         "A second copy of your voice makes it thicker.",
         "Thin and gritty, like an old radio.",
         "Nudges you toward the right note.",
         "The robotic auto-tune sound.",
         "Adds a voice above and a voice below yours.",
         "Small and squeaky.",
         "Everything on one note, like a machine."][rawValue]
    }
    /// Needs the song's key to pick notes.
    public var usesKey: Bool { self == .gentle || self == .popStar || self == .harmony || self == .robot }
    /// Only the key's first note matters.
    public var usesRootOnly: Bool { self == .robot }
    public var defaultStrength: Double { self == .popStar || self == .robot || self == .chipmunk ? 1 : self == .studio ? 0.35 : 0.5 }

    /// How much louder than the plain voice full strength makes the loudest frequency (amplitude, on top of 1).
    /// Checked by the tests against the real effects.
    public var peakGain: Double { [0, 1.5, 2.7, 1.0, 1.1, 2.2, 0.5, 0.5, 1.3, 0.8, 0.8][rawValue] }
}

public struct EffectSettings: Codable, Hashable, Sendable {
    public enum Scale: Int, Codable, CaseIterable, Sendable { case any = 0, major, minor }
    public static let notes = ["C", "C♯", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"]

    public var effect = VoiceEffect.studio
    /// Strength per effect, so each keeps its own.
    public var strengths: [Int: Double] = [:]
    public var root = 0
    public var scale = Scale.any
    /// Follow the key of the music playing on the Mac.
    public var findKey = false
    public init(effect: VoiceEffect = .studio) { self.effect = effect }

    public var strength: Double {
        get { strengths[effect.rawValue] ?? effect.defaultStrength }
        set { strengths[effect.rawValue] = newValue }
    }

    /// Strongest setting that leaves the speaker-to-mic loop clear of squealing. Louder reverb and extra voices
    /// feed the mic too. Without a measured loop, assumes the least room the setup ever leaves (10 dB).
    public static func maxStrength(_ effect: VoiceEffect, voice: VoiceSettings, sliderDB: Double) -> Double {
        guard effect.peakGain > 0 else { return 1 }
        let margin = (voice.loopDB.map { -$0 - 3 - voice.boostDB } ?? 10) - max(sliderDB, 0)
        return min(max((pow(10, (margin - 6) / 20) - 1) / effect.peakGain, 0), 1)
    }
}

extension Route {
    public var effectSettings: EffectSettings { effects ?? EffectSettings() }
    /// Strength in use after the squeal limit.
    public var effectStrength: Double {
        let e = effectSettings
        return min(e.strength, voice.map { EffectSettings.maxStrength(e.effect, voice: $0, sliderDB: gainDB) } ?? 1)
    }
}
