// Part of Live USB Audio, GPL-3.0-or-later. Added 2026-12-31.
import Accelerate
import CoreAudio
import Foundation

/// Finds the key of a song from its sound: how often each of the 12 notes sounds, compared with the
/// typical pattern of every major and minor key (Krumhansl-Kessler profiles).
public final class SongKeyFinder {
    public struct Key: Equatable, Sendable {
        public var root: Int, minor: Bool
        public init(root: Int, minor: Bool) { self.root = root; self.minor = minor }
        /// Same seven notes, e.g. C major and A minor.
        public var signature: Int { minor ? (root + 3) % 12 : root }
        public var name: String { EffectSettings.notes[root] + (minor ? " minor" : " major") }
    }
    static let frame = 16384
    static let major = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
    static let minor = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]

    public private(set) var key: Key?
    /// Seconds of music heard since the last long silence.
    public private(set) var heard = 0.0
    private let rate: Double
    private var fill: [Float] = [], chroma = [Double](repeating: 0, count: 12)
    private var quiet = 0.0, candidate: Key?, votes = 0
    private let setup: FFTSetup
    private let window: [Float]

    public init(rate: Double) {
        self.rate = rate
        setup = vDSP_create_fftsetup(14, FFTRadix(kFFTRadix2))!
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: Self.frame, isHalfWindow: false)
    }
    deinit { vDSP_destroy_fftsetup(setup) }

    public func reset() { chroma = .init(repeating: 0, count: 12); heard = 0; candidate = nil; votes = 0; key = nil; fill = [] }

    /// Mono samples. Returns true when `key` changed.
    @discardableResult public func feed(_ x: [Float]) -> Bool {
        fill += x
        let before = key
        while fill.count >= Self.frame {
            analyze(Array(fill[..<Self.frame]))
            fill.removeFirst(Self.frame / 2)
        }
        return key != before
    }

    private func analyze(_ x: [Float]) {
        let dt = Double(Self.frame / 2) / rate
        if vDSP.rootMeanSquare(x) < 1e-4 {
            quiet += dt
            if quiet > 2.5, heard > 0 { let k = key; reset(); key = k }  // next song: listen afresh, keep the old key until then
            return
        }
        quiet = 0
        heard += dt
        let mag = spectrum(x)
        // Peaks only, 65 Hz to 2 kHz: where bass, chords and tune are.
        let hz = rate / Double(Self.frame), lo = max(Int(65 / hz), 2), hi = min(Int(2000 / hz), mag.count - 2)
        var c = [Double](repeating: 0, count: 12)
        for i in lo..<hi where mag[i] > mag[i - 1] && mag[i] >= mag[i + 1] {
            let a = log(Double(mag[i - 1]) + 1e-12), b = log(Double(mag[i]) + 1e-12), d = log(Double(mag[i + 1]) + 1e-12)
            let f = (Double(i) + 0.5 * (a - d) / (a - 2 * b + d)) * hz
            let note = 69 + 12 * log2(f / 440), near = note.rounded(), off = abs(note - near)
            guard off < 0.4 else { continue }
            c[((Int(near) % 12) + 12) % 12] += Double(mag[i]).squareRoot() * (1 - off)
        }
        let sum = c.reduce(0, +)
        guard sum > 0 else { return }
        let keep = exp(-dt / 40)  // key changes win after a while
        for i in 0..<12 { chroma[i] = chroma[i] * keep + c[i] / sum }
        decide()
    }

    private func decide() {
        guard heard > 6 else { return }
        var scores: [(Key, Double)] = []
        for r in 0..<12 {
            let turned = (0..<12).map { chroma[($0 + r) % 12] }
            scores.append((Key(root: r, minor: false), Self.correlation(turned, Self.major)))
            scores.append((Key(root: r, minor: true), Self.correlation(turned, Self.minor)))
        }
        scores.sort { $0.1 > $1.1 }
        let best = scores[0], rival = scores.first { $0.0.signature != best.0.signature }!
        guard best.1 > 0.5, best.1 - rival.1 > 0.03 else { votes = 0; return }
        if candidate?.signature == best.0.signature { votes += 1 } else { votes = 1 }
        candidate = best.0
        // About 1 s for the first answer, 5 s of agreement to change it.
        if votes >= (key == nil ? 6 : 30), key?.signature != best.0.signature { key = best.0 }
    }

    static func correlation(_ a: [Double], _ b: [Double]) -> Double {
        let ma = a.reduce(0, +) / 12, mb = b.reduce(0, +) / 12
        var n = 0.0, p = 0.0, q = 0.0
        for i in 0..<12 { n += (a[i] - ma) * (b[i] - mb); p += (a[i] - ma) * (a[i] - ma); q += (b[i] - mb) * (b[i] - mb) }
        return n / max((p * q).squareRoot(), 1e-12)
    }

    private func spectrum(_ x: [Float]) -> [Float] {
        let n = Self.frame, w = vDSP.multiply(x, window)
        var re = [Float](repeating: 0, count: n / 2), im = re, out = re
        re.withUnsafeMutableBufferPointer { r in
            im.withUnsafeMutableBufferPointer { i in
                var s = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                w.withUnsafeBytes { vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &s, 1, vDSP_Length(n / 2)) }
                vDSP_fft_zrip(setup, &s, 1, 14, FFTDirection(FFT_FORWARD))
                s.imagp[0] = 0
                vDSP_zvabs(&s, 1, &out, 1, vDSP_Length(n / 2))
            }
        }
        return out
    }
}

/// Listens to what other apps play on this Mac (never the app's own voice output) and reports the key.
/// The sound is analyzed in memory and dropped. macOS asks for permission on the first start.
public final class SongListener: @unchecked Sendable {
    public enum Update: Sendable { case key(SongKeyFinder.Key), hearing, silent }
    static let uidPrefix = "io.github.live-usb-audio.listener."

    private var tap = AudioObjectID(kAudioObjectUnknown), device = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "song-listener", qos: .utility)
    private var finder: SongKeyFinder
    private var silence = 0.0, lastUpdate = -1
    private let rate: Double

    /// Creates the tap without listening yet.
    public init() throws {
        var pid = getpid(), me = AudioObjectID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioObjectID>.size)
        var a = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &me), "Finding this app's audio")
        let d = CATapDescription(monoGlobalTapButExcludeProcesses: me == kAudioObjectUnknown ? [] : [me])
        d.name = "Live USB Audio song key"
        d.isPrivate = true
        d.muteBehavior = .unmuted
        var t = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(d, &t), "Listening to the Mac's sound")
        let format: AudioStreamBasicDescription? = getScalar(t, address(kAudioTapPropertyFormat), AudioStreamBasicDescription())
        rate = format.map(\.mSampleRate).flatMap { $0 > 0 ? $0 : nil } ?? 48000
        finder = SongKeyFinder(rate: rate)
        tap = t
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Live USB Audio song key",
            kAudioAggregateDeviceUIDKey: Self.uidPrefix + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: d.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]],
        ]
        do { try check(AudioHardwareCreateAggregateDevice(description as CFDictionary, &device), "Listening to the Mac's sound") } catch {
            AudioHardwareDestroyProcessTap(t)
            tap = AudioObjectID(kAudioObjectUnknown)
            throw error
        }
    }

    public func start(_ update: @escaping @Sendable (Update) -> Void) throws {
        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue) { [weak self] _, input, _, _, _ in
            guard let self else { return }
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let b = list.first, let p = b.mData?.assumingMemoryBound(to: Float.self) else { return }
            let ch = max(Int(b.mNumberChannels), 1), n = Int(b.mDataByteSize) / 4 / ch
            self.take((0..<n).map { p[$0 * ch] }, update)
        }, "Listening to the Mac's sound")
        try check(AudioDeviceStart(device, proc), "Listening to the Mac's sound")
    }

    private func take(_ x: [Float], _ update: (Update) -> Void) {
        silence = x.contains { abs($0) > 1e-5 } ? 0 : silence + Double(x.count) / rate
        let state = silence > 4 ? 0 : silence == 0 ? 1 : lastUpdate
        if state != lastUpdate { lastUpdate = state; update(state == 0 ? .silent : .hearing) }
        if finder.feed(x), let k = finder.key { update(.key(k)) }
    }

    public func stop() {
        if device != kAudioObjectUnknown {
            if let p = proc { AudioDeviceStop(device, p); AudioDeviceDestroyIOProcID(device, p) }
            AudioHardwareDestroyAggregateDevice(device)
        }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        proc = nil
        device = AudioObjectID(kAudioObjectUnknown)
        tap = AudioObjectID(kAudioObjectUnknown)
    }
    deinit { stop() }
}
