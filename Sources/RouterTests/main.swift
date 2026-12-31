// Based on Audio Router Lite, Copyright (c) 2026 Rexcain, GPL-3.0-or-later.
// Modified for Live USB Audio, 2026-12-30 and 2026-12-31.
//
// Self-contained test runner (the Command Line Tools toolchain cannot discover Swift Testing tests).
// Run with:  swift run -c release RouterTests [filter]
import Foundation

var currentFailures: [String] = []

func expect(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String = "",
            file: StaticString = #fileID, line: UInt = #line) {
    if !condition() { currentFailures.append("\(file):\(line) \(message())") }
}

struct TestCase {
    let name: String
    let body: () throws -> Void
}

let src = SRCTests(), bridge = BridgeTests(), drift = DriftTests(), mapping = MappingTests(), models = ModelTests(), live = LiveTests(), voiceTests = VoiceTests(), fxTests = EffectTests()
let rates: [(Double, Double)] = [(44100, 48000), (48000, 44100), (48000, 96000), (96000, 48000)]

var tests: [TestCase] = [
    TestCase(name: "SRC 44.1k→48k 997 Hz") { src.up() },
    TestCase(name: "SRC 48k→44.1k 997 Hz") { src.down() },
    TestCase(name: "SRC low-latency filter 44.1k→48k") { src.lowLatencyFilter(rates: (44100, 48000)) },
    TestCase(name: "SRC low-latency filter 48k→44.1k") { src.lowLatencyFilter(rates: (48000, 44100)) },
] + rates.map { r in TestCase(name: "Frequency response \(Int(r.0))→\(Int(r.1))") { src.frequencyResponse(rates: r) } } + [
    TestCase(name: "SRC anti-aliasing 48k→44.1k") { src.aliasing() },
    TestCase(name: "Bridge bit-exact bypass") { bridge.bitExact() },
    TestCase(name: "Bridge overrun counting") { bridge.overrun() },
    TestCase(name: "Bridge underrun + recovery") { bridge.underrunRecovery() },
    TestCase(name: "Mapping stereo order") { mapping.stereoOrder() },
    TestCase(name: "Mapping mono → both") { mapping.monoToBoth() },
    TestCase(name: "Mapping mono → ch3 of 4") { mapping.monoToChannel3() },
    TestCase(name: "Gain −6 dB + live mute ramp") { mapping.gainAndMute() },
    TestCase(name: "Stereo → mono sum") { mapping.stereoToMono() },
    TestCase(name: "NaN guard") { mapping.nanGuard() },
    TestCase(name: "Feedback protection") { mapping.protection() },
    TestCase(name: "Model default mappings") { models.defaults() },
    TestCase(name: "Model gain clamp + mutes") { models.gain() },
    TestCase(name: "Model JSON round-trip") { try models.codable() },
    TestCase(name: "Drift 48k/48k +150/−100 ppm, 10 min") { drift.sameRateDrift() },
    TestCase(name: "Drift 44.1k→48k −80/+120 ppm, 5 min") { drift.crossRateDrift() },
    TestCase(name: "Drift low-latency 48k→44.1k +200 ppm") { drift.lowLatencyDrift() },
    TestCase(name: "Fastest: delay equals target, below 2.5 ms") { live.delay() },
    TestCase(name: "Fastest: drift ±200 ppm without dropouts") { live.drift() },
    TestCase(name: "Fastest: voice band flat with short filter") { live.voiceBand() },
    TestCase(name: "Fastest: margin grows after dropouts, then holds") { live.adapts() },
    TestCase(name: "Fixed modes never change their margin") { live.fixedMargin() },
    TestCase(name: "Mic goes to both speakers") { live.micMapping() },
    TestCase(name: "Picks M-Track and TV") { live.picking() },
    TestCase(name: "Round-trip chirp located in noise") { live.chirp() },
    TestCase(name: "Voice: quiet mic becomes as loud as music, never clips") { voiceTests.level() },
    TestCase(name: "Voice: adds no delay") { voiceTests.noDelay() },
    TestCase(name: "Voice: stops feedback in a simulated room") { voiceTests.feedback() },
    TestCase(name: "Voice: long sung notes are not mistaken for feedback") { voiceTests.sungNotes() },
    TestCase(name: "Voice: noise between phrases is turned down") { voiceTests.gate() },
    TestCase(name: "Voice: setup listens through silence, late starts and pauses") { voiceTests.session() },
    TestCase(name: "Voice: automatic setup levels") { voiceTests.setup() },
    TestCase(name: "Sound check: speaker-to-mic gain and boost limit") { voiceTests.loopGain() },
    TestCase(name: "Sound check: chance matches in noise are rejected") { voiceTests.agreeing() },
    TestCase(name: "Delay finder: splits today's real numbers correctly") { voiceTests.doctor() },
    TestCase(name: "Sound disc: spectrum puts tones and echoes in the right place") { voiceTests.spectrum() },
    TestCase(name: "Sound disc: shows the voice before and after the boost") { voiceTests.scope() },
    TestCase(name: "Effects: reverb, echo, double and radio leave the direct voice undelayed") { fxTests.direct() },
    TestCase(name: "Effects: reverb decay and echo time") { fxTests.spaces() },
    TestCase(name: "Effects: tuning lands on the key's notes, quickly") { fxTests.tuning() },
    TestCase(name: "Effects: harmony sings the right notes") { fxTests.harmony() },
    TestCase(name: "Effects: chipmunk and robot") { fxTests.characters() },
    TestCase(name: "Effects: no clicks, blow-ups or endless tails") { fxTests.robust() },
    TestCase(name: "Effects: cheap enough for 16-frame buffers") { fxTests.cost() },
    TestCase(name: "Effects: stay under the ceiling in the full voice chain") { fxTests.chain() },
    TestCase(name: "Effects: gain matches what the squeal limit assumes") { fxTests.peakGain() },
    TestCase(name: "Effects: no squealing at the strongest allowed setting") { fxTests.loopStable() },
    TestCase(name: "Effects: finds the key of a song") { fxTests.songKey() },
    TestCase(name: "Effects: settings are saved, older settings still load") { try fxTests.saved() },
    TestCase(name: "Coded bursts: finds the voice under a louder room echo") { live.coded() },
]

let filter = CommandLine.arguments.dropFirst().first
if let filter { tests = tests.filter { $0.name.localizedCaseInsensitiveContains(filter) } }

var failed: [String] = []
let t0 = Date()
for t in tests {
    currentFailures = []
    let start = Date()
    do { try t.body() } catch { currentFailures.append("threw \(error)") }
    let dt = Date().timeIntervalSince(start)
    if currentFailures.isEmpty {
        print(String(format: "✔ %@ (%.2fs)", t.name, dt))
    } else {
        print(String(format: "✘ %@ (%.2fs)", t.name, dt))
        currentFailures.forEach { print("    \($0)") }
        failed.append(t.name)
    }
}
print(String(format: "\n%d tests, %d passed, %d failed (%.1fs)", tests.count, tests.count - failed.count, failed.count, Date().timeIntervalSince(t0)))
exit(failed.isEmpty ? 0 : 1)
