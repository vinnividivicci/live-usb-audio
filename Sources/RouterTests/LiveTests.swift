// Part of Live USB Audio, GPL-3.0-or-later. Added 2026-12-30.
import AudioRouterKit
import CRouterCore
import Foundation

/// Two independent device clocks around a bridge in "Fastest" mode. The input signal is its own
/// capture time, so every output sample tells exactly how old it is.
struct AgeSimulation {
    var stats = ARBridgeStats()
    var minAge = Double.infinity, maxAge = -Double.infinity  // after settling
    var dropoutsAfterSettling: Int64 = 0

    init(inPPM: Double, outPPM: Double, seconds: Double, jitter: Double, settle: Double = 10,
         mode: LatencyMode = .fastest, stall: ((Double) -> Double)? = nil) {
        let rate = 48000.0, buf = mode.bufferFrames
        var cfg = ARBridgeConfig()
        cfg.busChannels = 1
        cfg.inRate = rate; cfg.outRate = rate
        cfg.inMaxFrames = 8192; cfg.outMaxFrames = 8192
        cfg.inBufferFrames = Int32(buf); cfg.outBufferFrames = Int32(buf)
        cfg.halfTaps = Int32(mode.halfTaps)
        cfg.marginSeconds = mode.marginSeconds
        cfg.maxCorrectionPPM = 2000
        cfg.adaptStepSeconds = mode.adaptStepSeconds
        cfg.adaptMaxSeconds = mode.adaptMaxSeconds
        cfg.acquireOmega = mode.acquireOmega
        let b = ar_bridge_create(&cfg, nil)!
        defer { ar_bridge_destroy(b) }
        let inActual = rate * (1 + inPPM * 1e-6), outActual = rate * (1 + outPPM * 1e-6)
        var rng = SplitMix(seed: 42)
        let t0 = 1000.0
        var blk = [Float](repeating: 0, count: buf), out = blk
        var k = 0, j = 0
        var settledUnderruns: Int64 = 0
        while true {
            var tIn = Double(k + 1) * Double(buf) / inActual + rng.unit() * jitter
            tIn += stall?(tIn) ?? 0
            let tOut = Double(j) * Double(buf) / outActual + 0.0003 + rng.unit() * jitter
            if tOut > seconds { break }
            if tIn <= tOut {
                // Saw-tooth free: capture time relative to the start; float keeps < 2 µs resolution here.
                for i in 0..<buf { blk[i] = Float(Double(k * buf + i) / inActual) }
                blk.withUnsafeBufferPointer { p in
                    var q: UnsafePointer<Float>? = p.baseAddress
                    withUnsafePointer(to: &q) { ar_bridge_write(b, $0, 1, Int32(buf), t0 + tIn) }
                }
                k += 1
            } else {
                out.withUnsafeMutableBufferPointer { p in
                    var q: UnsafeMutablePointer<Float>? = p.baseAddress
                    withUnsafePointer(to: &q) { ar_bridge_read(b, $0, Int32(buf), t0 + tOut) }
                }
                ar_bridge_get_stats(b, &stats)
                if tOut < settle { settledUnderruns = stats.underruns }
                else if stats.state == 1 {
                    let age = Double(j) * Double(buf) / outActual + 0.0003 - Double(out[0])
                    minAge = min(minAge, age); maxAge = max(maxAge, age)
                }
                j += 1
            }
        }
        dropoutsAfterSettling = stats.underruns - settledUnderruns
    }
}

struct SplitMix {
    var s: UInt64
    init(seed: UInt64) { s = seed }
    mutating func next() -> UInt64 {
        s &+= 0x9E3779B97F4A7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    /// Uniform in ±0.5.
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) - 0.5 }
}

struct LiveTests {
    // The displayed router latency must be the real age of the audio.
    func delay() {
        for mode in [LatencyMode.fastest, .low] {
            let r = AgeSimulation(inPPM: 40, outPPM: -30, seconds: 120, jitter: 0.0001, settle: 100, mode: mode)
            let target = r.stats.targetFillFrames / 48000
            print(String(format: "[measure] %@: age %.2f–%.2f ms, target %.2f ms, underruns=%lld", mode.rawValue,
                         r.minAge * 1e3, r.maxAge * 1e3, target * 1e3, r.stats.underruns))
            expect(abs(r.minAge - target) < 0.0003 && abs(r.maxAge - target) < 0.0003, "age differs from target")
            expect(r.stats.underruns == 0)
            if mode == .fastest { expect(target < 0.0025) }
        }
    }

    func drift() {
        for (i, o) in [(200.0, -200.0), (-200.0, 200.0)] {
            let r = AgeSimulation(inPPM: i, outPPM: o, seconds: 60, jitter: 0.0002)
            print(String(format: "[measure] fastest %+.0f/%+.0f ppm: underruns=%lld corr=%.1f ppm margin=%.2f ms", i, o,
                         r.stats.underruns, r.stats.correctionPPM, r.stats.marginSeconds * 1e3))
            expect(r.dropoutsAfterSettling == 0)
            expect(r.stats.underruns == 0, "dropouts while locking")
        }
    }

    func voiceBand() {
        for f in [100.0, 1000, 5000, 10000, 15000] {
            let fit = measureSRC(freq: f, inRate: 48000, outRate: 48000 * 1.0001, halfTaps: LatencyMode.fastest.halfTaps)
            let err = fit.amplitudeDB - 20 * log10(0.5)
            print(String(format: "[measure] fastest filter %.0f Hz: %+.4f dB THD+N %.1f dB", f, err, fit.thdnDB))
            expect(abs(err) < 0.1, "\(f) Hz: \(err) dB")
            expect(fit.thdnDB < -80)
        }
    }

    func adapts() {
        // Every 0.5 s one input callback is 2 ms late: too much for the initial 0.5 ms margin.
        let late: (Double) -> Double = { t in t.truncatingRemainder(dividingBy: 0.5) < 0.0007 ? 0.002 : 0 }
        let r = AgeSimulation(inPPM: 0, outPPM: 0, seconds: 40, jitter: 0.0001, settle: 15, stall: late)
        print(String(format: "[measure] 2 ms stalls: underruns=%lld (after settling %lld) margin=%.2f ms",
                     r.stats.underruns, r.dropoutsAfterSettling, r.stats.marginSeconds * 1e3))
        expect(r.stats.underruns > 0 && r.dropoutsAfterSettling == 0)
        expect(r.stats.marginSeconds > 0.0005 && r.stats.marginSeconds <= 0.006)
    }

    func fixedMargin() {
        let r = AgeSimulation(inPPM: 0, outPPM: 0, seconds: 5, jitter: 0, mode: .low, stall: { $0 > 2 && $0 < 2.02 ? 0.02 : 0 })
        expect(r.stats.underruns > 0)
        expect(r.stats.marginSeconds == LatencyMode.low.marginSeconds)
    }

    func micMapping() {
        expect(KaraokeSetup.micCrosspoints(channel: 0, outputChannels: 2) == [Crosspoint(input: 0, output: 0), Crosspoint(input: 0, output: 1)])
        expect(KaraokeSetup.micCrosspoints(channel: 1, outputChannels: 8) == [Crosspoint(input: 1, output: 0), Crosspoint(input: 1, output: 1)])
        expect(KaraokeSetup.micCrosspoints(channel: 0, outputChannels: 1).count == 1)
    }

    func picking() {
        let mac = [AudioDeviceInfo(name: "MacBook Pro Microphone", transport: .builtIn, inputs: 1, outputs: 0),
                   AudioDeviceInfo(name: "MacBook Pro Speakers", transport: .builtIn, inputs: 0, outputs: 2),
                   AudioDeviceInfo(name: "CASTER", transport: .virtual, inputs: 20, outputs: 20)]
        expect(KaraokeSetup.pickMic(mac) == nil, "must not pick the built-in mic")
        expect(KaraokeSetup.pickTV(mac, defaultOutputUID: "MacBook Pro Speakers") == nil)
        let webcam = AudioDeviceInfo(name: "Webcam", transport: .usb, inputs: 1, outputs: 0)
        let solo = AudioDeviceInfo(name: "M-Track Solo", manufacturer: "M-Audio", transport: .usb, inputs: 2, outputs: 2)
        let tv = AudioDeviceInfo(name: "TV", transport: .hdmi, inputs: 0, outputs: 2)
        let monitor = AudioDeviceInfo(name: "Monitor", transport: .displayPort, inputs: 0, outputs: 2)
        expect(KaraokeSetup.pickMic(mac + [webcam, solo])?.name == "M-Track Solo")
        expect(KaraokeSetup.pickMic(mac + [webcam])?.name == "Webcam")
        expect(KaraokeSetup.pickTV(mac + [monitor, tv], defaultOutputUID: nil)?.name == "TV")
        expect(KaraokeSetup.pickTV(mac + [monitor, tv], defaultOutputUID: "Monitor")?.name == "Monitor")
    }

    func chirp() {
        let rate = 48000.0
        var rng = SplitMix(seed: 7)
        let ref = RoundTripProbe.chirp(rate: rate, amplitude: 1)
        var rec = (0..<38400).map { _ in Float(rng.unit() * 0.05) }
        expect(RoundTripProbe.locate(ref, in: rec) == nil, "found a chirp in pure noise")
        // Direct sound, then a louder reflection 5 ms later.
        for i in ref.indices { rec[4321 + i] += 0.04 * ref[i]; rec[4561 + i] += 0.05 * ref[i] }
        let at = RoundTripProbe.locate(ref, in: rec)
        expect(at.map { abs($0 - 4321) <= 1 } ?? false, "located at \(String(describing: at))")
    }

    func coded() {
        let rate = 48000.0, step = Int(CodedProbe.spacingSeconds * rate)
        for routed in [Float(0.03), 0] {
            var rng = SplitMix(seed: 3)
            var rec = (0..<(step * 16 + 48000)).map { _ in Float(rng.unit() * 0.1) }
            for (k, sign) in CodedProbe.signs.enumerated() {
                let b = CodedProbe.burst(code: k, rate: rate, amplitude: 1)
                for i in b.indices {
                    rec[k * step + 6000 + i] += 0.3 * b[i]                 // direct sound
                    rec[k * step + 6000 + 1250 + i] += 0.2 * b[i]          // room echo, 26 ms, much louder
                    rec[k * step + 6000 + 6638 + i] += sign * routed * b[i]  // through the app, 138.3 ms
                }
            }
            let a = CodedProbe.analyze(rec, rate: rate)
            print("[measure] coded, routed level \(routed): delay=\(String(describing: a.delay)) prominence=\(a.prominence)")
            expect(a.codesRead == 16)
            if routed > 0 { expect(a.delay.map { abs($0 - 6638 / rate) < 0.00005 } ?? false) }
            else { expect(a.delay == nil, "found a voice path that is not there") }
        }
    }
}
