// Part of Live USB Audio, GPL-3.0-or-later. Added 2026-12-30.
import Foundation

public enum DelayTest: String, CaseIterable, Sendable {
    case baseline, tvSpeakers, gameMode, micCompare, cable
}

/// One measurement of the chain, from what the singer's mic and (if there is one) the Mac's own mic heard.
public struct DelayRun: Sendable, Equatable {
    public var test: DelayTest
    /// Play to record for the singer's mic and for the Mac's mic; nil = not heard.
    public var mic: Double?
    public var ear: Double?
    public var micInput: Double
    public var earInput: Double
    public var output: Double
    public var router: Double

    public init(test: DelayTest, mic: Double?, ear: Double?, micInput: Double, earInput: Double, output: Double, router: Double) {
        self.test = test; self.mic = mic; self.ear = ear
        self.micInput = micInput; self.earInput = earInput; self.output = output; self.router = router
    }

    /// What a singer gets. Without the singer's mic: the Mac's mic with its own latency swapped out.
    public var total: Double? { (mic ?? ear.map { $0 - earInput + micInput }).map { $0 + router } }
    public var estimated: Bool { mic == nil }
    public var mac: Double { micInput + router + output }
    public var outside: Double? { total.map { max($0 - mac, 0) } }
    /// How much later the singer's mic reports the same sound than the Mac's mic beside it.
    public var micExtra: Double? { mic.flatMap { m in ear.map { (m - micInput) - ($0 - earInput) } } }

    /// Seconds saved from `a` to `b`. The Mac's mic stays put between tests, so it wins when it heard both.
    public static func saved(from a: DelayRun, to b: DelayRun) -> Double? {
        if let x = a.ear, let y = b.ear { return x - y }
        guard let x = a.total, let y = b.total else { return nil }
        return x - y
    }
}

/// Finds the slow part by changing one thing at a time.
public struct DelayDoctor: Sendable {
    public struct Part: Sendable, Identifiable { public var id: String { name }; public var name: String; public var seconds: Double
        public init(name: String, seconds: Double) { self.name = name; self.seconds = seconds } }
    public struct Advice: Sendable, Identifiable {
        public var id: String { title }
        public var title: String
        public var detail: String
        public var saves: Double?
    }

    public var hasSoundBar: Bool
    public var hasCable: Bool
    public private(set) var runs: [DelayRun] = []
    public private(set) var skipped: Set<DelayTest> = []

    public init(hasSoundBar: Bool, hasCable: Bool) { self.hasSoundBar = hasSoundBar; self.hasCable = hasCable }

    public var tests: [DelayTest] {
        DelayTest.allCases.filter { $0 == .tvSpeakers ? hasSoundBar : $0 == .cable ? hasCable : true }
    }
    public var next: DelayTest? { tests.first { t in run(t) == nil && !skipped.contains(t) } }
    public func run(_ t: DelayTest) -> DelayRun? { runs.last { $0.test == t } }

    public mutating func add(_ r: DelayRun) { runs.removeAll { $0.test == r.test }; runs.append(r) }
    public mutating func skip(_ t: DelayTest) { if t != .baseline { skipped.insert(t) } }

    /// The sound bar's share: how much faster the TV is on its own.
    public var soundBar: Double? { run(.baseline).flatMap { b in run(.tvSpeakers).flatMap { DelayRun.saved(from: b, to: $0) } } }
    /// Compared with the state just before Game Mode was switched on.
    public var gameMode: Double? { run(.gameMode).flatMap { g in (run(.tvSpeakers) ?? run(.baseline)).flatMap { DelayRun.saved(from: $0, to: g) } } }
    public var microphone: Double? { run(.micCompare)?.micExtra }
    public var cable: Double? { run(.cable).flatMap { c in run(.baseline).flatMap { DelayRun.saved(from: $0, to: c) } } }

    /// The first measurement split up; the parts add up to its total.
    public var parts: [Part] {
        guard let b = run(.baseline), let outside = b.outside else { return [] }
        let mic = min(max(microphone ?? 0, 0), outside)
        let bar = min(max(soundBar ?? 0, 0), outside - mic)
        let rest = hasSoundBar && soundBar == nil ? "TV, sound bar and air" : "TV and air"
        return [Part(name: "Mac", seconds: min(b.mac, b.total ?? b.mac)), Part(name: "Microphone", seconds: mic), Part(name: "Sound bar", seconds: bar),
                Part(name: rest, seconds: outside - mic - bar)].filter { $0.seconds > 0.0005 }
    }

    /// Options, biggest measured saving first.
    public var advice: [Advice] {
        guard let base = run(.baseline), let total = base.total else { return [] }
        var a: [Advice] = []
        if let c = cable, c > 0.005 {
            a.append(.init(title: "Send the sound through the interface's cable", detail: "The cable from the interface's output skips the TV. Keep HDMI for the picture.", saves: c))
        }
        if let s = soundBar {
            if s > 0.01 {
                a.append(.init(title: "Use the TV's own speakers", detail: "For karaoke, set the TV's sound output to its own speakers.", saves: s))
                a.append(.init(title: "Or connect the sound bar differently", detail: "Plug the Mac straight into the bar's HDMI input if it has one, use a cable instead of Bluetooth or Wi-Fi, and turn off its surround and voice effects. Then measure again.", saves: nil))
            } else {
                a.append(.init(title: "Keep the sound bar", detail: "It adds almost nothing.", saves: nil))
            }
        }
        if let g = gameMode {
            a.append(g > 0.004 ? .init(title: "Leave Game Mode on", detail: "It makes the TV process less.", saves: g)
                               : .init(title: "Game Mode makes no difference here", detail: "Use whichever picture you like.", saves: nil))
        }
        if let m = microphone, m > 0.008 {
            a.append(.init(title: "Use a wired microphone", detail: "Your microphone answers later than the Mac's own. That is typical of wireless ones.", saves: m))
        }
        if cable == nil, total > 0.05 {
            a.append(.init(title: "Skip the TV for sound", detail: "Run a cable from the interface's output to powered speakers or a sound bar's AUX input, and keep HDMI for the picture.", saves: nil))
        }
        if let rest = parts.last, rest.name.hasPrefix("TV"), rest.seconds > 0.03 {
            a.append(.init(title: "Turn off the TV's sound effects", detail: "Choose the Standard sound mode, and switch off voice enhancement, adaptive sound and surround.", saves: nil))
        }
        if a.isEmpty { a.append(.init(title: "Nothing to fix", detail: "This chain is already quick.", saves: nil)) }
        return a.sorted { ($0.saves ?? -1) > ($1.saves ?? -1) }
    }
}
