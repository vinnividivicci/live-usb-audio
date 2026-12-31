// Part of Live USB Audio, GPL-3.0-or-later. Added 2026-12-30.
import Accelerate
import AudioToolbox
import CRouterCore
import Foundation

/// Plays short sweeps on one output while every given microphone listens at the same time.
/// Finds out which mic and which of its channels hears the output, how late, and how loudly.
public enum SoundCheck {
    public struct Mic: Sendable {
        public var device: AudioDeviceInfo
        /// nil: find the channel that hears best.
        public var channel: Int?
        public init(device: AudioDeviceInfo, channel: Int? = nil) { self.device = device; self.channel = channel }
    }

    public struct Hearing: Sendable {
        public var uid: String
        public var name: String
        public var channel: Int
        /// Play to record, including both devices' own latencies: median, and largest minus smallest.
        public var seconds: Double
        public var spread: Double
        public var heard: Int
        /// Speaker-to-mic gain in the loudest frequency band. With the boost added it must stay below 0, or it squeals.
        public var loopDB: Double
        public var inputLatency: Double
    }

    /// One sweep as the best microphone recorded it, time 0 = start of playback.
    public struct Shot: Sendable {
        public var output: String
        public var mic: String
        public var rate: Double
        public var recording: [Float]
        public var delay: Double?
        public var number: Int

        public init(output: String, mic: String, rate: Double, recording: [Float], delay: Double?, number: Int) {
            self.output = output; self.mic = mic; self.rate = rate; self.recording = recording; self.delay = delay; self.number = number
        }
    }

    public struct Result: Sendable {
        public var output: AudioDeviceInfo
        /// Only microphones that heard it, in the order given.
        public var mics: [Hearing]
        public func hearing(_ uid: String?) -> Hearing? { mics.first { $0.uid == uid } }
    }

    static let maxChannels = 8

    /// Starts at the first level and gets louder only while the first mic hears nothing. Blocking; routing must be stopped.
    public static func run(output: AudioDeviceInfo, mics: [Mic], shots: Int = 4, levels: [Double] = [0.1, 0.25, 0.5],
                           isCancelled: () -> Bool = { false }, onShot: ((Shot) -> Void)? = nil) throws -> Result {
        typealias Failure = RoundTripProbe.ProbeError
        let outRate = output.nominalSampleRate
        var probes: [(mic: Mic, probe: OpaquePointer, unit: AudioUnit)] = []
        var units: [AudioUnit] = []
        // Stop every callback before freeing what it uses.
        defer { units.forEach(HALUnit.dispose); probes.forEach { ar_probe_destroy($0.probe) } }
        let captureSeconds = RoundTripProbe.captureSeconds
        let silent = [Float](repeating: 0, count: Int(outRate * RoundTripProbe.chirpSeconds))
        var firstError: Error?
        for m in mics where m.device.hasInput {
            let rate = m.device.nominalSampleRate
            guard let p = ar_probe_create(Int32(m.device.inputChannels), Int32(m.channel ?? 0), rate, outRate, Int32(RoutingEngine.maxFrames),
                                          silent, Int32(silent.count), Int32(rate * captureSeconds)) else { continue }
            do {
                let u = try HALUnit.make(device: m.device, input: true, channels: m.device.inputChannels,
                                         callback: ar_probe_input_callback_ptr(), refCon: UnsafeMutableRawPointer(p))
                units.append(u)
                probes.append((m, p, u))
                ar_probe_set_input_unit(p, u)
                try check(AudioOutputUnitStart(u), "Starting \(m.device.name)")
            } catch {
                firstError = firstError ?? error
                if let i = probes.firstIndex(where: { $0.probe == p }) {
                    HALUnit.dispose(probes[i].unit)
                    units.removeAll { $0 == probes[i].unit }
                    probes.remove(at: i)
                }
                ar_probe_destroy(p)
            }
        }
        guard !probes.isEmpty else { throw firstError ?? Failure(message: "No microphone could be opened.") }

        // One player per level (the stimulus is fixed at creation); it listens to nothing.
        var players: [OpaquePointer] = []
        defer { players.forEach { ar_probe_destroy($0) } }
        for l in levels {
            let c = RoundTripProbe.chirp(rate: outRate, amplitude: l)
            guard let p = ar_probe_create(1, 0, outRate, outRate, Int32(RoutingEngine.maxFrames), c, Int32(c.count), 1) else {
                throw Failure(message: "\(output.name) cannot be measured.")
            }
            players.append(p)
        }

        var times: [[[Double]]] = probes.map { Array(repeating: [], count: min($0.mic.device.inputChannels, maxChannels)) }
        var gains = times
        var level = 0, counted = 0, number = 0
        while level < players.count, counted < shots {
            let player = players[level]
            let out = try HALUnit.make(device: output, input: false, channels: output.outputChannels,
                                       callback: ar_probe_output_callback_ptr(), refCon: UnsafeMutableRawPointer(player))
            defer { HALUnit.dispose(out) }
            try check(AudioOutputUnitStart(out), "Starting \(output.name)")
            Thread.sleep(forTimeInterval: number == 0 ? 1.5 : 0.4)  // TVs mute the first moments of a new stream; clocks settle
            var louder = false
            while counted < shots, !louder {
                if isCancelled() { throw CancellationError() }
                for p in probes { ar_probe_trigger(p.probe) }
                ar_probe_trigger(player)
                let deadline = Date().addingTimeInterval(captureSeconds + 1.5)
                while !(ar_probe_output_done(player) != 0 && probes.allSatisfy { ar_probe_input_done($0.probe) != 0 }) {
                    if Date() > deadline { break }
                    Thread.sleep(forTimeInterval: 0.01)
                }
                guard ar_probe_output_done(player) != 0, probes.contains(where: { ar_probe_input_done($0.probe) != 0 }) else {
                    throw Failure(message: "No audio is flowing. Check microphone permission and that both devices are connected.")
                }
                number += 1
                let played = ar_probe_play_time(player)
                var firstHeard = false
                var best: (gain: Double, shot: Shot)?
                for (i, p) in probes.enumerated() where ar_probe_input_done(p.probe) != 0 {
                    let rate = p.mic.device.nominalSampleRate, n = Int(rate * captureSeconds)
                    let ref = RoundTripProbe.chirp(rate: rate, amplitude: 1)
                    let start = ar_probe_capture_time(p.probe) - played
                    for ch in times[i].indices where p.mic.channel == nil || p.mic.channel == ch {
                        let rec = Array(UnsafeBufferPointer(start: ar_probe_capture_channel(p.probe, Int32(ch)), count: n))
                        let at = RoundTripProbe.locate(ref, in: rec).map { Double($0) / rate + start }.flatMap { $0 > -0.002 ? $0 : nil  /* nothing comes back before it was sent */ }
                        var gain = -200.0
                        if let at {
                            gain = bandGainDB(ref, rec, at: Int((at - start) * rate), rate: rate) - 20 * log10(levels[level])
                            times[i][ch].append(at)
                            gains[i][ch].append(gain)
                            if i == 0 { firstHeard = true }
                        }
                        if onShot != nil, best == nil || gain > best!.gain {
                            // Line the recording up with the start of playback.
                            let skip = Int(-start * rate)
                            let aligned = skip >= 0 ? Array(rec.dropFirst(skip)) : [Float](repeating: 0, count: -skip) + rec
                            best = (gain, Shot(output: output.name, mic: p.mic.device.name, rate: rate, recording: aligned, delay: at, number: number))
                        }
                    }
                }
                if let best { onShot?(best.shot) }
                if !firstHeard, level + 1 < players.count { louder = true } else { counted += 1 }
                // Nobody hears it, even at full level: no need to go on.
                if counted == 2, times.allSatisfy({ $0.allSatisfy(\.isEmpty) }) { counted = shots }
            }
            level += 1
        }

        var result = Result(output: output, mics: [])
        for (i, p) in probes.enumerated() {
            let found: [Hearing] = times[i].indices.compactMap { ch in
                guard let same = agreeing(times[i][ch], shots: shots) else { return nil }
                let g = gains[i][ch].sorted()
                return Hearing(uid: p.mic.device.uid, name: p.mic.device.name, channel: ch, seconds: same[same.count / 2], spread: same.last! - same.first!,
                               heard: same.count, loopDB: g[g.count / 2], inputLatency: p.mic.device.inputLatency)
            }
            if let h = found.max(by: { $0.loopDB < $1.loopDB }) { result.mics.append(h) }
        }
        return result
    }

    /// Room noise can look like the sweep once, but not in the same place again and again:
    /// the largest group within 2 ms of one another, sorted, if most shots are in it.
    public static func agreeing(_ times: [Double], shots: Int) -> [Double]? {
        let groups = times.map { t in times.filter { abs($0 - t) < 0.002 }.sorted() }
        guard let best = groups.max(by: { $0.count < $1.count }), best.count >= min(shots, max(2, (shots * 3 + 4) / 5)) else { return nil }
        return best
    }

    /// Gain from `ref` to its copy in `rec` at `at`, in the loudest of 12 bands between 1 and 5.5 kHz.
    public static func bandGainDB(_ ref: [Float], _ rec: [Float], at: Int, rate: Double) -> Double {
        let log2n = vDSP_Length(14), n = 1 << 14
        guard let fft = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return -200 }
        defer { vDSP_destroy_fftsetup(fft) }
        func power(_ x: ArraySlice<Float>) -> [Double] {
            var re = [Float](repeating: 0, count: n), im = re
            for (i, v) in x.prefix(n).enumerated() { re[i] = v }
            re.withUnsafeMutableBufferPointer { r in
                im.withUnsafeMutableBufferPointer { q in
                    var c = DSPSplitComplex(realp: r.baseAddress!, imagp: q.baseAddress!)
                    vDSP_fft_zip(fft, &c, 1, log2n, FFTDirection(FFT_FORWARD))
                }
            }
            return (0..<n / 2).map { Double(re[$0]) * Double(re[$0]) + Double(im[$0]) * Double(im[$0]) }
        }
        let from = max(0, at), to = min(rec.count, from + ref.count + Int(rate * 0.05))
        guard from < to else { return -200 }
        let a = power(ref[...]), b = power(rec[from..<to])
        let bands = 12, lo = 1000.0, hi = 5500.0
        var best = 0.0
        for k in 0..<bands {
            let f0 = lo * pow(hi / lo, Double(k) / Double(bands)), f1 = lo * pow(hi / lo, Double(k + 1) / Double(bands))
            let r = Int(f0 * Double(n) / rate)..<Int(f1 * Double(n) / rate)
            best = max(best, r.reduce(0) { $0 + b[$1] } / max(r.reduce(0) { $0 + a[$1] }, 1e-12))
        }
        return 10 * log10(max(best, 1e-20))
    }
}

extension AudioDeviceInfo {
    /// Fixed delays the driver reports, in seconds.
    public var inputLatency: Double { Double(inputLatencyFrames + inputSafetyOffset) / max(nominalSampleRate, 1) }
    public var outputLatency: Double { Double(outputLatencyFrames + outputSafetyOffset) / max(nominalSampleRate, 1) }
}
