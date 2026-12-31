// Part of Live USB Audio, GPL-3.0-or-later. Added 2026-12-30.
import Foundation

/// Microphone boost for a route. With this set, the route's volume slider acts before the limiter.
public struct VoiceSettings: Codable, Hashable, Sendable {
    public var boostDB: Double
    /// Input level (dBFS) under which the mic counts as silent.
    public var gateDB: Double
    /// Speaker-to-mic gain measured by the sound check (nil = not measured).
    public var loopDB: Double?
    public init(boostDB: Double, gateDB: Double, loopDB: Double? = nil) { self.boostDB = boostDB; self.gateDB = gateDB; self.loopDB = loopDB }
}

/// Turns "a moment of silence, then singing" into a boost that puts the voice level with loud music.
public enum VoiceSetup {
    /// Singing level wanted at the compressor: comes out near -12 dBFS, music is mastered around -14.
    public static let targetDB = -10.0
    public static let maxBoostDB = 50.0

    public enum Problem: Error, Equatable { case noVoice, tooLoud }

    /// RMS levels of short windows (linear), taken before any boost.
    /// Highest boost that keeps a loop with this speaker-to-mic gain from squealing:
    /// 3 dB for the fixed make-up gain, 10 dB for room resonances the sweep averages out.
    public static func maxBoost(loopDB: Double) -> Double { min(max(-loopDB - 13, 10), maxBoostDB) }

    public static func compute(quiet: [Float], singing: [Float], limit: Double = maxBoostDB) -> Result<VoiceSettings, Problem> {
        func db(_ x: Float) -> Double { 20 * log10(Double(max(x, 1e-6))) }
        guard let noise = percentile(quiet, 0.8).map(db), let voice = percentile(singing, 0.8).map(db) else { return .failure(.noVoice) }
        guard voice > noise + 10, voice > -85 else { return .failure(.noVoice) }
        if voice > -6 { return .failure(.tooLoud) }
        // The gate works on peaks: some way above the noise, well below the voice.
        let gate = min(noise + 14, voice - 12)
        return .success(VoiceSettings(boostDB: min(max(targetDB - voice, -10), min(limit, maxBoostDB)), gateDB: gate))
    }

    static func percentile(_ x: [Float], _ p: Double) -> Float? {
        guard x.count >= 10 else { return nil }
        return x.sorted()[Int(Double(x.count - 1) * p)]
    }
}

/// The listening part of the setup: a moment of silence, then singing. Fed with short RMS windows.
public struct VoiceSetupSession {
    public enum Phase: Equatable { case quiet, singing, finished(VoiceSettings), failed(VoiceSetup.Problem) }
    public static let settleSeconds = 0.7, quietSeconds = 2.5, voicedSeconds = 3.0, timeoutSeconds = 20.0

    public private(set) var phase: Phase = .quiet
    /// 0...1 within the current phase.
    public private(set) var progress = 0.0
    private var time = 0.0, voicedTime = 0.0
    private var quiet: [Float] = [], voiced: [Float] = []

    private let limit: Double
    /// Boost the voice would need, before the squeal limit.
    public private(set) var wantedBoostDB = 0.0

    public init(limit: Double = VoiceSetup.maxBoostDB) { self.limit = limit }

    public mutating func feed(level: Float, seconds: Double) {
        time += seconds
        switch phase {
        case .quiet:
            // The first moments contain the click or tap that started the setup.
            // Some wireless mics send digital silence between words: that counts as very quiet.
            if time > Self.settleSeconds { quiet.append(max(level, 1e-7)) }
            progress = min(time / (Self.settleSeconds + Self.quietSeconds), 1)
            if progress >= 1 { phase = .singing; time = 0; progress = 0 }
        case .singing:
            // Only windows with a voice in them count, so pauses and a late start do no harm.
            if let noise = VoiceSetup.percentile(quiet, 0.8), level > max(noise * 3.2, 5.7e-5) {
                voiced.append(level)
                voicedTime += seconds
            }
            progress = min(voicedTime / Self.voicedSeconds, 1)
            if progress >= 1 || time > Self.timeoutSeconds {
                if progress < 1 { phase = .failed(.noVoice); return }
                if case .success(let v) = VoiceSetup.compute(quiet: quiet, singing: voiced) { wantedBoostDB = v.boostDB }
                switch VoiceSetup.compute(quiet: quiet, singing: voiced, limit: limit) {
                case .success(let v): phase = .finished(v)
                case .failure(let e): phase = .failed(e)
                }
            }
        default: break
        }
    }
}
