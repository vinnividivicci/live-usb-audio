// Part of Live USB Audio, GPL-3.0-or-later. Added 2026-12-30.
import Accelerate
import AudioToolbox
import CRouterCore
import Foundation

/// Measures the delay from playing a sound to getting it back through the microphone:
/// output device, HDMI, TV, speakers, air, microphone, input device.
///
/// `seconds` plus the router's buffer (`targetFillFrames / inRate`) is the delay a live voice has.
/// Blocking; call off the main thread, with routing stopped (otherwise the chirp is re-amplified).
public enum RoundTripProbe {
    public struct Result: Sendable {
        /// Median over the shots that were heard, in seconds.
        public var seconds: Double
        /// Largest minus smallest shot.
        public var spread: Double
        public var heard: Int
        public var shots: Int
    }

    public struct ProbeError: Error, LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    static let chirpSeconds = 0.08
    static let captureSeconds = 0.8

    /// Hann-windowed 800 Hz → 6 kHz sweep: survives small speakers, ignores hum and most room noise.
    public static func chirp(rate: Double, amplitude: Double) -> [Float] {
        let n = Int(rate * chirpSeconds), f0 = 800.0, f1 = 6000.0
        return (0..<n).map { i in
            let t = Double(i) / rate
            let phase = 2 * Double.pi * (f0 * t + (f1 - f0) * t * t / (2 * chirpSeconds))
            return Float(amplitude * sin(phase) * 0.5 * (1 - cos(2 * .pi * Double(i) / Double(n))))
        }
    }

    /// Start of `reference` in `recording` (frames), or nil if it is not clearly there.
    public static func locate(_ reference: [Float], in recording: [Float]) -> Int? {
        guard recording.count > reference.count else { return nil }
        let n = recording.count - reference.count + 1
        var corr = [Float](repeating: 0, count: n)
        vDSP_conv(recording, 1, reference, 1, &corr, 1, vDSP_Length(n), vDSP_Length(reference.count))
        var peak: Float = 0, rms: Float = 0
        vDSP_maxmgv(corr, 1, &peak, vDSP_Length(n))
        vDSP_rmsqv(corr, 1, &rms, vDSP_Length(n))
        guard peak > 0, peak > 8 * rms else { return nil }
        // Direct sound arrives before stronger reflections: take the first strong arrival. The correlation
        // ripples at the chirp's frequency, so its true position is the maximum within the next millisecond.
        guard let first = corr.firstIndex(where: { abs($0) >= 0.6 * peak }) else { return nil }
        let end = min(n, first + Int(Double(reference.count) * 0.001 / chirpSeconds))
        return (first..<end).max { abs(corr[$0]) < abs(corr[$1]) }
    }

    public static func run(input: AudioDeviceInfo, channel: Int, output: AudioDeviceInfo,
                           shots: Int = 5, amplitude: Double = 0.25) throws -> Result {
        let r = try SoundCheck.run(output: output, mics: [.init(device: input, channel: channel)], shots: shots, levels: [amplitude])
        guard let m = r.mics.first, m.heard > shots / 2 else {
            throw ProbeError(message: "The microphone did not hear the test sound. Turn up the mic and the TV, hold the mic near the speaker, and try again.")
        }
        return Result(seconds: m.seconds, spread: m.spread, heard: m.heard, shots: shots)
    }
}
