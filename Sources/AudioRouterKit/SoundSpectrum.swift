// Part of Live USB Audio, GPL-3.0-or-later. Added 2026-12-30.
import Accelerate
import Foundation

/// Short-time spectra on a musical (logarithmic) frequency scale, for display.
public final class SoundSpectrum {
    public static let bins = 128
    public static let lowest = 100.0, highest = 8000.0
    static let log2n = vDSP_Length(11), n = 2048

    private let fft = vDSP_create_fftsetup(SoundSpectrum.log2n, FFTRadix(kFFTRadix2))!
    private var re = [Float](repeating: 0, count: SoundSpectrum.n)
    private var im = [Float](repeating: 0, count: SoundSpectrum.n)

    /// Frequencies at the first and last bin.
    public let range: ClosedRange<Double>

    public init(range: ClosedRange<Double> = SoundSpectrum.lowest...SoundSpectrum.highest) { self.range = range }
    deinit { vDSP_destroy_fftsetup(fft) }

    public static func frequency(bin: Double) -> Double { lowest * pow(highest / lowest, bin / Double(bins)) }

    /// dB per bin; a full-scale sine reads 0.
    public func column(_ x: ArraySlice<Float>, rate: Double) -> [Float] {
        let n = Self.n, m = min(x.count, n)
        guard m > 1 else { return [Float](repeating: -140, count: Self.bins) }
        for i in 0..<n { im[i] = 0; re[i] = 0 }
        for (i, v) in x.prefix(m).enumerated() { re[i] = v * (0.5 - 0.5 * cos(2 * .pi * Float(i) / Float(m - 1))) }
        re.withUnsafeMutableBufferPointer { r in
            im.withUnsafeMutableBufferPointer { q in
                var c = DSPSplitComplex(realp: r.baseAddress!, imagp: q.baseAddress!)
                vDSP_fft_zip(fft, &c, 1, Self.log2n, FFTDirection(FFT_FORWARD))
            }
        }
        let scale = 4 / Float(m)
        return (0..<Self.bins).map { b in
            let ratio = range.upperBound / range.lowerBound, unit = range.lowerBound * Double(n) / rate
            let lo = unit * pow(ratio, Double(b) / Double(Self.bins)), hi = unit * pow(ratio, Double(b + 1) / Double(Self.bins))
            var p: Float = 0
            for k in Int(lo.rounded())...max(Int(lo.rounded()), Int(hi)) where k < n / 2 { p = max(p, re[k] * re[k] + im[k] * im[k]) }
            return 10 * log10(p * scale * scale + 1e-14)
        }
    }

    /// `count` columns covering 0..<seconds of `x`.
    public func columns(_ x: [Float], rate: Double, seconds: Double, count: Int, window: Double = 0.012) -> [[Float]] {
        let w = Int(window * rate)
        return (0..<count).map { c in
            let mid = Int(Double(c) / Double(count) * seconds * rate)
            let a = max(0, mid - w / 2), b = min(x.count, a + w)
            return column(a < b ? x[a..<b] : [], rate: rate)
        }
    }
}
