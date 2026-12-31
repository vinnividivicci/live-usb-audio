// Based on Audio Router Lite, Copyright (c) 2026 Rexcain, GPL-3.0-or-later.
// Modified for Live USB Audio, 2026-12-30 and 2026-12-31.
import AppKit
import AudioRouterKit
import AVFoundation
import CoreAudio
import CRouterCore
import Foundation
import Observation

enum EngineState: Equatable {
    case stopped
    case starting
    case running
    case recovering(String)
    case error(String)

    var title: String {
        switch self {
        case .stopped: return "Stopped"
        case .starting: return "Starting…"
        case .running: return "Running"
        case .recovering: return "Recovering"
        case .error: return "Error"
        }
    }

    var detail: String? {
        switch self {
        case .recovering(let s), .error(let s): return s
        default: return nil
        }
    }
}

struct RouteStatus {
    enum Kind: Equatable { case idle, running, waiting(String), error(String) }
    var kind: Kind = .idle
    var warnings: [String] = []
    var stats: ARBridgeStats?
    var health: RoutingEngine.IOHealth?
}

/// Per-route numbers that only exist while running.
struct RouteRuntimeSummary {
    var inRate: Double
    var outRate: Double
    var inBuffer: Int
    var outBuffer: Int
    var locked: Bool
    var resampling: Bool
    var inputDeviceLatency: Double
    var outputDeviceLatency: Double
    var inputDeviceID: AudioObjectID
    var outputDeviceID: AudioObjectID
}

enum SetupStep: Equatable {
    case none, intro, checking(String), starting, quiet(Double), singing(Double), done(Double)
    case failed(String, canContinue: Bool)
}

/// One thing the automatic setup learned.
struct Finding: Identifiable, Equatable {
    var id: String { title }
    var icon: String
    var title: String
    var value: String
    var good = true
}

enum SongStatus: Equatable { case off, listening, found(String), silent, failed(String) }

enum DoctorStep: Equatable { case ask, ready, measuring, failed(String) }

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func cancel() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

struct LogEntry: Identifiable {
    enum Level { case info, warning, error }
    let id = UUID()
    let date = Date()
    let level: Level
    let message: String
}

/// Display meters (linear peak with decay); separate object so only meter views redraw at 30 Hz.
@Observable
final class MeterStore {
    var input: [AudioObjectID: [Float]] = [:]
    var output: [AudioObjectID: [Float]] = [:]
    var inputClip: [AudioObjectID: [Bool]] = [:]
    var outputClip: [AudioObjectID: [Bool]] = [:]

    func level(input: Bool, device: AudioObjectID?, channel: Int) -> Float {
        guard let device, let arr = (input ? self.input : output)[device], channel < arr.count else { return 0 }
        return arr[channel]
    }

    func clipped(input: Bool, device: AudioObjectID?, channel: Int) -> Bool {
        guard let device, let arr = (input ? inputClip : outputClip)[device], channel < arr.count else { return false }
        return arr[channel]
    }
}

@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    var devices: [AudioDeviceInfo] = []
    var routes: [Route] = [] { didSet { routesDidChange(from: oldValue) } }
    var settings = EngineSettings() { didSet { settingsDidChange(from: oldValue) } }
    var presets: [Preset] = [] { didSet { scheduleSave() } }
    var autoStart = false { didSet { scheduleSave() } }
    private(set) var state: EngineState = .stopped {
        didSet {
            if state != oldValue && SnapshotRunner.outputDir != nil {
                print("[state] \(state.title)\(state.detail.map { ": " + $0 } ?? "")"); fflush(stdout)
            }
        }
    }
    private(set) var routeStatus: [UUID: RouteStatus] = [:]
    private(set) var runtime: [UUID: RouteRuntimeSummary] = [:]
    private(set) var log: [LogEntry] = []
    private(set) var protectionTripped = false
    private(set) var defaultOutputUID: String?
    private(set) var findings: [Finding] = []
    /// The latest measured delay of the current setup.
    private(set) var lastDelay: DelayRun?
    /// An output that answered clearly sooner than the TV.
    private(set) var fasterOutput: (uid: String, name: String, saves: Double)?
    private(set) var doctor: DelayDoctor?
    private(set) var doctorStep: DoctorStep = .ask
    let disc = SoundDisc()
    private(set) var setup: SetupStep = .none {
        didSet {
            guard SnapshotRunner.outputDir != nil else { return }
            func name(_ s: SetupStep) -> String { String("\(s)".prefix { $0 != "(" }) }
            if name(setup) != name(oldValue) { print("[setup] \(setup)"); fflush(stdout) }
        }
    }
    /// dB the squeal control has taken off the voice.
    private(set) var voiceBackoff = 0.0
    private(set) var songStatus = SongStatus.off
    /// Seconds the current effect adds to the voice.
    private(set) var effectDelay = 0.0
    /// The note being sung, while a pitch effect runs.
    private(set) var sungNote: String?
    let meters = MeterStore()

    @ObservationIgnored private let engine = RoutingEngine()
    @ObservationIgnored private var watcher: DeviceWatcher?
    @ObservationIgnored private var meterTimer: Timer?
    @ObservationIgnored private var statusTimer: Timer?
    @ObservationIgnored private var retryTimer: Timer?
    @ObservationIgnored private(set) var wantRunning = false
    @ObservationIgnored private var runningSignature = ""
    @ObservationIgnored private var startedAt = Date()
    @ObservationIgnored private var lastRestart = Date.distantPast
    @ObservationIgnored private var saveWork: DispatchWorkItem?
    @ObservationIgnored private var lastUnderruns: [UUID: (count: Int64, at: Date)] = [:]
    @ObservationIgnored private var loading = true
    @ObservationIgnored private var setupDone = false
    @ObservationIgnored private var song: SongListener?
    @ObservationIgnored private var loopDB: Double?
    @ObservationIgnored private var setupSession: VoiceSetupSession?
    @ObservationIgnored private var setupBefore: Route?
    @ObservationIgnored private var setupPeaks: [Float] = []
    @ObservationIgnored private var boostLimit = VoiceSetup.maxBoostDB
    @ObservationIgnored private var checkCancel: CancelFlag?
    @ObservationIgnored private var resumeAfterCheck = false
    @ObservationIgnored private var routerDelay = 0.0015
    @ObservationIgnored private var scopePos: Int64 = 0
    @ObservationIgnored private var setupTickAt = Date()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init() {
        let saved = Persistence.load()
        routes = saved.routes
        settings = saved.settings
        presets = saved.presets
        autoStart = saved.autoStart
        setupDone = saved.setupDone ?? false
        devices = DeviceEnumerator.allDevices()
        loading = false
        watcher = DeviceWatcher { [weak self] in
            MainActor.assumeIsolated { self?.devicesChanged() }
        }
        let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.meterTick() }
        }
        RunLoop.main.add(t, forMode: .common)
        meterTimer = t
        let s = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.statusTick() }
        }
        RunLoop.main.add(s, forMode: .common)
        statusTimer = s

        let nc = NSWorkspace.shared.notificationCenter
        observers.append(nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.willSleep() }
        })
        observers.append(nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didWake() }
        })
        updateDefaultOutput()
        if routes.isEmpty { addKaraokeRoute() } else { autoPickKaraokeDevices() }
        addLog(.info, "Found \(devices.count) audio devices.")
        if !setupDone { setup = .intro } else if autoStart { start() }
    }

    // MARK: - Devices

    var inputDevices: [AudioDeviceInfo] { devices.filter(\.hasInput) }
    var outputDevices: [AudioDeviceInfo] { devices.filter(\.hasOutput) }

    func device(for ref: DeviceRef?, input: Bool) -> AudioDeviceInfo? {
        ref?.resolve(in: devices, needInput: input)
    }

    func refreshDevices() {
        devices = DeviceEnumerator.allDevices()
        updateDefaultOutput()
    }

    private func updateDefaultOutput() {
        let id = DeviceEnumerator.defaultDevice(input: false)
        defaultOutputUID = devices.first { $0.id == id }?.uid
    }

    private func devicesChanged() {
        let old = devices
        refreshDevices()
        let before = Set(old.map(\.uid)), after = Set(devices.map(\.uid))
        for d in devices where !before.contains(d.uid) { addLog(.info, "Device connected: \(d.name)") }
        for d in old where !after.contains(d.uid) { addLog(.warning, "Device disconnected: \(d.name)") }
        for d in devices {
            if let o = old.first(where: { $0.uid == d.uid }), o.nominalSampleRate != d.nominalSampleRate {
                addLog(.info, "\(d.name) sample rate changed: \(Int(o.nominalSampleRate)) → \(Int(d.nominalSampleRate)) Hz")
            }
        }
        autoPickKaraokeDevices()
        reconcile(reason: "device change")
    }

    // MARK: - Karaoke (the first route)

    /// Both devices are attached right now.
    var karaokeReady: Bool {
        guard let r = routes.first else { return false }
        return device(for: r.input, input: true) != nil && device(for: r.output, input: false) != nil
    }

    func addKaraokeRoute() {
        routes.insert(Route(name: "Microphone"), at: 0)
        autoPickKaraokeDevices()
    }

    /// Fills in whatever has not been chosen yet; never overrides a choice.
    private func autoPickKaraokeDevices() {
        guard let r = routes.first else { return }
        if r.input == nil, let mic = KaraokeSetup.pickMic(devices) { setKaraokeMic(uid: mic.uid) }
        if r.output == nil, let tv = KaraokeSetup.pickTV(devices, defaultOutputUID: defaultOutputUID) { setKaraokeTV(uid: tv.uid) }
    }

    func setKaraokeMic(uid: String) {
        guard let d = inputDevices.first(where: { $0.uid == uid }), !routes.isEmpty else { return }
        routes[0].input = DeviceRef(d)
        mapKaraoke(channel: 0)
    }

    func setKaraokeTV(uid: String) {
        guard let d = outputDevices.first(where: { $0.uid == uid }), !routes.isEmpty else { return }
        routes[0].output = DeviceRef(d)
        mapKaraoke(channel: routes[0].inputChannelsUsed.first ?? 0)
    }

    func setKaraokeChannel(_ channel: Int) { mapKaraoke(channel: channel) }
    func setKaraokeGain(_ db: Double) { if !routes.isEmpty { routes[0].gainDB = db } }
    func setKaraokeMuted(_ muted: Bool) { if !routes.isEmpty { routes[0].muted = muted } }

    func setEffect(_ change: (inout EffectSettings) -> Void) {
        guard !routes.isEmpty else { return }
        var e = routes[0].effectSettings
        change(&e)
        routes[0].effects = e
        updateSongListener()
    }

    /// Listens to the music only while an effect needs its key.
    private func updateSongListener() {
        let e = routes.first?.effectSettings
        let want = e.map { $0.findKey && $0.effect.usesKey } == true && state == .running && routes.first?.voice != nil && setupBefore == nil
        if want, song == nil, songStatus == .off {
            songStatus = .listening
            do {
                let l = try SongListener()
                song = l
                try l.start { [weak self, weak l] u in
                    DispatchQueue.main.async { MainActor.assumeIsolated { if let self, let l, self.song === l { self.songHeard(u) } } }
                }
            } catch {
                song?.stop()
                song = nil
                songStatus = .failed(error.localizedDescription)
                addLog(.warning, "Song key: \(error.localizedDescription)")
            }
        } else if !want, song != nil || songStatus != .off {
            song?.stop()
            song = nil
            songStatus = .off
        }
    }

    private func songHeard(_ u: SongListener.Update) {
        switch u {
        case .key(let k):
            songStatus = .found(k.name)
            routes[0].effects?.root = k.root
            routes[0].effects?.scale = k.minor ? .minor : .major
            addLog(.info, "The song is in \(k.name).")
        case .hearing: if songStatus == .silent { songStatus = .listening }
        case .silent: if songStatus == .listening { songStatus = .silent }
        }
    }

    private func mapKaraoke(channel: Int) {
        guard !routes.isEmpty else { return }
        let outputs = device(for: routes[0].output, input: false)?.outputChannels ?? 2
        routes[0].crosspoints = KaraokeSetup.micCrosspoints(channel: channel, outputChannels: outputs)
    }

    // MARK: - Automatic setup

    /// Everything by itself: test sounds on every output while every mic listens, then a pause and some singing.
    func startSetup() {
        guard karaokeReady, setupBefore == nil, checkCancel == nil else { return }
        findings = []
        fasterOutput = nil
        boostLimit = VoiceSetup.maxBoostDB
        loopDB = nil
        setup = .starting
        withMicrophone { granted in
            guard self.setup == .starting else { return }
            if granted { self.runSoundCheck() } else { self.setup = .failed("macOS blocks the microphone. Allow Live USB Audio in System Settings → Privacy & Security → Microphone.", canContinue: false) }
        }
    }

    private func withMicrophone(_ done: @escaping @MainActor (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: done(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { MainActor.assumeIsolated { done(ok) } } }
        default: failPermission(); done(false)
        }
    }

    private var builtInMic: AudioDeviceInfo? { inputDevices.first { $0.transport == .builtIn } }

    /// The interface's own output, for a cable that bypasses the TV.
    var cableOutput: AudioDeviceInfo? {
        let tv = routes.first?.output?.uid
        return outputDevices.first { $0.transport == .usb && $0.uid != tv }
    }

    /// The singer's mic first, then the Mac's own.
    private func checkMics() -> [SoundCheck.Mic] {
        let mic = device(for: routes.first?.input, input: true)
        return ([mic] + [builtInMic]).compactMap { $0 }.reduce(into: []) { a, d in
            if !a.contains(where: { $0.device.uid == d.uid }) { a.append(.init(device: d)) }
        }
    }

    /// Plays sweeps on each output with routing stopped. `each` runs before every output, `done` once at the end.
    private func check(_ outputs: [AudioDeviceInfo], each: @escaping @MainActor (AudioDeviceInfo) -> Void,
                       done: @escaping @MainActor ([Result<SoundCheck.Result, Error>]) -> Void) {
        let mics = checkMics(), cancel = CancelFlag(), disc = disc, tv = routes.first?.output?.uid
        checkCancel = cancel
        resumeAfterCheck = wantRunning
        if wantRunning { stop() }
        // Same buffers as live, so the numbers match what a singer gets.
        for id in mics.map(\.device.id) + outputs.map(\.id) { DeviceEnumerator.setBufferFrameSize(id, settings.bufferFrames) }
        Task.detached {
            var results: [Result<SoundCheck.Result, Error>] = []
            for o in outputs where !cancel.isSet {
                await each(o)
                // Only the TV may get loud; other outputs may lead to headphones.
                let isTV = o.uid == tv
                results.append(Result {
                    try SoundCheck.run(output: o, mics: mics, shots: isTV ? 4 : 3, levels: isTV ? [0.1, 0.25, 0.5] : [0.05, 0.15],
                                       isCancelled: { cancel.isSet }) { shot in
                        let frame = EchoFrame(shot)
                        DispatchQueue.main.async { MainActor.assumeIsolated { if !cancel.isSet { disc.show(frame) } } }
                    }
                })
            }
            let all = results
            await MainActor.run {
                if self.checkCancel === cancel { self.checkCancel = nil }
                if !cancel.isSet { done(all) }
            }
        }
    }

    private func delayRun(_ test: DelayTest, _ r: SoundCheck.Result) -> DelayRun {
        let mic = device(for: routes.first?.input, input: true)
        let ear = builtInMic.flatMap { $0.uid == mic?.uid ? nil : $0 }
        return DelayRun(test: test, mic: r.hearing(mic?.uid)?.seconds, ear: r.hearing(ear?.uid)?.seconds,
                        micInput: mic?.inputLatency ?? 0, earInput: ear?.inputLatency ?? 0, output: r.output.outputLatency, router: routerDelay)
    }

    private func runSoundCheck() {
        guard let tv = device(for: routes.first?.output, input: false) else { setup = .intro; return }
        if !SnapshotRunner.isolated { playMacSoundOnTV() }
        let others = SnapshotRunner.isolated ? [] : outputDevices.filter { $0.uid != tv.uid && [.usb, .builtIn, .hdmi, .displayPort, .thunderbolt].contains($0.transport) }
        check([tv] + others.prefix(3), each: { self.setup = .checking($0.name) }, done: { self.finishSoundCheck(tv, $0) })
    }

    private func finishSoundCheck(_ tv: AudioDeviceInfo, _ results: [Result<SoundCheck.Result, Error>]) {
        let heard = results.compactMap { try? $0.get() }
        let micUID = routes.first?.input?.uid
        guard let main = heard.first(where: { $0.output.uid == tv.uid }) else {
            var why = "The sound check could not run."
            if case .failure(let e)? = results.first { why = e.localizedDescription }
            setup = .failed(why, canContinue: true)
            return
        }
        let base = delayRun(.baseline, main)
        lastDelay = base.total == nil ? nil : base
        guard let total = base.total else {
            findings.append(.init(icon: "tv", title: tv.name, value: "not heard", good: false))
            addLog(.warning, "Sound check: no microphone heard \(tv.name).")
            setup = .failed("No microphone heard the TV. Turn its volume up and check its Sound Output setting: it may still send sound to a sound bar that is off.", canContinue: true)
            return
        }
        findings.append(.init(icon: "tv", title: tv.name, value: String(format: base.estimated ? "about %.0f ms" : "%.0f ms", total * 1000), good: total < 0.05))
        for r in heard where r.output.uid != tv.uid {
            let run = delayRun(.cable, r)
            guard let t = run.total else { continue }
            let saves = DelayRun.saved(from: base, to: run) ?? 0
            findings.append(.init(icon: r.output.transport == .builtIn ? "laptopcomputer" : "hifispeaker", title: r.output.name, value: String(format: "%.0f ms", t * 1000)))
            if r.output.transport != .builtIn, saves > 0.01, saves > fasterOutput?.saves ?? 0 { fasterOutput = (r.output.uid, r.output.name, saves) }
        }
        if let m = main.hearing(micUID) {
            if m.channel != routes.first?.inputChannelsUsed.first { setKaraokeChannel(m.channel) }
            boostLimit = VoiceSetup.maxBoost(loopDB: m.loopDB)
            loopDB = m.loopDB
            findings.append(.init(icon: "music.mic", title: "Your mic", value: "input \(m.channel + 1)"))
            findings.append(.init(icon: "waveform.badge.exclamationmark", title: "Squeal limit", value: String(format: "%.0f dB boost", boostLimit), good: boostLimit > 25))
        } else {
            findings.append(.init(icon: "music.mic", title: "Your mic", value: "doesn't pick up the TV"))
        }
        addLog(.info, "Sound check: " + findings.map { "\($0.title) \($0.value)" }.joined(separator: ", ") + ".")
        listenToVoice()
    }

    /// Second half of the setup. The voice stays muted on the TV until its level is known.
    func listenToVoice() {
        guard karaokeReady, setupBefore == nil else { return }
        setupBefore = routes[0]
        setupSession = nil
        setupPeaks = []
        setup = .starting
        disc.clear()
        routes[0].muted = true
        routes[0].enabled = true
        routes[0].voice = VoiceSettings(boostDB: 0, gateDB: -120)
        if !wantRunning { start() }
    }

    func skipSetup() {
        cancelSetup()
        setup = .none
        setupDone = true
        scheduleSave()
    }

    /// Clears the squeal control's reduction by briefly re-sending the settings.
    func restoreVoice() {
        guard let r = routes.first, r.voice != nil else { return }
        var off = r
        off.voice = nil
        engine.applyLiveParameters(off)
        engine.applyLiveParameters(r)
        voiceBackoff = 0
    }

    func useFasterOutput() {
        guard let f = fasterOutput else { return }
        setKaraokeTV(uid: f.uid)
        playMacSoundOnTV()
        fasterOutput = nil
    }

    // MARK: - Delay finder

    func openDoctor() {
        guard setup == .none, checkCancel == nil else { return }
        doctor = DelayDoctor(hasSoundBar: false, hasCable: cableOutput != nil)
        doctorStep = .ask
        disc.clear()
    }

    func beginDoctor(soundBar: Bool) { doctor?.hasSoundBar = soundBar; doctorStep = .ready }
    func skipDoctorTest() { if let t = doctor?.next { doctor?.skip(t) }; doctorStep = .ready }

    func closeDoctor() {
        checkCancel?.cancel()
        let interrupted = checkCancel != nil
        checkCancel = nil
        doctor = nil
        if interrupted && resumeAfterCheck { start() }
    }

    func measureDoctorTest() {
        guard let test = doctor?.next, checkCancel == nil, let tv = device(for: routes.first?.output, input: false) else { return }
        guard let output = test == .cable ? cableOutput : tv else { doctorStep = .failed("The interface's output is not connected."); return }
        doctorStep = .measuring
        withMicrophone { granted in
            guard granted, self.doctorStep == .measuring else { self.doctorStep = .failed("Allow the microphone first."); return }
            self.check([output], each: { _ in }, done: { results in
                if self.resumeAfterCheck { self.start() }
                guard self.doctor != nil else { return }
                do {
                    let run = self.delayRun(test, try results[0].get())
                    guard run.total != nil else {
                        self.doctorStep = .failed("No microphone heard the test sound. Turn the volume up and check that the sound comes out of the speaker you want to test.")
                        return
                    }
                    if test == .micCompare, run.micExtra == nil {
                        self.doctorStep = .failed("Both microphones must hear the test sound. Hold yours right next to the Mac's keyboard and turn the TV up a little.")
                        return
                    }
                    self.doctor?.add(run)
                    self.lastDelay = run.test == .micCompare ? self.lastDelay ?? run : run
                    self.doctorStep = .ready
                    self.addLog(.info, String(format: "Delay finder, %@: %.1f ms.", test.rawValue, (run.total ?? 0) * 1000))
                } catch { self.doctorStep = .failed(error.localizedDescription) }
            })
        }
    }

    /// Plays the karaoke through the interface's own output instead of the TV.
    func useCableOutput() {
        guard let c = cableOutput else { return }
        setKaraokeTV(uid: c.uid)
        playMacSoundOnTV()
    }

    func showSetup() { if setup == .none { setup = .intro } }

    func closeSetup() { setup = .none }

    /// Puts the route back as it was; the setup never leaves the voice muted.
    private func cancelSetup() {
        checkCancel?.cancel()
        checkCancel = nil
        if let b = setupBefore, let i = routes.firstIndex(where: { $0.id == b.id }) {
            routes[i].muted = b.muted
            routes[i].voice = b.voice
        }
        setupBefore = nil
        setupSession = nil
    }

    private func setupTick() {
        guard let before = setupBefore else { return }
        guard let r = routes.first, r.id == before.id else { cancelSetup(); setup = .intro; return }
        if !wantRunning || { if case .error = state { return true } else { return false } }() {
            cancelSetup()
            setup = .failed(state.detail ?? "Setup was stopped.", canContinue: false)
            return
        }
        guard state == .running, runtime[r.id] != nil else { return }
        let level = engine.takeVoiceLevel(route: r.id)
        let now = Date()
        if setupSession == nil { setupSession = VoiceSetupSession(limit: boostLimit); setupTickAt = now; return }
        let dt = min(now.timeIntervalSince(setupTickAt), 0.2)
        setupTickAt = now
        setupSession!.feed(level: level, seconds: dt)
        let s = setupSession!
        switch s.phase {
        case .quiet:
            setup = .quiet(s.progress)
        case .singing:
            setup = .singing(s.progress)
            checkSetupChannel(r)
        case .finished(let v):
            setupBefore = nil
            setupSession = nil
            routes[0].voice = VoiceSettings(boostDB: v.boostDB, gateDB: v.gateDB, loopDB: loopDB)
            routes[0].gainDB = 0
            routes[0].muted = false
            setupDone = true
            autoStart = true
            setup = .done(v.boostDB)
            findings.append(.init(icon: "speaker.wave.3", title: "Voice boost", value: String(format: "%.0f dB", v.boostDB)))
            if s.wantedBoostDB > v.boostDB + 3 {
                findings.append(.init(icon: "exclamationmark.triangle", title: "Held back by", value: String(format: "%.0f dB: move the mic away from the TV", s.wantedBoostDB - v.boostDB), good: false))
            }
            if let st = engine.stats(for: r.id), let h = engine.health(for: r.id), settings.latencyMode == .fastest,
               st.underruns + st.overruns + h.inputGlitches + h.outputGlitches > 8 {
                settings.latencyMode = .low
                findings.append(.init(icon: "gauge.with.dots.needle.33percent", title: "Buffers", value: "larger, to stop dropouts", good: false))
            }
            addLog(.info, String(format: "Setup: voice boost %.0f dB, silent below %.0f dBFS.", v.boostDB, v.gateDB))
        case .failed(let p):
            cancelSetup()
            setup = .failed(p == .tooLoud
                ? "The microphone is too loud and distorts. Turn down the gain knob on the interface, then try again."
                : "No clear voice came through. Check that the microphone is on, pause the music, stay silent for the first step, then sing close to the mic.", canContinue: true)
            addLog(.warning, "Setup did not hear a clear voice.")
        }
    }

    /// The mic may be in the interface's other input: follow the voice there and listen again.
    private func checkSetupChannel(_ r: Route) {
        guard let used = r.inputChannelsUsed.first, used < setupPeaks.count,
              let best = setupPeaks.indices.max(by: { setupPeaks[$0] < setupPeaks[$1] }), best != used,
              setupPeaks[best] > 0.002, setupPeaks[best] > setupPeaks[used] * 8 else { return }
        addLog(.info, "Setup: the voice is on input \(best + 1).")
        setupSession = nil
        setupPeaks = []
        setKaraokeChannel(best)
    }

    func playMacSoundOnTV() {
        guard let tv = device(for: routes.first?.output, input: false) else { return }
        if DeviceEnumerator.setDefaultOutput(tv.id) { addLog(.info, "Mac sound now plays on \(tv.name).") }
        else { addLog(.error, "Could not switch the Mac's sound to \(tv.name).") }
        updateDefaultOutput()
    }

    /// Microphone jack to HDMI port, from buffer levels and driver-reported latencies (seconds).
    func macDelay(for route: UUID) -> Double? {
        guard let rt = runtime[route], let s = routeStatus[route]?.stats else { return nil }
        return rt.inputDeviceLatency + s.targetFillFrames / rt.inRate + rt.outputDeviceLatency + (route == routes.first?.id ? effectDelay : 0)
    }

    // MARK: - Routes

    func addRoute() {
        let input = inputDevices.first { !$0.isVirtual } ?? inputDevices.first
        let output = outputDevices.first { $0.id == DeviceEnumerator.defaultDevice(input: false) } ?? outputDevices.first
        var r = Route(name: "Route \(routes.count + 1)")
        if let input { r.input = DeviceRef(input) }
        if let output { r.output = DeviceRef(output) }
        r.crosspoints = Route.defaultCrosspoints(inputChannels: input?.inputChannels ?? 0, outputChannels: output?.outputChannels ?? 0)
        routes.append(r)
    }

    func duplicateRoute(_ id: UUID) {
        guard let r = routes.first(where: { $0.id == id }) else { return }
        var copy = r
        copy.id = UUID()
        copy.name = r.name + " copy"
        routes.append(copy)
    }

    func removeRoute(_ id: UUID) {
        routes.removeAll { $0.id == id }
    }

    private func routesDidChange(from old: [Route]) {
        guard !loading else { return }
        scheduleSave()
        let structural = old.map(\.structuralKey) != routes.map(\.structuralKey)
        if structural {
            reconcile(reason: "routing changed")
        } else {
            for r in routes { engine.applyLiveParameters(r) }
        }
    }

    private func settingsDidChange(from old: EngineSettings) {
        guard !loading else { return }
        scheduleSave()
        engine.setFeedbackProtection(settings.feedbackProtection)
        if old.latencyMode != settings.latencyMode || old.setDeviceBufferSize != settings.setDeviceBufferSize
            || old.matchSampleRates != settings.matchSampleRates || old.matchInputRate != settings.matchInputRate {
            reconcile(reason: "settings changed")
        }
    }

    // MARK: - Presets

    func savePreset(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        if let i = presets.firstIndex(where: { $0.name == trimmed }) {
            presets[i].routes = routes
            presets[i].settings = settings
        } else {
            presets.append(Preset(name: trimmed, routes: routes, settings: settings))
        }
        addLog(.info, "Saved preset “\(trimmed)”.")
    }

    func loadPreset(_ p: Preset) {
        loading = true
        settings = p.settings
        routes = p.routes
        loading = false
        scheduleSave()
        addLog(.info, "Loaded preset “\(p.name)”.")
        reconcile(reason: "preset loaded")
    }

    func deletePreset(_ p: Preset) {
        presets.removeAll { $0.id == p.id }
        addLog(.info, "Deleted preset “\(p.name)”.")
    }

    /// The preset whose routing and settings equal the current ones (nil if modified or none).
    var matchingPreset: Preset? {
        presets.first { $0.routes == routes && $0.settings == settings }
    }

    // MARK: - Engine control

    func toggle() { wantRunning ? stop() : start() }

    func start() {
        wantRunning = true
        let auth = AVCaptureDevice.authorizationStatus(for: .audio)
        addLog(.info, "Start requested (microphone permission: \(auth == .authorized ? "granted" : auth == .notDetermined ? "not yet asked" : "denied")).")
        switch auth {
        case .authorized:
            startEngine(reason: "start")
        case .notDetermined:
            state = .starting
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard self.wantRunning else { return }
                        if granted { self.startEngine(reason: "start") }
                        else { self.failPermission() }
                    }
                }
            }
        default:
            failPermission()
        }
    }

    private func failPermission() {
        wantRunning = false
        state = .error("Microphone access is denied. macOS requires it to read any audio input. Enable Live USB Audio in System Settings → Privacy & Security → Microphone, then press Start again.")
        addLog(.error, "Microphone permission denied.")
    }

    func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    func stop() {
        wantRunning = false
        retryTimer?.invalidate()
        retryTimer = nil
        engine.stop()
        runningSignature = ""
        state = .stopped
        routeStatus = [:]
        runtime = [:]
        protectionTripped = false
        meters.input = [:]
        meters.output = [:]
        addLog(.info, "Stopped.")
    }

    func resetCounters() {
        engine.resetCounters()
        lastUnderruns = [:]
    }

    func resetProtection() {
        engine.resetProtection()
        protectionTripped = false
        addLog(.info, "Output protection reset.")
    }

    /// Bring the running engine in line with the desired configuration.
    private func reconcile(reason: String) {
        guard wantRunning else { return }
        let sig = signature()
        if engine.isRunning && sig == runningSignature { return }
        // Rate-limit restarts to avoid thrashing during bursts of device notifications.
        let since = Date().timeIntervalSince(lastRestart)
        if since < 0.5 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                MainActor.assumeIsolated { self?.reconcile(reason: reason) }
            }
            return
        }
        startEngine(reason: reason)
    }

    private func signature() -> String {
        var parts = ["\(settings.latencyMode.rawValue)|\(settings.setDeviceBufferSize)|\(settings.matchSampleRates)|\(settings.matchInputRate)"]
        for r in routes where r.enabled {
            var p = r.structuralKey
            for (ref, isIn) in [(r.input, true), (r.output, false)] {
                if let d = ref?.resolve(in: devices, needInput: isIn) {
                    p += "|\(d.id):\(d.nominalSampleRate):\(d.inputChannels):\(d.outputChannels):\(d.bufferFrameSize):\(d.isAlive):\(d.isHoggedByOther)"
                } else {
                    p += "|missing"
                }
            }
            parts.append(p)
        }
        return parts.joined(separator: "\n")
    }

    private func startEngine(reason: String) {
        lastRestart = Date()
        let wasRunning = engine.isRunning
        if state == .stopped || { if case .error = state { return true } else { return false } }() { state = .starting }
        let result = engine.start(routes: routes, settings: settings)
        refreshDevices()
        runningSignature = signature()
        startedAt = Date()
        lastUnderruns = [:]
        protectionTripped = false

        var statuses: [UUID: RouteStatus] = [:]
        var waiting = false
        for r in routes where r.enabled {
            var st = RouteStatus()
            if result.runtimes[r.id] != nil {
                st.kind = .running
            } else if let e = result.routeErrors[r.id] {
                if e.contains("not connected") { st.kind = .waiting(e); waiting = true }
                else { st.kind = .error(e) }
            }
            st.warnings = staticWarnings(for: r)
            statuses[r.id] = st
        }
        routeStatus = statuses
        runtime = result.runtimes.mapValues {
            RouteRuntimeSummary(inRate: $0.inRate, outRate: $0.outRate, inBuffer: $0.inBufferFrames, outBuffer: $0.outBufferFrames,
                                locked: $0.lockedClocks, resampling: $0.needsResampling,
                                inputDeviceLatency: $0.inputDeviceLatency, outputDeviceLatency: $0.outputDeviceLatency,
                                inputDeviceID: $0.inputDevice.id, outputDeviceID: $0.outputDevice.id)
        }
        for note in result.notes { addLog(.info, note) }
        for (id, e) in result.routeErrors {
            let name = routes.first { $0.id == id }?.name ?? "route"
            addLog(.warning, "\(name): \(e)")
        }

        if result.runtimes.isEmpty {
            if waiting {
                state = .recovering("Waiting for a device to be connected…")
                scheduleRetry()
            } else if routes.allSatisfy({ !$0.enabled }) {
                state = .error("No enabled routes.")
            } else {
                state = .error(result.routeErrors.values.first ?? "Could not start any route.")
            }
            return
        }
        if waiting {
            state = .recovering("Some routes are waiting for their devices.")
            scheduleRetry()
        } else {
            state = .running
            retryTimer?.invalidate()
            retryTimer = nil
        }
        let n = result.runtimes.count
        addLog(.info, wasRunning ? "Restarted (\(reason)): \(n) route(s) running." : "Started: \(n) route(s) running.")
    }

    private func scheduleRetry() {
        guard retryTimer == nil else { return }
        let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.wantRunning else { return }
                self.refreshDevices()
                self.reconcile(reason: "retry")
            }
        }
        RunLoop.main.add(t, forMode: .common)
        retryTimer = t
    }

    // MARK: - Sleep / wake

    private func willSleep() {
        guard wantRunning else { return }
        engine.stop()
        runningSignature = ""
        state = .recovering("System is going to sleep.")
        addLog(.info, "Sleep: audio engine paused.")
    }

    private func didWake() {
        guard wantRunning else { return }
        state = .recovering("Waking up — waiting for devices…")
        addLog(.info, "Wake: restarting in 2 s.")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.wantRunning else { return }
                self.refreshDevices()
                self.runningSignature = ""
                self.reconcile(reason: "wake")
            }
        }
    }

    // MARK: - Monitoring

    private func meterTick() {
        setupTick()
        guard engine.isRunning else { return }
        if let r = routes.first, r.voice != nil, disc.visible,
           let v = engine.voiceScope(route: r.id, frames: 2048, since: &scopePos) {
            disc.push(before: v.before, after: v.after, rate: runtime[r.id]?.outRate ?? 48000, showBefore: setupBefore != nil)
        }
        let decay: Float = 0.92
        let setupMic: AudioObjectID? = if case .singing = setup { routes.first.flatMap { runtime[$0.id]?.inputDeviceID } } else { nil }
        for id in engine.runningInputDevices {
            let peaks = engine.takeInputPeaks(device: id)
            if id == setupMic {
                if setupPeaks.count != peaks.count { setupPeaks = peaks } else { for i in peaks.indices { setupPeaks[i] = max(setupPeaks[i], peaks[i]) } }
            }
            var cur = meters.input[id] ?? []
            if cur.count != peaks.count { cur = [Float](repeating: 0, count: peaks.count) }
            var clip = meters.inputClip[id] ?? [Bool](repeating: false, count: peaks.count)
            if clip.count != peaks.count { clip = [Bool](repeating: false, count: peaks.count) }
            for i in peaks.indices {
                cur[i] = max(peaks[i], cur[i] * decay)
                if peaks[i] >= 0.999 { clip[i] = true }
            }
            meters.input[id] = cur
            meters.inputClip[id] = clip
        }
        for id in engine.runningOutputDevices {
            let peaks = engine.takeOutputPeaks(device: id)
            var cur = meters.output[id] ?? []
            if cur.count != peaks.count { cur = [Float](repeating: 0, count: peaks.count) }
            var clip = meters.outputClip[id] ?? [Bool](repeating: false, count: peaks.count)
            if clip.count != peaks.count { clip = [Bool](repeating: false, count: peaks.count) }
            for i in peaks.indices {
                cur[i] = max(peaks[i], cur[i] * decay)
                if peaks[i] >= 0.999 { clip[i] = true }
            }
            meters.output[id] = cur
            meters.outputClip[id] = clip
        }
    }

    func clearClipIndicators() {
        meters.inputClip = [:]
        meters.outputClip = [:]
    }

    private func statusTick() {
        guard engine.isRunning else { return }
        let elapsed = Date().timeIntervalSince(startedAt)
        var statuses = routeStatus
        var anyTripped = false
        for r in routes where r.enabled {
            guard var st = statuses[r.id], st.kind == .running else { continue }
            st.stats = engine.stats(for: r.id)
            st.health = engine.health(for: r.id)
            var w = staticWarnings(for: r)
            if let h = st.health {
                if elapsed > 2 && h.inputCallbacks == 0 {
                    w.append("No audio is arriving from the input device. It may be in use by another app, or input access was blocked.")
                }
                if elapsed > 2 && h.outputCallbacks == 0 {
                    w.append("The output device is not requesting audio. It may be in use exclusively by another app.")
                }
                if h.inputErrors > 0 { w.append("Input read errors: \(h.inputErrors) (last \(osStatusString(h.lastInputError))).") }
                if h.protectionTripped {
                    anyTripped = true
                    w.append("Output muted by feedback protection (sustained full-scale signal).")
                }
            }
            if let s = st.stats {
                let prev = lastUnderruns[r.id]
                if prev == nil || s.underruns < prev!.count { lastUnderruns[r.id] = (s.underruns, Date()) }
                else if s.underruns > prev!.count {
                    if Date().timeIntervalSince(prev!.at) < 10 && s.underruns - prev!.count >= 3 {
                        w.append("Frequent dropouts. Try the Stable latency mode.")
                    }
                    if Date().timeIntervalSince(prev!.at) > 10 { lastUnderruns[r.id] = (s.underruns, Date()) }
                }
            }
            st.warnings = w
            statuses[r.id] = st
        }
        routeStatus = statuses
        if let r = routes.first, let rt = runtime[r.id], let st = statuses[r.id]?.stats { routerDelay = st.targetFillFrames / rt.inRate }
        if anyTripped && !protectionTripped {
            addLog(.error, "Feedback protection muted an output after sustained clipping.")
        }
        protectionTripped = anyTripped
        let backoff = routes.first.map { engine.voiceBackoff(route: $0.id) } ?? 0
        if backoff > voiceBackoff { addLog(.warning, String(format: "Voice turned down %.0f dB to stop squealing.", backoff)) }
        voiceBackoff = backoff
        updateSongListener()
        let fx = routes.first.map { engine.effectState(route: $0.id) } ?? (0, 0)
        // Whole milliseconds and notes, so the page redraws only when something visible changed.
        let delay = (fx.0 * 1000).rounded() / 1000
        if delay != effectDelay { effectDelay = delay }
        let note = fx.1 > 0 ? Int((69 + 12 * log2(fx.1 / 440)).rounded()) : nil
        let name = note.map { EffectSettings.notes[$0 % 12] + "\($0 / 12 - 1)" }
        if name != sungNote { sungNote = name }
    }

    /// Configuration warnings that do not depend on runtime state.
    func staticWarnings(for r: Route) -> [String] {
        var w: [String] = []
        let inDev = device(for: r.input, input: true)
        let outDev = device(for: r.output, input: false)
        if let i = inDev, let o = outDev, i.id == o.id, i.isVirtual {
            w.append("Input and output are the same virtual device — this creates a feedback loop.")
        }
        if hasLoopbackCycle(through: r) {
            w.append("These routes form a loop through a virtual loopback device. This can cause feedback.")
        }
        if let o = outDev, o.isVirtualSink, routes.contains(where: { $0.id != r.id && $0.enabled && device(for: $0.output, input: false)?.isVirtualSink == false && $0.input?.uid == r.input?.uid }) {
            w.append("The same input also goes directly to another output. If the virtual device's software plays on that output too, you will hear it twice.")
        }
        return w
    }

    /// Detects a cycle in the device graph. Edges go route input → route output; a virtual device
    /// that has inputs (a loopback device) loops its output back to its input, so the signal continues from there.
    private func hasLoopbackCycle(through route: Route) -> Bool {
        var edges: [String: Set<String>] = [:]
        for r in routes where r.enabled {
            guard let i = device(for: r.input, input: true), let o = device(for: r.output, input: false) else { continue }
            edges[i.uid, default: []].insert(o.uid)
        }
        func isLoopback(_ uid: String) -> Bool {
            devices.first { $0.uid == uid }.map { $0.isVirtual && $0.hasInput && $0.hasOutput } ?? false
        }
        guard let start = device(for: route.input, input: true)?.uid else { return false }
        var visited: Set<String> = [start]
        var stack = [start]
        while let n = stack.popLast() {
            for next in edges[n] ?? [] where isLoopback(next) {
                if next == start { return true }
                if visited.insert(next).inserted { stack.append(next) }
            }
        }
        return false
    }

    // MARK: - Snapshots

    /// Fills the setup and delay-finder pages with simulated sound, run through the real display code.
    func prepareSnapshot(_ page: String) {
        guard page.hasPrefix("setup") || page.hasPrefix("doctor") else { return }
        setup = .none
        let rate = 48000.0, delay = 0.0589
        func voice(_ n: Int, _ level: Double) -> Float {
            let t = Double(n) / rate, hz = 220 * pow(2, (t * 1.5).rounded(.down).truncatingRemainder(dividingBy: 5) * 3 / 12)
            let on = (t * 1.5).truncatingRemainder(dividingBy: 1) < 0.8 ? 1.0 : 0.002
            return Float(level * on * (sin(2 * .pi * hz * t) + 0.6 * sin(4 * .pi * hz * t) + 0.4 * sin(6 * .pi * hz * t) + 0.25 * sin(10 * .pi * hz * t)))
        }
        func run(_ t: DelayTest, _ mic: Double?, _ ear: Double) -> DelayRun {
            DelayRun(test: t, mic: mic, ear: ear, micInput: 0.00308, earInput: 0.03152, output: 0.01417, router: 0.0015)
        }
        switch page {
        case "setup-singing", "setup-done":
            disc.clear()
            for k in 0..<100 {
                disc.push(before: (0..<2048).map { voice(k * 1600 + $0, 0.002) }, after: (0..<2048).map { voice(k * 1600 + $0, 0.16) }, rate: rate, showBefore: page == "setup-singing")
            }
        default:
            var rec = (0..<38400).map { _ in Float.random(in: -0.0004...0.0004) }
            for (i, v) in RoundTripProbe.chirp(rate: rate, amplitude: 0.004).enumerated() {
                rec[Int(delay * rate) + i] += v
                rec[Int((delay + 0.019) * rate) + i] += 0.4 * v
            }
            disc.show(EchoFrame(.init(output: "TV", mic: "USB AUDIO  CODEC", rate: rate, recording: rec, delay: delay, number: 1)))
        }
        findings = [.init(icon: "tv", title: "TV", value: "60 ms", good: false), .init(icon: "laptopcomputer", title: "MacBook Pro Speakers", value: "24 ms"),
                    .init(icon: "music.mic", title: "Your mic", value: "input 1")] + (page == "setup-done" ? [.init(icon: "speaker.wave.3", title: "Voice boost", value: "38 dB")] : [])
        lastDelay = run(.baseline, delay, 0.07975)
        if page.hasPrefix("doctor") {
            var d = DelayDoctor(hasSoundBar: true, hasCable: true)
            doctorStep = page == "doctor-ask" ? .ask : .ready
            if page != "doctor-ask" { d.add(run(.baseline, 0.13616, 0.15179)) }
            if page == "doctor-done" {
                d.add(run(.tvSpeakers, 0.05889, 0.07975)); d.add(run(.gameMode, 0.049, 0.0697)); d.add(run(.micCompare, 0.049, 0.0686)); d.skip(.cable)
            }
            doctor = d
        }
    }

    // MARK: - Log & persistence

    func addLog(_ level: LogEntry.Level, _ message: String) {
        if SnapshotRunner.outputDir != nil { print("[log] \(message)"); fflush(stdout) }
        log.append(LogEntry(level: level, message: message))
        if log.count > 500 { log.removeFirst(log.count - 500) }
    }

    private func scheduleSave() {
        guard !loading else { return }
        saveWork?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                var s = SavedState()
                s.routes = self.routes
                s.settings = self.settings
                s.presets = self.presets
                s.autoStart = self.autoStart
                s.setupDone = self.setupDone
                Persistence.save(s)
            }
        }
        saveWork = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: item)
    }

    func saveNow() {
        saveWork?.perform()
    }

    func shutdown() {
        cancelSetup()
        song?.stop()
        song = nil
        saveNow()
        engine.stop()
    }

    func diagnosticsText() -> String {
        var out = "Live USB Audio diagnostics — \(Date())\nState: \(state.title) \(state.detail ?? "")\n\nDevices:\n"
        for d in devices {
            out += "- \(d.name) [\(d.transport.rawValue)] uid=\(d.uid) in=\(d.inputChannels) out=\(d.outputChannels) rate=\(Int(d.nominalSampleRate)) buf=\(d.bufferFrameSize) clock=\(d.clockDomain) lat in/out=\(d.inputLatencyFrames)/\(d.outputLatencyFrames)\n"
        }
        out += "\nRoutes:\n"
        for r in routes {
            out += "- \(r.name) enabled=\(r.enabled) \(r.input?.name ?? "-") → \(r.output?.name ?? "-") xps=\(r.crosspoints.map { "\($0.input + 1)>\($0.output + 1)" }) gain=\(r.gainDB) dB muted=\(r.muted)\n"
            if let s = routeStatus[r.id]?.stats {
                out += String(format: "  fill=%.1f/%.1f corr=%+.2f ppm under=%lld over=%lld resync=%lld bypass=%d halfTaps=%d\n",
                              s.fillFrames, s.targetFillFrames, s.correctionPPM, s.underruns, s.overruns, s.resyncs, s.bypass, s.halfTaps)
            }
        }
        out += "\nLog:\n"
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        for e in log { out += "\(df.string(from: e.date)) \(e.message)\n" }
        return out
    }
}
