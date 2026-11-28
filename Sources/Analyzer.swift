import Foundation
import Accelerate
import os

/// Snapshot of the music right now. All values are normalized 0...1.
struct Levels: Equatable {
    var bass: Float = 0
    var mid: Float = 0
    var high: Float = 0
    var loudness: Float = 0
    /// Increments every time a beat (kick) is detected.
    var beatCount: Int = 0
    var silent = true
    /// Spectrum bars, low → high frequency, for the retro visualizer.
    var bands = [Float](repeating: 0, count: Levels.bandCount)
    static let bandCount = 16
}

/// FFT-based band splitter + beat detector. Fed from the audio thread, read from the main thread.
final class Analyzer {
    private let n = 2048
    private let log2n: vDSP_Length = 11
    private let hop = 512
    private let setup: FFTSetup
    private var window: [Float]
    private var ring: [Float]
    private var filled = 0
    private var sinceLast = 0

    private var real: [Float]
    private var imag: [Float]
    private var mags: [Float]
    private var frame: [Float]

    // Automatic gain: tracks recent peaks so quiet and loud songs both use the full range.
    private var peak = [Float](repeating: 1e-3, count: 4)
    private var smooth = [Float](repeating: 0, count: 4)
    private var bassAverage: Float = 0
    private var lastBeat = Date.distantPast
    private var bandLevels = [Float](repeating: 0, count: Levels.bandCount)
    private var bandPeak: Float = 1e-3

    /// 0...1, higher = more beats detected.
    var sensitivity: Float = 0.6

    private var lock = os_unfair_lock()
    private var _levels = Levels()
    var levels: Levels {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        return _levels
    }

    init() {
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        ring = [Float](repeating: 0, count: n)
        real = [Float](repeating: 0, count: n / 2)
        imag = [Float](repeating: 0, count: n / 2)
        mags = [Float](repeating: 0, count: n / 2)
        frame = [Float](repeating: 0, count: n)
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    func reset() {
        os_unfair_lock_lock(&lock); _levels = Levels(); os_unfair_lock_unlock(&lock)
    }

    func push(_ samples: UnsafeBufferPointer<Float>, sampleRate: Double) {
        for s in samples {
            ring[filled % n] = s
            filled += 1
            sinceLast += 1
            if sinceLast >= hop && filled >= n {
                sinceLast = 0
                analyze(sampleRate: sampleRate)
            }
        }
        if filled > n * 1000 { filled = filled % n + n } // keep the counter small
    }

    private func analyze(sampleRate: Double) {
        // Unroll the ring into chronological order and window it.
        let start = filled % n
        for i in 0..<n { frame[i] = ring[(start + i) % n] * window[i] }

        var rms: Float = 0
        vDSP_rmsqv(frame, 1, &rms, vDSP_Length(n))

        real.withUnsafeMutableBufferPointer { rp in
            imag.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                frame.withUnsafeBufferPointer { fp in
                    fp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &mags, 1, vDSP_Length(n / 2))
            }
        }

        let binHz = Float(sampleRate) / Float(n)
        func band(_ lo: Float, _ hi: Float) -> Float {
            let a = min(max(1, Int(lo / binHz)), n / 2 - 1), b = max(a, min(n / 2 - 1, Int(hi / binHz)))
            var sum: Float = 0
            vDSP_sve(Array(mags[a...b]), 1, &sum, vDSP_Length(b - a + 1))
            return sqrt(sum / Float(b - a + 1))
        }
        let raw: [Float] = [band(30, 150), band(150, 2000), band(2000, 12000), rms]

        var out = [Float](repeating: 0, count: 4)
        for i in 0..<4 {
            peak[i] = max(raw[i], peak[i] * 0.997, 1e-4)
            let v = min(raw[i] / peak[i], 1)
            // Fast attack, slower release, so lights snap on and fade off.
            smooth[i] += (v - smooth[i]) * (v > smooth[i] ? 0.6 : 0.18)
            out[i] = smooth[i]
        }

        // Spectrum bars: 16 log-spaced bands from 40 Hz to 16 kHz, on a 30 dB scale.
        let count = Levels.bandCount
        var rawBands = [Float](repeating: 0, count: count)
        var loudest: Float = 0
        for i in 0..<count {
            let lo = 40 * pow(400, Float(i) / Float(count))
            let hi = 40 * pow(400, Float(i + 1) / Float(count))
            // Tilt upward with frequency: music has far less energy up high, and flat bars look dead.
            rawBands[i] = band(lo, hi) * pow((lo + hi) / 200, 0.6)
            loudest = max(loudest, rawBands[i])
        }
        bandPeak = max(loudest, bandPeak * 0.999, 1e-4)
        for i in 0..<count {
            let db = 20 * log10(max(rawBands[i], 1e-9) / bandPeak)
            let v = min(max(1 + db / 30, 0), 1)
            // Jump up instantly, fall back gradually, like a real LED meter.
            bandLevels[i] = max(v, bandLevels[i] - 0.02)
        }

        let silent = rms < 2e-4
        let bassNow = raw[0] / peak[0]
        bassAverage += (bassNow - bassAverage) * 0.05
        let threshold = 1.15 + (1 - sensitivity) * 0.6
        var beat = false
        let now = Date()
        if !silent, bassNow > bassAverage * threshold, bassNow > 0.35, now.timeIntervalSince(lastBeat) > 0.18 {
            beat = true
            lastBeat = now
        }

        os_unfair_lock_lock(&lock)
        _levels.bass = silent ? 0 : out[0]
        _levels.mid = silent ? 0 : out[1]
        _levels.high = silent ? 0 : out[2]
        _levels.loudness = silent ? 0 : out[3]
        _levels.silent = silent
        _levels.bands = silent ? [Float](repeating: 0, count: count) : bandLevels
        if beat { _levels.beatCount &+= 1 }
        os_unfair_lock_unlock(&lock)
    }
}
