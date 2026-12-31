// Part of Live USB Audio, GPL-3.0-or-later. Added 2026-12-30.
import AudioRouterKit
import CRouterCore
import Foundation

struct VoiceTests {
    static let rate = 48000.0

    /// Runs `input(n)` through a pass-through bridge with the voice chain. `heard` gets each output block.
    @discardableResult
    func run(boostDB: Double, gateDB: Double = -120, seconds: Double, enabled: Bool = true,
             input: (Int) -> Float, heard: ((Int, [Float]) -> Void)? = nil) -> (out: [Float], backoff: Float) {
        let block = 16
        let b = makeBridge(channels: 1, inRate: Self.rate, outRate: Self.rate, inBuf: block, outBuf: block, locked: true, margin: 0)
        defer { ar_bridge_destroy(b) }
        ar_bridge_set_voice(b, enabled ? 1 : 0, Float(pow(10, boostDB / 20)), Float(pow(10, gateDB / 20)))
        var out: [Float] = []
        for k in 0..<Int(seconds * Self.rate / Double(block)) {
            let t = 1000 + Double(k * block) / Self.rate
            bridgeWrite(b, [(0..<block).map { input(k * block + $0) }], t)
            let o = bridgeRead(b, channels: 1, frames: block, t)[0]
            heard?(k * block, o)
            out += o
        }
        return (out, ar_bridge_voice_backoff_db(b))
    }

    func db(_ x: ArraySlice<Float>) -> Double { 10 * log10(x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(x.count) + 1e-20) }

    /// A sung vowel: overtones falling off, vibrato, breath noise.
    func sung(_ n: Int, hz: Double, rmsDB: Double, vibrato: Double = 0.02) -> Float {
        let t = Double(n) / Self.rate
        let phase = 2 * Double.pi * (hz * t - vibrato * hz / (2 * .pi * 5.5) * cos(2 * .pi * 5.5 * t))
        let v = sin(phase) + 0.5 * sin(2 * phase) + 0.35 * sin(3 * phase) + 0.2 * sin(4 * phase)
        return Float(v * 1.19 * pow(10, rmsDB / 20))
    }

    func level() {
        for mic in [-55.0, -45, -30] {
            guard case .success(let v) = VoiceSetup.compute(quiet: [Float](repeating: 1e-4, count: 40),
                                                            singing: [Float](repeating: Float(pow(10, mic / 20)), count: 40)) else { expect(false); continue }
            let r = run(boostDB: v.boostDB, gateDB: v.gateDB, seconds: 4, input: { sung($0, hz: 220, rmsDB: mic) })
            let loud = run(boostDB: v.boostDB, gateDB: v.gateDB, seconds: 2, input: { sung($0, hz: 220, rmsDB: mic + 15) })
            let peak = max(r.out.map(abs).max()!, loud.out.map(abs).max()!)
            print(String(format: "[measure] mic %.0f dBFS, boost %.0f dB: out %.1f dBFS RMS, sudden +15 dB: %.1f dBFS, peak %.3f", mic, v.boostDB,
                         db(r.out[96000...]), db(loud.out[24000...]), peak))
            expect(abs(db(r.out[96000...]) + 12.5) < 1.5)
            expect(peak <= 0.8401)
        }
    }

    func noDelay() {
        func onset(_ on: Bool) -> Int? {
            run(boostDB: 0, seconds: 0.5, enabled: on, input: { $0 == 9000 ? 0.5 : 0 }).out.firstIndex { abs($0) > 0.05 }
        }
        let a = onset(false), b = onset(true)
        expect(a != nil && a == b, "\(String(describing: a)) vs \(String(describing: b))")
    }

    /// Mic hears the speaker after 60 ms through a room that favours 900 Hz, 8 dB above the squeal point.
    func feedback() {
        let delay = Int(0.06 * Self.rate), boost = 40.0
        var speaker = [Float](repeating: 0, count: Int(8 * Self.rate) + 48000)
        var rng = SplitMix(seed: 5)
        var y1 = 0.0, y2 = 0.0
        let w = 2 * Double.pi * 900 / Self.rate, q = 0.995
        let peakGain = 1 / ((1 - q) * sqrt(1 - 2 * q * cos(2 * w) + q * q))
        let loop = pow(10, (8 - boost - 3) / 20) / peakGain   // +3 dB is the chain's fixed make-up gain
        let r = run(boostDB: boost, seconds: 8, input: { n in
            let x = n >= delay ? Double(speaker[n - delay]) : 0
            let y = x * loop + 2 * q * cos(w) * y1 - q * q * y2
            y2 = y1; y1 = y
            return Float(y + rng.unit() * 2e-5)
        }, heard: { at, o in for i in o.indices { speaker[at + i] = o[i] } })
        let peakAt = stride(from: 0, to: r.out.count - 4800, by: 4800).map { db(r.out[$0..<($0 + 4800)]) }
        print("[measure] feedback, dBFS each 0.5 s: " + stride(from: 0, to: peakAt.count, by: 5).map { String(format: "%.0f", peakAt[$0]) }.joined(separator: " ") + String(format: "  turned down %.0f dB", r.backoff))
        expect(peakAt.max()! > -30, "simulation did not squeal")
        expect(peakAt.last! < -45, "still squealing")
        expect(r.backoff >= 6 && r.backoff <= 15)
    }

    func sungNotes() {
        for (hz, vib) in [(130.0, 0.0), (220, 0.02), (440, 0.0), (880, 0.01)] {
            let r = run(boostDB: 35, seconds: 5, input: { sung($0, hz: hz, rmsDB: -45, vibrato: vib) })
            expect(r.backoff == 0, "\(hz) Hz turned down \(r.backoff) dB")
        }
    }

    func gate() {
        var rng = SplitMix(seed: 9)
        let noise: (Int) -> Float = { n in Float(rng.unit() * 0.0004) + (n < 48000 ? self.sung(n, hz: 220, rmsDB: -40) : 0) }
        let on = run(boostDB: 30, gateDB: -60, seconds: 4, input: noise).out
        let off = run(boostDB: 30, seconds: 4, input: noise).out
        let cut = db(off[144000...]) - db(on[144000...])
        print(String(format: "[measure] noise between phrases: %.1f dB quieter", cut))
        expect(abs(cut - 12) < 1)
    }

    func setup() {
        func lv(_ d: Double) -> [Float] { [Float](repeating: Float(pow(10, d / 20)), count: 40) }
        if case .success(let v) = VoiceSetup.compute(quiet: lv(-80), singing: lv(-50)) {
            expect(abs(v.boostDB - 40) < 0.01 && abs(v.gateDB + 66) < 0.01)
        } else { expect(false) }
        // Half of the time breathing: the loud parts count.
        if case .success(let v) = VoiceSetup.compute(quiet: lv(-80), singing: lv(-78) + lv(-50)) { expect(abs(v.boostDB - 40) < 0.01) } else { expect(false) }
        if case .success(let v) = VoiceSetup.compute(quiet: lv(-100), singing: lv(-75)) { expect(v.boostDB == VoiceSetup.maxBoostDB) } else { expect(false) }
        expect(VoiceSetup.compute(quiet: lv(-80), singing: lv(-76)) == .failure(.noVoice))
        expect(VoiceSetup.compute(quiet: lv(-80), singing: lv(-3)) == .failure(.tooLoud))
        expect(VoiceSetup.compute(quiet: [], singing: []) == .failure(.noVoice))
    }

    func session() {
        func run(_ level: (Double) -> Double) -> (VoiceSetupSession.Phase, Double) {
            var s = VoiceSetupSession(), t = 0.0
            while t < 40 {
                if case .finished = s.phase { break }
                if case .failed = s.phase { break }
                s.feed(level: Float(pow(10, level(t) / 20)), seconds: 1.0 / 30)
                t += 1.0 / 30
            }
            return (s.phase, t)
        }
        // A click at the start, silence, singing from 6 s with a breath every second.
        let (p, t) = run { $0 < 0.4 ? -30 : $0 < 6 || $0.truncatingRemainder(dividingBy: 1) > 0.7 ? -80 : -50 }
        if case .finished(let v) = p { expect(abs(v.boostDB - 40) < 0.1); expect(t < 12, "took \(t) s") } else { expect(false, "\(p)") }
        expect(run { _ in -80 }.0 == .failed(.noVoice))
        // A mic that is digitally silent between words.
        if case .finished(let v) = run({ $0 < 5 ? -400 : -50 }).0 { expect(abs(v.boostDB - 40) < 0.1) } else { expect(false, "digital silence") }
        expect(run { $0 < 4 ? -80 : -4 }.0 == .failed(.tooLoud))
    }

    func loopGain() {
        let rate = 48000.0, ref = RoundTripProbe.chirp(rate: rate, amplitude: 1)
        var rng = SplitMix(seed: 4)
        var rec = (0..<38400).map { _ in Float(rng.unit() * 1e-4) }
        for i in ref.indices { rec[3000 + i] += 0.01 * ref[i] }
        let g = SoundCheck.bandGainDB(ref, rec, at: 3000, rate: rate)
        expect(abs(g + 40) < 0.5, "\(g) dB")
        expect(VoiceSetup.maxBoost(loopDB: -40) == 27)
        expect(VoiceSetup.maxBoost(loopDB: -90) == VoiceSetup.maxBoostDB)
        let q = [Float](repeating: 1e-4, count: 40), v = [Float](repeating: 0.00316, count: 40)
        if case .success(let s) = VoiceSetup.compute(quiet: q, singing: v, limit: 27) { expect(s.boostDB == 27) } else { expect(false) }
    }

    /// 2026-12-30: sound bar 136.16 / 151.79 ms, TV alone 58.89 / 79.75 ms (USB mic / Mac mic).
    func doctor() {
        func run(_ t: DelayTest, _ mic: Double?, _ ear: Double?) -> DelayRun {
            DelayRun(test: t, mic: mic.map { $0 / 1e3 }, ear: ear.map { $0 / 1e3 }, micInput: 0.00308, earInput: 0.03152, output: 0.01417, router: 0.0015)
        }
        var d = DelayDoctor(hasSoundBar: true, hasCable: true)
        expect(d.next == .baseline)
        d.add(run(.baseline, 136.16, 151.79))
        expect(d.next == .tvSpeakers)
        expect(d.parts.map(\.name) == ["Mac", "TV, sound bar and air"])
        d.add(run(.tvSpeakers, nil, 79.75))
        expect(abs(d.soundBar! - 0.07204) < 1e-6)
        expect(d.run(.tvSpeakers)!.estimated && abs(d.run(.tvSpeakers)!.total! - 0.05281) < 1e-6)
        d.add(run(.gameMode, nil, 69.75))
        expect(abs(d.gameMode! - 0.010) < 1e-6)
        d.add(run(.micCompare, 60, 80))
        expect(abs(d.microphone! - 0.00844) < 1e-6)
        d.skip(.cable)
        expect(d.next == nil)
        expect(abs(d.parts.reduce(0) { $0 + $1.seconds } - 0.13766) < 1e-6, "parts do not add up")
        expect(d.advice.first?.title == "Use the TV's own speakers")
        expect(DelayDoctor(hasSoundBar: false, hasCable: false).tests == [.baseline, .gameMode, .micCompare])
    }

    func spectrum() {
        let sp = SoundSpectrum(), rate = 48000.0
        let tone = (0..<1024).map { Float(0.1 * sin(2 * .pi * 1000 * Double($0) / rate)) }
        let c = sp.column(tone[...], rate: rate)
        let top = c.indices.max { c[$0] < c[$1] }!
        expect(abs(SoundSpectrum.frequency(bin: Double(top) + 0.5) / 1000 - 1) < 0.05, "\(SoundSpectrum.frequency(bin: Double(top)))")
        expect(abs(c[top] + 20) < 1, "\(c[top]) dB")
        let cols = sp.columns([Float](repeating: 0, count: 2880) + RoundTripProbe.chirp(rate: rate, amplitude: 1), rate: rate, seconds: 0.2, count: 160)
        let loud = cols.indices.filter { cols[$0].max()! > -20 }
        expect(abs(Double(loud.first!) / 800 - 0.067) < 0.012 && abs(Double(loud.last!) / 800 - 0.133) < 0.012, "\(loud.first!)…\(loud.last!)")
    }

    func scope() {
        let b = makeBridge(channels: 1, inRate: Self.rate, outRate: Self.rate, inBuf: 16, outBuf: 16, locked: true, margin: 0)
        defer { ar_bridge_destroy(b) }
        ar_bridge_set_voice(b, 1, 10, 0)
        for k in 0..<3000 {
            let t = 1000 + Double(k * 16) / Self.rate
            bridgeWrite(b, [(0..<16).map { sung(k * 16 + $0, hz: 300, rmsDB: -60) }], t)
            _ = bridgeRead(b, channels: 1, frames: 16, t)
        }
        var x = [Float](repeating: 0, count: 2048), y = x
        expect(ar_bridge_copy_scope(b, &x, &y, 2048) > 40000)
        expect(abs(db(y[...]) - db(x[...]) - 23) < 0.5, "\(db(y[...]) - db(x[...])) dB")
    }

    func agreeing() {
        expect(SoundCheck.agreeing([0.63872, 0.06972, -0.01327], shots: 4) == nil)
        expect(SoundCheck.agreeing([0.0589, 0.3, 0.0591], shots: 4) == nil)
        expect(SoundCheck.agreeing([0.3, 0.0589, 0.0591, 0.0588], shots: 4) == [0.0588, 0.0589, 0.0591])
        expect(SoundCheck.agreeing([0.0589], shots: 1) == [0.0589])
        expect(SoundCheck.agreeing([], shots: 4) == nil)
    }
}
