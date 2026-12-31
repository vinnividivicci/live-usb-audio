// Part of Live USB Audio, GPL-3.0-or-later. Added 2026-12-30.
import Accelerate
import AudioToolbox
import CRouterCore
import Foundation

/// Times a live voice path from outside, with a second microphone, in a room full of echoes.
///
/// The TV plays bursts of noise, each generated from its own number, so a burst can only be matched by its
/// own code. The router re-sends what the singer's mic picks up and flips the polarity of its copy per burst,
/// following `signs`. Weighting each burst's correlation by its sign cancels everything that did not go
/// through the router (direct sound, room echoes, TV processing).
public enum CodedProbe {
    public static let signs: [Float] = [1, -1, -1, 1, -1, 1, 1, -1, -1, 1, 1, -1, 1, -1, -1, 1]
    public static let burstSeconds = 0.25
    public static let spacingSeconds = 0.75
    static let searchSeconds = 0.4

    /// Band-limited (0.8–6 kHz) noise, a sum of random-phase tones derived from `code`. Same waveform at any rate.
    public static func burst(code: Int, rate: Double, amplitude: Double) -> [Float] {
        var state = UInt64(code + 1) &* 0x9E3779B97F4A7C15
        func unit() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double((state ^ (state >> 29)) >> 11) / Double(1 << 53)
        }
        let n = Int(rate * burstSeconds), first = Int(800 * burstSeconds), last = Int(6000 * burstSeconds)
        var out = [Double](repeating: 0, count: n)
        for k in first...last {
            let phase = 2 * .pi * unit(), w = 2 * .pi * Double(k) / burstSeconds / rate
            for i in 0..<n { out[i] += cos(w * Double(i) + phase) }
        }
        let peak = out.map(abs).max() ?? 1, fade = 0.005 * rate
        return out.enumerated().map { i, v in
            let edge = min(1, Double(min(i, n - 1 - i)) / fade)
            return Float(v / peak * amplitude * edge)
        }
    }

    public struct Analysis: Sendable {
        public var delay: Double?       // direct sound → re-sent copy, seconds
        public var candidate: Double?   // strongest peak even when it is too weak to trust
        public var codesRead: Int       // bursts whose own code matched better than any other
        public var prominence: Double   // peak / RMS of the sign-weighted correlation
        public var response: [Float] = []  // sign-weighted correlation, index 0 = direct sound
    }

    static func correlate(_ x: ArraySlice<Float>, _ ref: [Float]) -> [Float] {
        let n = x.count - ref.count + 1
        guard n > 0 else { return [] }
        var c = [Float](repeating: 0, count: n)
        Array(x).withUnsafeBufferPointer { vDSP_conv($0.baseAddress!, 1, ref, 1, &c, 1, vDSP_Length(n), vDSP_Length(ref.count)) }
        return c
    }

    /// `recording` starts when playback of the first burst started.
    public static func analyze(_ recording: [Float], rate: Double) -> Analysis {
        // Divided by energy as played, so every burst's direct sound and echoes weigh the same and cancel.
        let codes = signs.indices.map { k -> [Float] in
            let b = burst(code: k, rate: rate, amplitude: 1)
            return vDSP.divide(b, vDSP.sumOfSquares(b))
        }
        let step = Int(spacingSeconds * rate), len = codes[0].count
        // 1. Read each code and find the direct sound (same lag for every burst: one clock).
        var direct = [Float](repeating: 0, count: Int(searchSeconds * rate)), read = 0
        for k in codes.indices {
            let from = k * step
            guard from + direct.count + len <= recording.count else { return Analysis(delay: nil, codesRead: read, prominence: 0) }
            let seg = recording[from..<(from + direct.count + len - 1)]
            let own = correlate(seg, codes[k]), other = correlate(seg, codes[(k + 5) % codes.count])
            if vDSP.maximumMagnitude(own) > 2 * vDSP.maximumMagnitude(other) { read += 1 }
            vDSP.add(direct, own, result: &direct)
        }
        guard read >= codes.count * 3 / 4, let start = firstArrival(direct, rate: rate) else { return Analysis(delay: nil, codesRead: read, prominence: 0) }
        // 2. Keep only what follows the router's polarity pattern.
        let reach = min(Int(searchSeconds * rate), step - len)
        var routed = [Float](repeating: 0, count: reach)
        for k in codes.indices {
            let from = k * step + start
            guard from + reach + len <= recording.count else { return Analysis(delay: nil, codesRead: read, prominence: 0) }
            let c = correlate(recording[from..<(from + reach + len - 1)], codes[k])
            vDSP.add(multiplication: (c, signs[k]), routed, result: &routed)
        }
        // The first 2 ms hold only what is left of the direct sound; no USB → HDMI path is that short.
        let skip = Int(0.002 * rate), tail = Array(routed[skip...])
        let prominence = Double(vDSP.maximumMagnitude(tail) / max(vDSP.rootMeanSquare(tail), 1e-20))
        guard let at = firstArrival(tail, rate: rate) else { return Analysis(delay: nil, codesRead: read, prominence: prominence) }
        let strongest = tail.indices.max { abs(tail[$0]) < abs(tail[$1]) }.map { Double($0 + skip) / rate }
        guard prominence > 8 else { return Analysis(delay: nil, candidate: strongest, codesRead: read, prominence: prominence, response: routed) }
        return Analysis(delay: Double(at + skip) / rate, codesRead: read, prominence: prominence, response: routed)
    }

    static func firstArrival(_ c: [Float], rate: Double) -> Int? {
        let peak = vDSP.maximumMagnitude(c)
        guard peak > 0, let first = c.firstIndex(where: { abs($0) >= 0.6 * peak }) else { return nil }
        return (first..<min(c.count, first + Int(0.001 * rate))).max { abs(c[$0]) < abs(c[$1]) }
    }

    /// Plays the bursts on `output` and records `ear`. `setSign` is called in the gap before each burst.
    public static func run(ear: AudioDeviceInfo, output: AudioDeviceInfo, amplitude: Double = 0.4,
                           setSign: (Float) -> Void) throws -> Analysis {
        let inRate = ear.nominalSampleRate, outRate = output.nominalSampleRate
        var stimulus = [Float](repeating: 0, count: Int(outRate * spacingSeconds) * signs.count)
        for k in signs.indices {
            let b = burst(code: k, rate: outRate, amplitude: amplitude), at = k * Int(outRate * spacingSeconds)
            stimulus.replaceSubrange(at..<(at + b.count), with: b)
        }
        let capture = Int(inRate * (spacingSeconds * Double(signs.count) + 1))
        guard let probe = ar_probe_create(Int32(ear.inputChannels), 0, inRate, outRate, Int32(RoutingEngine.maxFrames),
                                          stimulus, Int32(stimulus.count), Int32(capture)) else {
            throw RoundTripProbe.ProbeError(message: "These devices cannot be measured.")
        }
        defer { ar_probe_destroy(probe) }
        let ref = UnsafeMutableRawPointer(probe)
        let outUnit = try HALUnit.make(device: output, input: false, channels: output.outputChannels, callback: ar_probe_output_callback_ptr(), refCon: ref)
        defer { HALUnit.dispose(outUnit) }
        let inUnit = try HALUnit.make(device: ear, input: true, channels: ear.inputChannels, callback: ar_probe_input_callback_ptr(), refCon: ref)
        defer { HALUnit.dispose(inUnit) }
        ar_probe_set_input_unit(probe, inUnit)
        try check(AudioOutputUnitStart(inUnit), "Starting input")
        try check(AudioOutputUnitStart(outUnit), "Starting output")
        Thread.sleep(forTimeInterval: 1.5)
        setSign(signs[0])
        Thread.sleep(forTimeInterval: 0.1)
        ar_probe_trigger(probe)
        let t0 = ar_host_time_seconds()
        for k in 1..<signs.count {
            // Late in the gap: the re-sent copy of the previous burst is over, the next one has not started.
            Thread.sleep(forTimeInterval: max(0, t0 + Double(k) * spacingSeconds - 0.02 - ar_host_time_seconds()))
            setSign(signs[k])
        }
        let deadline = Date().addingTimeInterval(spacingSeconds + 3)
        while ar_probe_done(probe) == 0 {
            guard Date() < deadline else { throw RoundTripProbe.ProbeError(message: "No audio is flowing.") }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return analyze(Array(UnsafeBufferPointer(start: ar_probe_capture(probe), count: capture)), rate: inRate)
    }
}
