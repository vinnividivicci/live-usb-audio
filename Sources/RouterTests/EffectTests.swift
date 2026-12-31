// Part of Live USB Audio, GPL-3.0-or-later. Added 2026-12-31.
import AudioRouterKit
import CRouterCore
import Foundation

struct EffectTests {
    let rate = 48000.0, all = Array(Int32(1)...10)
    let names = ["None", "Studio", "Ballad", "Echo", "Double", "Radio", "Gentle", "Pop Star", "Harmony", "Chipmunk", "Robot"]
    let v = VoiceTests()

    func run(_ fx: Int32, _ x: [Float]) -> (y: [Float], delay: Double) { run(fx, 0.7, x) }
    func run(_ fx: Int32, _ strength: Float, root: Int32 = 0, scale: Int32 = 1, rate: Double = 48000, _ x: [Float]) -> (y: [Float], delay: Double) {
        let f = ar_fx_create(rate)!
        defer { ar_fx_destroy(f) }
        ar_fx_set(f, fx, strength, root, scale)
        var warm = [Float](repeating: 0, count: Int(rate * 0.1))
        ar_fx_process(f, &warm, Int32(warm.count))
        var y = x
        y.withUnsafeMutableBufferPointer { p in
            for i in stride(from: 0, to: p.count - 15, by: 16) { ar_fx_process(f, p.baseAddress! + i, 16) }
        }
        return (y, Double(ar_fx_added_delay(f)))
    }

    /// Synthetic vowel: pulses through three resonances, so formants stay put when the pitch moves.
    func vowel(_ seconds: Double, _ hz: (Double) -> Double) -> [Float] {
        var phase = 0.0, z = [(0.0, 0.0), (0.0, 0.0), (0.0, 0.0)], out: [Float] = []
        let res = [(600.0, 80.0, 1.0), (1100.0, 100.0, 0.5), (2500.0, 140.0, 0.25)]
        for n in 0..<Int(seconds * rate) {
            phase += hz(Double(n) / rate) / rate
            var e = 0.0
            if phase >= 1 { phase -= 1; e = 1 }
            var y = 0.0
            for k in res.indices {
                let q = exp(-Double.pi * res[k].1 / rate), w = 2 * Double.pi * res[k].0 / rate
                let s = e + 2 * q * cos(w) * z[k].0 - q * q * z[k].1
                z[k] = (s, z[k].0)
                y += s * res[k].2 * sin(w)
            }
            out.append(Float(0.25 * y))
        }
        return out
    }

    /// Strength of a frequency, dBFS.
    func tone(_ x: ArraySlice<Float>, _ hz: Double) -> Double {
        var a = 0.0, b = 0.0, w = 0.0
        let n = x.count
        for (i, s) in x.enumerated() {
            let h = 0.5 - 0.5 * cos(2 * .pi * Double(i) / Double(n)), p = 2 * Double.pi * hz * Double(i) / rate
            a += Double(s) * h * cos(p); b += Double(s) * h * sin(p); w += h
        }
        return 20 * log10(2 * (a * a + b * b).squareRoot() / w + 1e-12)
    }

    /// Fundamental by autocorrelation, independent of the detector under test.
    func pitch(_ x: ArraySlice<Float>, _ lo: Double = 60, _ hi: Double = 1200) -> Double {
        let a = Array(x)
        func c(_ t: Int) -> Double {
            var s = 0.0, p = 1e-12, q = 1e-12
            for i in 0..<(a.count - t) { s += Double(a[i] * a[i + t]); p += Double(a[i] * a[i]); q += Double(a[i + t] * a[i + t]) }
            return s / (p * q).squareRoot()
        }
        let lags = Int(rate / hi)...Int(rate / lo), v = lags.map(c), top = v.max()!
        var i = v.firstIndex { $0 > top * 0.93 }!
        while i + 1 < v.count, v[i + 1] > v[i] { i += 1 }
        guard i > 0, i + 1 < v.count else { return rate / Double(lags.lowerBound + i) }
        return rate / (Double(lags.lowerBound + i) + 0.5 * (v[i - 1] - v[i + 1]) / (v[i - 1] - 2 * v[i] + v[i + 1]))
    }
    func cents(_ a: Double, _ b: Double) -> Double { 1200 * log2(a / b) }

    func direct() {
        for fx in Int32(1)...4 {
            var x = [Float](repeating: 0, count: 24000)
            x[1000] = 0.5
            let y = run(fx, x)
            expect(abs(y.y[1000] - 0.5) < 0.01 && y.y[..<1000].allSatisfy { abs($0) < 1e-6 } && y.delay == 0, names[Int(fx)])
        }
        // Radio is a filter: its answer starts at once.
        var x = [Float](repeating: 0, count: 4800)
        x[1000] = 0.5
        let y = run(5, x).y
        expect(y.firstIndex { abs($0) > 1e-4 } == 1000 && y.indices.max { abs(y[$0]) < abs(y[$1]) }! < 1020)
    }

    func spaces() {
        for (fx, t60) in [(Int32(1), 1.1), (2, 2.8)] {
            var rng = SplitMix(seed: 2)
            let x = (0..<Int(rate * 3)).map { $0 < 24000 ? Float(rng.unit() * 0.2) : 0 }
            let y = run(fx, x).y
            func level(_ t: Double) -> Double { v.db(y[Int(t * rate)..<Int((t + 0.1) * rate)]) }
            let measured = 60 * 0.5 / (level(0.7) - level(1.2))
            print(String(format: "[measure] %@: decay to -60 dB in %.2f s, wet %.1f dB below voice", names[Int(fx)], measured, v.db(x[..<24000]) - level(0.55)))
            expect(measured > t60 * 0.6 && measured < t60 * 1.2)
        }
        var x = [Float](repeating: 0, count: 24000)
        for i in 0..<480 { x[i] = Float(0.4 * sin(2 * .pi * 500 * Double(i) / rate) * sin(.pi * Double(i) / 480)) }
        let y = run(3, x).y
        let at = (2400..<12000).max { abs(y[$0]) < abs(y[$1]) }!
        expect(abs(Double(at) / rate - 0.175) < 0.006, "echo at \(Double(at) / rate)")
    }

    func tuning() {
        // 30 cents flat of A3 and sharp of E4, in C major; B-flat is not in the key and must move.
        for (hz, to, delayMS) in [(216.2, 220.0, 5.0), (335.5, 329.63, 4.0), (110 * 0.983, 110.0, 8.0), (87.0, 87.31, 10.0), (698.46 * 1.012, 698.46, 3.0)] {
            let x = vowel(2.5) { _ in hz }
            for fx in [Int32(6), 7] {
                let r = run(fx, 1, x), got = pitch(r.y[72000..<96000])
                print(String(format: "[measure] %@ %.1f Hz -> %.2f (want %.2f), adds %.1f ms", names[Int(fx)], hz, got, to, r.delay * 1e3))
                expect(abs(cents(got, to)) < 6, "\(names[Int(fx)]) \(hz) -> \(got)")
                expect(r.delay * 1e3 < delayMS && r.delay > 0)
            }
        }
        let r = run(7, 1, vowel(2.5) { _ in 233.08 })
        let got = pitch(r.y[72000..<96000])
        expect(min(abs(cents(got, 220)), abs(cents(got, 246.94))) < 6, "B flat went to \(got)")
        // Vibrato: Pop Star flattens it, a small gentle setting leaves most of it.
        let vib = vowel(3) { 220 * pow(2, 0.4 * sin(2 * .pi * 5 * $0) / 12) }
        func swing(_ y: [Float]) -> Double {
            let p = stride(from: 72000, to: 120000, by: 1200).map { pitch(y[$0..<($0 + 1200)], 150, 320) }
            return cents(p.max()!, p.min()!)
        }
        let dry = swing(vib), pop = swing(run(7, 1, vib).y), soft = swing(run(6, 0.4, vib).y)
        print(String(format: "[measure] vibrato %.0f cents, Pop Star %.0f, Gentle %.0f", dry, pop, soft))
        expect(pop < dry * 0.45 && soft > dry * 0.6)
    }

    func harmony() {
        // A3 in C major: C4 above, E3 below.
        let x = vowel(2.5) { _ in 220 }
        let y = run(8, 1, x).y[72000..<96000]
        for hz in [220.0, 261.63 * 2, 164.81 * 3] {
            let d = tone(x[72000..<96000], hz == 220 ? 220 : 440), t = tone(y, hz)
            print(String(format: "[measure] harmony %.0f Hz: %.1f dB (voice %.1f)", hz, t, d))
            expect(t > d - 18)
        }
        expect(tone(y, 235) < tone(y, 220) - 25)
    }

    func characters() {
        let x = vowel(2.5) { _ in 150 }
        let c = run(9, 1, x), up = pitch(c.y[72000..<96000])
        expect(abs(cents(up, 300)) < 15, "chipmunk \(up)")
        // Robot: a glide comes out on one note (A here).
        let r = run(10, 1, root: 9, vowel(3) { 120 + 40 * $0 })
        let p = [48000, 80000, 110000].map { pitch(r.y[$0..<($0 + 9600)], 60, 400) }
        print(String(format: "[measure] chipmunk 150 -> %.1f Hz adds %.1f ms; robot %.1f %.1f %.1f Hz adds %.1f ms", up, c.delay * 1e3, p[0], p[1], p[2], r.delay * 1e3))
        // The third reading sits between two similar peaks; judge the spectrum, where every line must be a multiple of 110 Hz.
        for at in [48000, 80000, 110000] {
            let y = r.y[at..<(at + 19200)]
            func sum(_ hz: Double) -> Double { (4...12).map { pow(10, tone(y, hz * Double($0)) / 10) }.reduce(0, +) }
            let best = stride(from: 100.0, through: 121, by: 0.25).max { sum($0) < sum($1) }!
            print(String(format: "[measure] Robot spectrum %.2f Hz", best))
            expect(abs(cents(best, 110)) < 20, "robot \(best) Hz")
        }
        expect(c.delay < 0.015 && r.delay < 0.015)
    }

    /// All effects on difficult input at several rates, switched while sounding: finite, bounded, no clicks, silent after silence.
    func robust() {
        for rate in [44100.0, 48000, 96000] {
            let f = ar_fx_create(rate)!
            defer { ar_fx_destroy(f) }
            var rng = SplitMix(seed: 8), worst: Float = 0, step: Float = 0, last: Float = 0, n = 0
            for k in 0..<4000 {
                ar_fx_set(f, Int32((k / 97) % 11), Float((k / 13) % 11) / 10, Int32(k / 200), Int32(k / 300 % 3))
                var b = (0..<16).map { _ -> Float in
                    n += 1
                    let t = Double(n) / rate, seg = k / 500 % 4
                    return seg == 0 ? Float(0.3 * sin(2 * .pi * 300 * t)) : seg == 1 ? Float(rng.unit() * 0.02) : seg == 2 ? 0 : Float(0.2 * sin(2 * .pi * (100 + 200 * t) * t))
                }
                ar_fx_process(f, &b, 16)
                for v in b { worst = max(worst, v.isFinite ? abs(v) : .infinity); if k / 500 % 4 == 0, (k % 500) > 20 { step = max(step, abs(v - last)) }; last = v }
            }
            expect(worst < 3, "peak \(worst)")
            expect(step < 0.35, "click \(step)")
            for fx in all {
                ar_fx_set(f, fx, 1, 0, 1)
                var z = [Float](repeating: 0, count: Int(rate * 8))
                ar_fx_process(f, &z, Int32(z.count))
                expect(z.suffix(4800).allSatisfy { abs($0) < 1e-5 }, "\(names[Int(fx)]) never goes silent")
            }
        }
    }

    func cost() {
        let x = vowel(4) { 180 + 20 * $0 }
        for fx in all {
            let f = ar_fx_create(rate)!
            defer { ar_fx_destroy(f) }
            ar_fx_set(f, fx, 1, 0, 1)
            var y = x, times: [Double] = []
            y.withUnsafeMutableBufferPointer { p in
                for i in stride(from: 0, to: p.count - 15, by: 16) {
                    let t = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                    ar_fx_process(f, p.baseAddress! + i, 16)
                    times.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - t) / 1000)
                }
            }
            times.sort()
            print(String(format: "[measure] %@: %.1f us average, %.1f us 99.9%% of 333 us", names[Int(fx)], times.reduce(0, +) / Double(times.count), times[times.count * 999 / 1000]))
            expect(times[times.count * 999 / 1000] < 110)
        }
    }

    func chain() {
        for fx in all {
            let b = makeBridge(channels: 1, inRate: rate, outRate: rate, inBuf: 16, outBuf: 16, locked: true, margin: 0)
            defer { ar_bridge_destroy(b) }
            ar_bridge_set_voice(b, 1, 100, 0)
            ar_fx_set(ar_bridge_fx(b), fx, 1, 0, 1)
            var peak: Float = 0
            for k in 0..<6000 {
                let t = 1000 + Double(k * 16) / rate
                bridgeWrite(b, [(0..<16).map { v.sung(k * 16 + $0, hz: 220, rmsDB: -35) }], t)
                peak = max(peak, bridgeRead(b, channels: 1, frames: 16, t)[0].map(abs).max()!)
            }
            expect(peak <= 0.8401 && peak > 0.2, "\(names[Int(fx)]) peak \(peak)")
            expect(ar_bridge_voice_backoff_db(b) == 0, "\(names[Int(fx)]) taken for squealing")
        }
    }

    /// The squeal limit relies on these numbers: no frequency may come out louder than promised.
    func peakGain() {
        for fx in VoiceEffect.allCases where fx != .none {
            var rng = SplitMix(seed: 4)
            let pitched = fx.rawValue >= 6
            let x = pitched ? vowel(4) { _ in 196 } : (0..<Int(rate * 6)).map { _ in Float(rng.unit() * 0.01) }
            let y = run(Int32(fx.rawValue), 1, x).y
            // Quiet input, averaged spectrum against the input's.
            var worst = 0.0
            let from = 48000, len = 48000
            if pitched {
                worst = v.db(y[from..<(from + 2 * len)]) - v.db(x[from..<(from + 2 * len)])
            } else {
                for hz in stride(from: 100.0, to: 6000, by: 173) {
                    func power(_ s: [Float]) -> Double { stride(from: from, to: s.count - 4800, by: 4800).map { pow(10, tone(s[$0..<($0 + 4800)], hz) / 10) }.reduce(0, +) }
                    worst = max(worst, 10 * log10(power(y) / power(x)))
                }
            }
            let promised = 20 * log10(1 + fx.peakGain)
            print(String(format: "[measure] Loudest gain %@ %.1f dB, limit assumes %.1f", fx.title, worst, promised))
            expect(worst <= promised, fx.title)
        }
        let near = VoiceSettings(boostDB: 30, gateDB: -60, loopDB: -43), far = VoiceSettings(boostDB: 30, gateDB: -60, loopDB: -70), old = VoiceSettings(boostDB: 30, gateDB: -60)
        for fx in VoiceEffect.allCases where fx != .none {
            let a = EffectSettings.maxStrength(fx, voice: near, sliderDB: 0), b = EffectSettings.maxStrength(fx, voice: far, sliderDB: 0)
            expect(a < 1 || fx.peakGain < 0.6); expect(b == 1); expect(a == EffectSettings.maxStrength(fx, voice: old, sliderDB: 0))
            expect(EffectSettings.maxStrength(fx, voice: near, sliderDB: 6) == 0)
        }
    }

    /// Speaker feeding the mic through a small room at the closest allowed setting: must die away, not build up.
    func loopStable() {
        for fx in VoiceEffect.allCases where fx != .none {
            let voice = VoiceSettings(boostDB: 30, gateDB: -90, loopDB: -43)
            let s = EffectSettings.maxStrength(fx, voice: voice, sliderDB: 0)
            let b = makeBridge(channels: 1, inRate: rate, outRate: rate, inBuf: 16, outBuf: 16, locked: true, margin: 0)
            defer { ar_bridge_destroy(b) }
            ar_bridge_set_voice(b, 1, Float(pow(10, 30.0 / 20)), Float(pow(10, -90.0 / 20)))
            ar_fx_set(ar_bridge_fx(b), Int32(fx.rawValue), Float(s), 0, 1)
            var room = [Float](repeating: 0, count: 8192), w = 0, tail: [Float] = []
            let g = Float(pow(10, -43.0 / 20)), paths: [(Int, Float)] = [(480, 0.8), (1130, 0.42), (1710, -0.33), (2900, 0.26)]
            var rng = SplitMix(seed: 12)
            for k in 0..<18000 {
                let t = 1000 + Double(k * 16) / rate
                let mic = (0..<16).map { i -> Float in
                    let n = w + i
                    let sing = n < 48000 ? v.sung(n, hz: 220, rmsDB: -42) : Float(rng.unit() * 1e-5)
                    return sing + g * paths.map { room[(n - $0.0) & 8191] * $0.1 }.reduce(0, +)
                }
                bridgeWrite(b, [mic], t)
                let y = bridgeRead(b, channels: 1, frames: 16, t)[0]
                for i in 0..<16 { room[(w + i) & 8191] = y[i] }
                w += 16
                if w > 240000 { tail += y }
            }
            expect(v.db(tail[...]) < -35 && ar_bridge_voice_backoff_db(b) == 0, "\(fx.title) keeps ringing: \(v.db(tail[...])) dB")
        }
    }

    /// Chords, bass and drums in several keys.
    func songKey() {
        let progressions: [(minor: Bool, chords: [(Int, Bool)])] = [(false, [(0, false), (7, false), (9, true), (5, false)]), (true, [(0, true), (8, false), (3, false), (10, false)])]
        var right = 0, slowest = 0.0
        for root in 0..<12 {
            let p = progressions[root % 2], f = SongKeyFinder(rate: rate)
            var rng = SplitMix(seed: UInt64(root)), at = 0.0
            for bar in 0..<12 where f.key == nil {
                let (deg, minor) = p.chords[bar % 4], base = 48 + root + deg
                let notes = [base - 12, base, base + (minor ? 3 : 4), base + 7, base + 12]
                f.feed((0..<Int(rate * 2)).map { i in
                    let t = Double(i) / rate
                    var s = 0.0
                    for m in notes { let hz = 440 * pow(2, Double(m - 69) / 12); for h in 1...5 { s += sin(2 * .pi * hz * Double(h) * t) / Double(h * h) } }
                    let beat = t.truncatingRemainder(dividingBy: 0.5)
                    return Float(0.05 * s + rng.unit() * 0.3 * exp(-beat * 40))
                })
                at = Double(bar + 1) * 2
            }
            let want = SongKeyFinder.Key(root: root, minor: p.minor)
            if f.key?.signature == want.signature { right += 1 } else { print("[measure] Key \(want.name) heard as \(f.key?.name ?? "nothing")") }
            slowest = max(slowest, at)
        }
        print("[measure] Song key right in \(right) of 12 made-up songs, within \(slowest) s")
        expect(right >= 11)
        // Noise is no key.
        let f = SongKeyFinder(rate: rate)
        var rng = SplitMix(seed: 5)
        f.feed((0..<Int(rate * 20)).map { _ in Float(rng.unit() * 0.1) })
        expect(f.key == nil, "noise heard as \(f.key?.name ?? "")")
    }

    func saved() throws {
        var r = Route(name: "Mic")
        r.effects = EffectSettings(effect: .harmony)
        r.effects!.strength = 0.3; r.effects!.root = 9; r.effects!.scale = .minor
        let back = try JSONDecoder().decode(Route.self, from: JSONEncoder().encode(r))
        expect(back == r)
        // Settings from before the effects existed.
        var o = try JSONSerialization.jsonObject(with: JSONEncoder().encode(r)) as! [String: Any]
        o["effects"] = nil
        let old = try JSONDecoder().decode(Route.self, from: JSONSerialization.data(withJSONObject: o))
        expect(old.effects == nil && old.effectSettings.effect == .studio && old.structuralKey == r.structuralKey)
    }
}
