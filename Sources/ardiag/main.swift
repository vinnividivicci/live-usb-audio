// Based on Audio Router Lite, Copyright (c) 2026 Rexcain, GPL-3.0-or-later.
// Modified for Live USB Audio, 2026-12-30 and 2026-12-31.
//
// ardiag — command line tools for Live USB Audio.
//
//   ardiag live [--in <mic>] [--out <tv>] [--channel 1] [--mode fastest|low|balanced|stable] [--seconds N] [--muted]
//   ardiag roundtrip [--in <mic>] [--out <tv>] [--channel 1] [--level 0.25]
//   ardiag voice [--ear "MacBook Pro Microphone"] [--boost 30] [--buffer N] [--muted] [--dump f32]   real mic → speaker delay, heard by a second mic
//   ardiag enginedelay --src "<loopback device 1>" --dst "<loopback device 2>" [--mode ...]
//   ardiag list
//   ardiag songkey [--seconds 30] [--dry]   key of the music playing on the Mac
//   ardiag e2e --src "<loopback device 1>" --dst "<loopback device 2>" [--seconds 30] [--mode low|balanced|stable]
//
// e2e: plays a two-tone test signal (L 997 Hz, R 1499 Hz) into the *output* of --src, routes the
// *input* of --src to the output of --dst through the RoutingEngine, and records the input of --dst.
// This needs virtual loopback devices or a physical loopback cable.
import AudioRouterKit
import CRouterCore
import CoreAudio
import AudioToolbox
import Foundation

func arg(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
    return a[i + 1]
}

func findDevice(_ name: String, _ devices: [AudioDeviceInfo]) -> AudioDeviceInfo? {
    devices.first { $0.name == name || $0.uid == name } ?? devices.first { $0.name.localizedCaseInsensitiveContains(name) }
}

func latencyMode(default d: LatencyMode) -> LatencyMode {
    switch arg("--mode") {
    case "fastest": return .fastest
    case "low": return .low
    case "balanced": return .balanced
    case "stable": return .stable
    default: return d
    }
}

/// --in/--out, or the USB mic and the TV.
func liveDevices() -> (mic: AudioDeviceInfo, tv: AudioDeviceInfo, channel: Int)? {
    let all = DeviceEnumerator.allDevices()
    let defaultUID = all.first { $0.id == DeviceEnumerator.defaultDevice(input: false) }?.uid
    let mic = arg("--in").map { findDevice($0, all.filter(\.hasInput)) } ?? KaraokeSetup.pickMic(all)
    let tv = arg("--out").map { findDevice($0, all.filter(\.hasOutput)) } ?? KaraokeSetup.pickTV(all, defaultOutputUID: defaultUID)
    guard let mic else { print("No USB microphone interface found (use --in <name>; see `ardiag list`)."); return nil }
    guard let tv else { print("No HDMI/DisplayPort audio output found (use --out <name>; see `ardiag list`)."); return nil }
    let ch = (Int(arg("--channel") ?? "1") ?? 1) - 1
    guard ch >= 0, ch < mic.inputChannels else { print("\(mic.name) has \(mic.inputChannels) input(s)."); return nil }
    return (mic, tv, ch)
}

/// Mic → TV without the app window. Runs until --seconds or Ctrl-C.
func live() -> Int32 {
    guard let d = liveDevices() else { return 2 }
    var settings = EngineSettings()
    settings.latencyMode = latencyMode(default: .fastest)
    var route = Route(name: "live", input: DeviceRef(d.mic), output: DeviceRef(d.tv),
                      crosspoints: KaraokeSetup.micCrosspoints(channel: d.channel, outputChannels: d.tv.outputChannels))
    route.muted = CommandLine.arguments.contains("--muted")  // full audio path, silent output: safe near speakers
    settings.bufferFramesOverride = arg("--buffer").flatMap(Int.init)
    let engine = RoutingEngine()
    let res = engine.start(routes: [route], settings: settings)
    guard let rt = res.runtimes[route.id] else { print("Could not start: \(res.routeErrors.values.first ?? "unknown error")"); return 1 }
    print("\(d.mic.name) input \(d.channel + 1) → \(d.tv.name), \(settings.latencyMode.rawValue), buffers \(rt.inBufferFrames)/\(rt.outBufferFrames) at \(Int(rt.inRate))/\(Int(rt.outRate)) Hz")
    let t0 = Date(), seconds = arg("--seconds").flatMap(Double.init) ?? .infinity
    var total: Int64 = 0
    while Date().timeIntervalSince(t0) < seconds {
        Thread.sleep(forTimeInterval: min(5, max(0.1, seconds - Date().timeIntervalSince(t0))))
        guard let s = engine.stats(for: route.id), let h = engine.health(for: route.id) else { continue }
        let router = s.targetFillFrames / rt.inRate
        total = s.underruns + s.overruns + h.inputGlitches + h.outputGlitches
        print(String(format: "%5.0f s  Mac delay %.2f ms (in %.2f + router %.2f + out %.2f)  underruns=%lld skipped in/out=%lld/%lld drift=%+.1f ppm peak=%.3f",
                     Date().timeIntervalSince(t0), (rt.inputDeviceLatency + router + rt.outputDeviceLatency) * 1e3, rt.inputDeviceLatency * 1e3,
                     router * 1e3, rt.outputDeviceLatency * 1e3, s.underruns, h.inputGlitches, h.outputGlitches, s.correctionPPM,
                     engine.takeInputPeaks(device: rt.inputDevice.id).max() ?? 0))
        fflush(stdout)
        if h.inputCallbacks == 0 { print("No audio from the microphone. Is microphone access allowed for this terminal?"); return 1 }
    }
    return total == 0 ? 0 : 1
}

/// Chirps on the TV, heard by the mic: everything outside the router.
func roundtrip() -> Int32 {
    guard let d = liveDevices() else { return 2 }
    let frames = latencyMode(default: .fastest).bufferFrames
    DeviceEnumerator.setBufferFrameSize(d.mic.id, frames)
    DeviceEnumerator.setBufferFrameSize(d.tv.id, frames)
    print("Playing 5 chirps on \(d.tv.name), listening on \(d.mic.name) input \(d.channel + 1)…")
    do {
        let r = try RoundTripProbe.run(input: d.mic, channel: d.channel, output: d.tv, amplitude: Double(arg("--level") ?? "") ?? 0.25)
        print(String(format: "Round trip outside the router: %.2f ms (heard %d/%d, spread %.2f ms)", r.seconds * 1e3, r.heard, r.shots, r.spread * 1e3))
        return 0
    } catch { print(error.localizedDescription); return 1 }
}

/// Plays a quiet tone, a stand-in for a voice when testing the setup on a virtual device: `tone --out NAME [--level 0.004] [--seconds 8]`.
func toneOut() -> Int32 {
    guard let out = findDevice(arg("--out") ?? "", DeviceEnumerator.allDevices().filter(\.hasOutput)) else { return 2 }
    let freqs = [Double](repeating: 440, count: out.outputChannels)
    guard let t = ar_tonegen_create(Int32(out.outputChannels), out.nominalSampleRate, freqs, Float(arg("--level") ?? "") ?? 0.004),
          let u = try? HALUnit.make(device: out, input: false, channels: out.outputChannels, callback: ar_tonegen_callback_ptr(), refCon: UnsafeMutableRawPointer(t)) else { return 1 }
    AudioOutputUnitStart(u)
    Thread.sleep(forTimeInterval: Double(arg("--seconds") ?? "") ?? 8)
    HALUnit.dispose(u)
    return 0
}

/// The app's automatic sound check for one output: `check --out NAME --in NAME,NAME`.
func soundCheck() -> Int32 {
    let all = DeviceEnumerator.allDevices()
    let mics = (arg("--in") ?? "").split(separator: ",").compactMap { findDevice(String($0), all.filter(\.hasInput)) }
    guard let out = findDevice(arg("--out") ?? "", all.filter(\.hasOutput)), !mics.isEmpty else { print("check --out NAME --in NAME[,NAME]"); return 2 }
    do {
        let r = try SoundCheck.run(output: out, mics: mics.map { .init(device: $0) }, onShot: {
            print("shot \($0.number): \($0.mic) \($0.delay.map { String(format: "%.2f ms", $0 * 1e3) } ?? "nothing")")
        })
        for m in mics {
            if let h = r.hearing(m.uid) {
                print(String(format: "%@ input %d: %.2f ms, heard %d, spread %.2f ms, speaker to mic %.1f dB", h.name, h.channel + 1, h.seconds * 1e3, h.heard, h.spread * 1e3, h.loopDB))
            } else { print("\(m.name): not heard") }
        }
        return 0
    } catch { print(error.localizedDescription); return 1 }
}

/// The delay a singer has, observed from outside: coded bursts on the TV → live mic → engine → TV again,
/// heard by a second mic. See CodedProbe. --muted is the control: it must find nothing.
func voice() -> Int32 {
    guard let d = liveDevices() else { return 2 }
    guard let ear = findDevice(arg("--ear") ?? "MacBook Pro Microphone", DeviceEnumerator.allDevices().filter(\.hasInput)), ear.id != d.mic.id else {
        print("Second microphone not found (--ear <name>)."); return 2
    }
    var settings = EngineSettings()
    settings.latencyMode = latencyMode(default: .fastest)
    settings.bufferFramesOverride = arg("--buffer").flatMap(Int.init)
    for id in [d.mic.id, d.tv.id, ear.id] { DeviceEnumerator.setBufferFrameSize(id, settings.bufferFrames) }
    let boost = min(Double(arg("--boost") ?? "") ?? 30, 40), gain = Float(pow(10, boost / 20))
    var route = Route(name: "voice", input: DeviceRef(d.mic), output: DeviceRef(d.tv),
                      crosspoints: KaraokeSetup.micCrosspoints(channel: d.channel, outputChannels: d.tv.outputChannels))
    route.muted = CommandLine.arguments.contains("--muted")
    let engine = RoutingEngine()
    defer { engine.stop() }
    let res = engine.start(routes: [route], settings: settings)
    guard let rt = res.runtimes[route.id] else { print(res.routeErrors.values.first ?? "engine did not start"); return 1 }
    do {
        let a = try CodedProbe.run(ear: ear, output: d.tv) { sign in
            for i in route.crosspoints.indices { route.crosspoints[i].gain = sign * gain }
            engine.applyLiveParameters(route)
        }
        let s = engine.stats(for: route.id)!, h = engine.health(for: route.id)!
        print(String(format: "codes read %d/%d, prominence %.1f, router %.2f ms, buffers %d, dropouts %lld, mic peak %.4f, muted by protection: %@", a.codesRead,
                     CodedProbe.signs.count, a.prominence, s.targetFillFrames / rt.inRate * 1e3, rt.outBufferFrames, s.underruns,
                     engine.takeInputPeaks(device: rt.inputDevice.id).max() ?? 0, h.protectionTripped ? "yes" : "no"))
        if let path = arg("--dump") { try a.response.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: URL(fileURLWithPath: path)) }
        guard let delay = a.delay else { print("No sound that went through the app was found" + (a.candidate.map { String(format: " (strongest peak %.2f ms, too weak to trust alone).", $0 * 1e3) } ?? ".")); return 1 }
        print(String(format: "Real mic → speaker delay: %.2f ms", delay * 1e3))
        return 0
    } catch { print(error.localizedDescription); return 1 }
}


/// Real delay of the engine through Core Audio: chirp into --src, routed to --dst, recorded from --dst,
/// minus the same path without the engine on each device.
func engineDelay() -> Int32 {
    let all = DeviceEnumerator.allDevices()
    guard let src = arg("--src").flatMap({ findDevice($0, all) }), let dst = arg("--dst").flatMap({ findDevice($0, all) }),
          src.hasInput, src.hasOutput, dst.hasInput, dst.hasOutput else { print("usage: ardiag enginedelay --src <loopback> --dst <loopback> [--mode M]"); return 2 }
    var settings = EngineSettings()
    settings.latencyMode = latencyMode(default: .fastest)
    let route = Route(name: "delay", input: DeviceRef(src), output: DeviceRef(dst), crosspoints: [Crosspoint(input: 0, output: 0)])
    let engine = RoutingEngine()
    guard let rt = engine.start(routes: [route], settings: settings).runtimes[route.id] else { print("engine did not start"); return 1 }
    defer { engine.stop() }
    do {
        let through = try RoundTripProbe.run(input: dst, channel: 0, output: src, shots: 9)
        let s = engine.stats(for: route.id)!, h = engine.health(for: route.id)!
        engine.stop()
        let a = try RoundTripProbe.run(input: src, channel: 0, output: src, shots: 9)
        let b = try RoundTripProbe.run(input: dst, channel: 0, output: dst, shots: 9)
        print(String(format: "%@: with engine %.2f ms (spread %.2f), device paths %.2f + %.2f ms → router adds %.2f ms (displayed %.2f ms); underruns=%lld skipped=%lld/%lld",
                     settings.latencyMode.rawValue, through.seconds * 1e3, through.spread * 1e3, a.seconds * 1e3, b.seconds * 1e3,
                     (through.seconds - a.seconds - b.seconds) * 1e3, s.targetFillFrames / rt.inRate * 1e3, s.underruns, h.inputGlitches, h.outputGlitches))
        return 0
    } catch { print(error.localizedDescription); return 1 }
}

func list() {
    for d in DeviceEnumerator.allDevices() {
        print("\(d.name)  [\(d.transport.rawValue)]  uid=\(d.uid)")
        print("    in=\(d.inputChannels) out=\(d.outputChannels) rate=\(Int(d.nominalSampleRate)) rates=\(d.availableSampleRates.map { Int($0) }) buffer=\(d.bufferFrameSize) range=\(d.bufferFrameSizeRange.map { "\($0.lowerBound)-\($0.upperBound)" } ?? "?")")
        print("    clockDomain=\(d.clockDomain) latency in/out=\(d.inputLatencyFrames)/\(d.outputLatencyFrames) safety=\(d.inputSafetyOffset)/\(d.outputSafetyOffset) alive=\(d.isAlive) running=\(d.isRunningSomewhere) hog=\(d.hogModePID) virtualSink=\(d.isVirtualSink)")
    }
}

func e2e(externalRouter: Bool = false) -> Int32 {
    let devices = DeviceEnumerator.allDevices()
    guard let srcName = arg("--src"), let dstName = arg("--dst"),
          let src = findDevice(srcName, devices), let dst = findDevice(dstName, devices) else {
        print("usage: ardiag e2e --src <loopback device> --dst <loopback device> [--seconds N] [--mode low|balanced|stable]")
        return 2
    }
    let seconds = Double(arg("--seconds") ?? "20") ?? 20
    let mode = latencyMode(default: .balanced)
    guard src.hasInput, src.hasOutput, dst.hasInput, dst.hasOutput, src.outputChannels >= 2, dst.inputChannels >= 2 else {
        print("Both devices must be loopback-capable (have inputs and outputs, ≥ 2 channels)."); return 2
    }
    print("Source: \(src.name) @ \(Int(src.nominalSampleRate)) Hz   Destination: \(dst.name) @ \(Int(dst.nominalSampleRate)) Hz   mode=\(mode.rawValue)")

    // 1. Tone generator into the source device's output.
    var freqs = [Double](repeating: 0, count: src.outputChannels)
    freqs[0] = 997; freqs[1] = 1499
    let tone = ar_tonegen_create(Int32(src.outputChannels), src.nominalSampleRate, freqs, 0.5)!
    let toneUnit: AudioUnit
    do {
        toneUnit = try HALUnit.make(device: src, input: false, channels: src.outputChannels,
                                    callback: ar_tonegen_callback_ptr(), refCon: UnsafeMutableRawPointer(tone))
    } catch { print("tone unit: \(error)"); return 1 }

    // 2. Router: src input 1/2 -> dst output 1/2.
    var settings = EngineSettings()
    settings.latencyMode = mode
    let route = Route(name: "e2e", input: DeviceRef(src), output: DeviceRef(dst),
                      crosspoints: [Crosspoint(input: 0, output: 0), Crosspoint(input: 1, output: 1)])
    let engine = RoutingEngine()

    // 3. Capture from the destination device's input.
    let capFrames = Int64((seconds + 2) * dst.nominalSampleRate)
    let cap = ar_capture_create(Int32(dst.inputChannels), 2, Int32(RoutingEngine.maxFrames), capFrames)!
    let capUnit: AudioUnit
    do {
        capUnit = try HALUnit.make(device: dst, input: true, channels: dst.inputChannels,
                                   callback: ar_capture_callback_ptr(), refCon: UnsafeMutableRawPointer(cap))
        ar_capture_set_unit(cap, capUnit)
    } catch { print("capture unit: \(error)"); return 1 }

    AudioOutputUnitStart(toneUnit)
    var inRate = src.nominalSampleRate
    if externalRouter {
        print("Probe mode: routing must be done by the app (\(src.name) In 1/2 → \(dst.name) Out 1/2).")
    } else {
        let res = engine.start(routes: [route], settings: settings)
        for (_, e) in res.routeErrors { print("route error: \(e)") }
        guard let rt = res.runtimes[route.id] else { print("engine did not start"); return 1 }
        inRate = rt.inRate
        print(String(format: "Route: %.0f → %.0f Hz, buffers in/out %d/%d, locked=%@, resampling=%@",
                     rt.inRate, rt.outRate, rt.inBufferFrames, rt.outBufferFrames, rt.lockedClocks ? "yes" : "no", rt.needsResampling ? "yes" : "no"))
    }
    AudioOutputUnitStart(capUnit)

    Thread.sleep(forTimeInterval: 1.5)
    ar_capture_arm(cap, 1)
    let t0 = Date()
    var lastPrint = 0.0
    while Date().timeIntervalSince(t0) < seconds {
        Thread.sleep(forTimeInterval: 0.25)
        let el = Date().timeIntervalSince(t0)
        if !externalRouter, el - lastPrint >= (arg("--trace") != nil ? 1 : 5), let s = engine.stats(for: route.id) {
            lastPrint = el
            print(String(format: "  t=%4.0fs fill=%.1f/%.1f frames corr=%+.2f ppm under=%lld over=%lld resync=%lld",
                         el, s.fillFrames, s.targetFillFrames, s.correctionPPM, s.underruns, s.overruns, s.resyncs))
        }
    }
    ar_capture_arm(cap, 0)
    let stats = engine.stats(for: route.id) ?? ARBridgeStats()
    let health = engine.health(for: route.id)
    engine.stop()
    HALUnit.dispose(capUnit)
    HALUnit.dispose(toneUnit)

    let n = Int(ar_capture_frames(cap))
    let rate = dst.nominalSampleRate
    let L = Array(UnsafeBufferPointer(start: ar_capture_channel(cap, 0), count: n))
    let R = Array(UnsafeBufferPointer(start: ar_capture_channel(cap, 1), count: n))
    ar_capture_destroy(cap)
    ar_tonegen_destroy(tone)

    print("\nCaptured \(n) frames (\(String(format: "%.1f", Double(n) / rate)) s) at \(Int(rate)) Hz")
    if let health {
        print("IO callbacks: input=\(health.inputCallbacks) output=\(health.outputCallbacks) errors in/out=\(health.inputErrors)/\(health.outputErrors) lastInputError=\(osStatusString(health.lastInputError))")
        print(String(format: "Bridge: underruns=%lld overruns=%lld resyncs=%lld final corr=%+.3f ppm target=%.0f frames (%.2f ms) halfTaps=%d bypass=%d",
                     stats.underruns, stats.overruns, stats.resyncs, stats.correctionPPM, stats.targetFillFrames,
                     stats.targetFillFrames / inRate * 1000, stats.halfTaps, stats.bypass))
    }
    let peak = max(L.map(abs).max() ?? 0, R.map(abs).max() ?? 0)
    if n < Int(rate) || peak < 1e-4 {
        print("FAIL: no signal captured (peak \(peak)). Is microphone access granted to this terminal app? Is another app using the devices?")
        return 1
    }
    let win = Int(rate * 0.1)
    let lRep = SignalAnalysis.windowed(L, start: 0, end: n, window: win, stride: win, sampleRate: rate, guessHz: 997, badThresholdDB: -80)
    let rRep = SignalAnalysis.windowed(R, start: 0, end: n, window: win, stride: win, sampleRate: rate, guessHz: 1499, badThresholdDB: -80)
    // Swap / crosstalk check: 1499 Hz on L, 997 Hz on R must be absent.
    // Remove the wanted tone first, otherwise its spectral leakage dominates the measurement.
    func residualAfter(_ x: [Float], hz: Double) -> [Float] {
        let cnt = min(x.count, Int(rate))
        let f = SignalAnalysis.fitSine(x, start: 0, count: cnt, sampleRate: rate, guessHz: hz, searchPPM: 50)
        return SignalAnalysis.subtractFit(x, start: 0, count: cnt, fit: f, sampleRate: rate)
    }
    let lRes = residualAfter(L, hz: 997), rRes = residualAfter(R, hz: 1499)
    let crossL = SignalAnalysis.fitSine(lRes, start: 0, count: lRes.count, sampleRate: rate, guessHz: 1499, searchPPM: 50)
    let crossR = SignalAnalysis.fitSine(rRes, start: 0, count: rRes.count, sampleRate: rate, guessHz: 997, searchPPM: 50)
    print("L (997 Hz):  \(lRep)")
    print("R (1499 Hz): \(rRep)")
    if !lRep.badPositions.isEmpty { print("  L bad windows at s:", lRep.badPositions.map { String(format: "%.1f", Double($0) / rate) }) }
    for pos in lRep.badPositions.prefix(6) {
        let f = SignalAnalysis.fitSine(L, start: pos, count: win, sampleRate: rate, guessHz: 997)
        let res = SignalAnalysis.subtractFit(L, start: pos, count: win, fit: f, sampleRate: rate)
        let mags = res.map { abs($0) }
        let iMax = mags.indices.max { mags[$0] < mags[$1] }!
        let sorted = mags.sorted()
        print(String(format: "  window %.2fs: THD+N %.1f dB, residual peak %.2e at +%d (%.4fs), median |res| %.2e, peak/RMS %.1f",
                     Double(pos) / rate, f.thdnDB, mags[iMax], iMax, Double(pos + iMax) / rate, sorted[sorted.count / 2], Double(mags[iMax]) / f.residualRMS))
    }
    if let path = arg("--dump") {
        let d = L.withUnsafeBufferPointer { Data(buffer: $0) }
        try? d.write(to: URL(fileURLWithPath: path))
        print("  dumped L channel (Float32 raw) to \(path)")
    }
    print(String(format: "Crosstalk / swap: 1499 Hz on L %.1f dBFS, 997 Hz on R %.1f dBFS", crossL.amplitudeDB, crossR.amplitudeDB))
    let pass = stats.underruns == 0 && stats.overruns == 0 && lRep.badWindows == 0 && rRep.badWindows == 0
        && abs(lRep.maxAmplitudeDB - (-6.0206)) < 0.05 && abs(rRep.maxAmplitudeDB - (-6.0206)) < 0.05
        && crossL.amplitudeDB < -90 && crossR.amplitudeDB < -90
    print(pass ? "\nRESULT: PASS" : "\nRESULT: FAIL")
    return pass ? 0 : 1
}

/// Simulates hot-plug: publishes an aggregate device (UID "ARLHotplugTest") wrapping --dev, removes it, re-creates it.
func hotplug() -> Int32 {
    let devices = DeviceEnumerator.allDevices()
    guard let name = arg("--dev"), let sub = findDevice(name, devices) else { print("usage: ardiag hotplug --dev <device> [--up 8] [--down 6] [--cycles 1]"); return 2 }
    let up = Double(arg("--up") ?? "8") ?? 8, down = Double(arg("--down") ?? "6") ?? 6
    let cycles = Int(arg("--cycles") ?? "1") ?? 1
    func create() -> AudioObjectID? {
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "ARL Hotplug Test",
            kAudioAggregateDeviceUIDKey: "ARLHotplugTest",
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: sub.uid]],
            kAudioAggregateDeviceMainSubDeviceKey: sub.uid,
        ]
        var id = AudioObjectID(0)
        let st = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &id)
        if st != noErr { print("create failed \(osStatusString(st))"); return nil }
        return id
    }
    guard var id = create() else { return 1 }
    print("[\(Date())] created ARL Hotplug Test (id \(id)) wrapping \(sub.name)")
    Thread.sleep(forTimeInterval: up)
    for c in 0..<cycles {
        AudioHardwareDestroyAggregateDevice(id)
        print("[\(Date())] REMOVED (cycle \(c + 1))")
        Thread.sleep(forTimeInterval: down)
        guard let n = create() else { return 1 }
        id = n
        print("[\(Date())] RE-ADDED (id \(id))")
        Thread.sleep(forTimeInterval: up)
    }
    AudioHardwareDestroyAggregateDevice(id)
    print("[\(Date())] removed, done")
    return 0
}

/// Records an input device for N seconds and prints peak / RMS per channel (dBFS). Shows what a source really delivers.
func level() -> Int32 {
    let devices = DeviceEnumerator.allDevices()
    guard let name = arg("--dev"), let d = devices.first(where: { ($0.name == name || $0.uid == name) && $0.hasInput })
            ?? devices.first(where: { $0.hasInput && $0.name.localizedCaseInsensitiveContains(name) }) else {
        print("usage: ardiag level --dev <input device> [--seconds 10]"); return 2
    }
    let seconds = Double(arg("--seconds") ?? "10") ?? 10
    let chans = d.inputChannels
    let cap = ar_capture_create(Int32(chans), Int32(chans), Int32(RoutingEngine.maxFrames), Int64((seconds + 1) * d.nominalSampleRate))!
    let unit: AudioUnit
    do {
        unit = try HALUnit.make(device: d, input: true, channels: chans, callback: ar_capture_callback_ptr(), refCon: UnsafeMutableRawPointer(cap))
        ar_capture_set_unit(cap, unit)
    } catch { print("capture unit: \(error)"); return 1 }
    print("Recording \(d.name) (\(chans) ch @ \(Int(d.nominalSampleRate)) Hz) for \(Int(seconds)) s — play something now…")
    AudioOutputUnitStart(unit)
    Thread.sleep(forTimeInterval: 0.3)
    ar_capture_arm(cap, 1)
    Thread.sleep(forTimeInterval: seconds)
    ar_capture_arm(cap, 0)
    HALUnit.dispose(unit)
    let n = Int(ar_capture_frames(cap))
    func db(_ x: Double) -> String { x > 0 ? String(format: "%6.1f dBFS", 20 * log10(x)) : "  -inf dBFS" }
    for c in 0..<chans {
        let x = UnsafeBufferPointer(start: ar_capture_channel(cap, Int32(c)), count: n)
        var peak = 0.0, sum = 0.0, loudest = 0.0
        let win = max(1, Int(d.nominalSampleRate * 0.4))
        var wsum = 0.0, wcount = 0
        for v in x {
            let a = Double(v); peak = max(peak, abs(a)); sum += a * a; wsum += a * a; wcount += 1
            if wcount == win { loudest = max(loudest, (wsum / Double(win)).squareRoot()); wsum = 0; wcount = 0 }
        }
        print("  In \(c + 1): peak \(db(peak))   RMS \(db(n > 0 ? (sum / Double(n)).squareRoot() : 0))   loudest 0.4 s RMS \(db(loudest))")
    }
    ar_capture_destroy(cap)
    return n > 0 ? 0 : 1
}

switch CommandLine.arguments.dropFirst().first {
case "list": list()
case "live": exit(live())
case "check": exit(soundCheck())
case "tone": exit(toneOut())
case "roundtrip": exit(roundtrip())
case "voice": exit(voice())
case "enginedelay": exit(engineDelay())
case "e2e": exit(e2e())
case "probe": exit(e2e(externalRouter: true))
case "hotplug": exit(hotplug())
case "level": exit(level())
case "songkey":
    // --dry: only checks that macOS accepts the listener, without listening.
    do {
        let l = try SongListener()
        let visible = DeviceEnumerator.allDevices().contains { $0.name.contains("song key") }
        print("listener created, \(visible ? "WRONGLY shown" : "not shown") in the device list")
        if !CommandLine.arguments.contains("--dry") {
            try l.start { u in
                switch u {
                case .key(let k): print("key: \(k.name)")
                case .hearing: print("hearing music")
                case .silent: print("no sound (nothing playing, or not allowed)")
                }
            }
            Thread.sleep(forTimeInterval: Double(arg("--seconds") ?? "30") ?? 30)
        }
        l.stop()
    } catch { print("failed: \(error.localizedDescription)"); exit(1) }
case "setrate":
    guard let n = arg("--dev"), let d = findDevice(n, DeviceEnumerator.allDevices()), let r = Double(arg("--rate") ?? "") else {
        print("usage: ardiag setrate --dev <device> --rate <Hz>"); exit(2)
    }
    print(DeviceEnumerator.setSampleRate(d.id, r) ? "\(d.name): now \(Int(r)) Hz" : "\(d.name): could not set \(Int(r)) Hz")
default:
    print("usage: ardiag live | ardiag roundtrip | ardiag enginedelay --src <device> --dst <device> | ardiag list | ardiag level --dev <input> | ardiag e2e|probe --src <device> --dst <device> [--seconds N] [--mode low|balanced|stable]")
}
