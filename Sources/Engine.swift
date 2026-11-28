import Foundation
import Combine

enum LightMode: String, CaseIterable, Identifiable {
    case pulse = "Pulse"
    case spectrum = "Spectrum"
    case beatHop = "Beat Hop"
    case visualizer = "Visualizer"
    var id: String { rawValue }
    var blurb: String {
        switch self {
        case .pulse: return "Brightness breathes with the bass while the color slowly drifts."
        case .spectrum: return "Color follows the sound: bass is red, vocals are green, highs are blue."
        case .beatHop: return "Every kick drum flashes and jumps to a new color."
        case .visualizer: return "Retro spectrum analyzer: the key columns become LED bars, bass on the left, treble on the right."
        }
    }
}

/// Ties audio → analysis → keyboard together and runs the lighting loop.
@MainActor
final class Engine: ObservableObject {
    static let shared = Engine()

    @Published var enabled = UserDefaults.standard.object(forKey: "enabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: "enabled"); enabled ? start() : stop() }
    }
    @Published var mode = LightMode(rawValue: UserDefaults.standard.string(forKey: "mode") ?? "") ?? .pulse {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "mode") }
    }
    @Published var sensitivity = UserDefaults.standard.object(forKey: "sensitivity") as? Double ?? 0.6 {
        didSet { UserDefaults.standard.set(sensitivity, forKey: "sensitivity"); analyzer.sensitivity = Float(sensitivity) }
    }
    @Published var maxBrightness = UserDefaults.standard.object(forKey: "maxBrightness") as? Double ?? 1.0 {
        didSet { UserDefaults.standard.set(maxBrightness, forKey: "maxBrightness") }
    }
    @Published var idleBrightness = UserDefaults.standard.object(forKey: "idleBrightness") as? Double ?? 0.12 {
        didSet { UserDefaults.standard.set(idleBrightness, forKey: "idleBrightness") }
    }

    @Published var theme = BarTheme(rawValue: UserDefaults.standard.string(forKey: "theme") ?? "") ?? .classic {
        didSet { UserDefaults.standard.set(theme.rawValue, forKey: "theme"); keyboard.theme = theme }
    }
    /// 0 = snappy (brightness tracks every hit), 1 = slow, gentle breathing.
    @Published var smoothness = UserDefaults.standard.object(forKey: "smoothness") as? Double ?? 0.35 {
        didSet { UserDefaults.standard.set(smoothness, forKey: "smoothness") }
    }
    /// Give the keyboard its normal lighting back after a few seconds of silence.
    @Published var restoreWhenQuiet = UserDefaults.standard.object(forKey: "restoreWhenQuiet") as? Bool ?? true {
        didSet { UserDefaults.standard.set(restoreWhenQuiet, forKey: "restoreWhenQuiet") }
    }

    @Published private(set) var keyboardName: String?
    /// Falling "peak cap" for each bar.
    @Published private(set) var peaks = [Float](repeating: 0, count: Levels.bandCount)
    /// True while music is stopped and the keyboard has its normal lighting back.
    @Published private(set) var resting = false
    @Published private(set) var audioError: String?
    @Published private(set) var meter = Levels()
    @Published private(set) var beatFlash: Double = 0
    @Published private(set) var currentHue: Double = 0
    /// False when Visualizer is picked but this keyboard can't draw bars (it falls back to Pulse).
    @Published private(set) var barsOnKeyboard = true

    private let keyboard = Keyboard()
    private let analyzer = Analyzer()
    private let tap = AudioTap()
    private var timer: Timer?

    // Lighting state
    private var hue: Double = 0
    private var flash: Double = 0
    private var lastBeat = 0
    private var frame = 0
    private var smoothLevel: Double = 0
    private var smoothBands = [Double](repeating: 0, count: Levels.bandCount)
    private var silentSince: Date? = .distantPast
    private var peakLevels = [Float](repeating: 0, count: Levels.bandCount)
    private var peakSetAt = [Date](repeating: .distantPast, count: Levels.bandCount)
    private let quietDelay: TimeInterval = 5

    private init() {
        analyzer.sensitivity = Float(sensitivity)
        keyboard.theme = theme
        tap.onSamples = { [analyzer] samples, rate in analyzer.push(samples, sampleRate: rate) }
        tap.onRestartFailed = { [weak self] error in
            Task { @MainActor in self?.audioError = error.localizedDescription }
        }
        keyboard.onConnectionChange = { [weak self] name in
            Task { @MainActor in self?.keyboardName = name }
        }
        keyboardName = keyboard.name
        if enabled { start() }
    }

    var isRunning: Bool { timer != nil }

    func start() {
        guard timer == nil else { return }
        do {
            try tap.start()
            audioError = nil
        } catch {
            audioError = error.localizedDescription
            klog("ERROR audio capture did not start: \(error.localizedDescription)")
        }
        lastBeat = analyzer.levels.beatCount
        silentSince = .distantPast // don't touch the keyboard until there's actually music
        let t = Timer(timeInterval: 1.0 / 40.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        tap.stop()
        analyzer.reset()
        keyboard.restore()
        meter = Levels()
        peaks = [Float](repeating: 0, count: Levels.bandCount)
        peakLevels = peaks
        resting = false
    }

    /// Called when the app quits.
    func shutdown() {
        stop()
    }

    private func tick() {
        var lv = analyzer.levels
        if UserDefaults.standard.bool(forKey: "debugSilent") { // testing aid: pretend nothing is playing
            let beats = lv.beatCount
            lv = Levels(); lv.beatCount = beats
        }
        frame += 1

        // Smoothness for the Visualizer: bars glide up and down instead of snapping,
        // which calms the flicker of keys switching on and off. At 0 this is the raw response.
        if mode == .visualizer {
            for i in 0..<Levels.bandCount {
                let target = Double(lv.bands[i])
                let ease = target > smoothBands[i] ? pow(0.10, smoothness) : pow(0.05, smoothness)
                smoothBands[i] += (target - smoothBands[i]) * ease
                lv.bands[i] = Float(smoothBands[i])
            }
        }

        let beat = lv.beatCount != lastBeat
        lastBeat = lv.beatCount

        // Peak caps: hold at the top for a moment, then fall.
        let now = Date()
        for i in 0..<Levels.bandCount {
            let v = lv.bands[i]
            if v >= peakLevels[i] {
                peakLevels[i] = v; peakSetAt[i] = now
            } else if now.timeIntervalSince(peakSetAt[i]) > 0.45 {
                peakLevels[i] = max(v, peakLevels[i] - 0.03)
            }
        }

        if frame % 40 == 0, UserDefaults.standard.bool(forKey: "debug") {
            klog(String(format: "silent=%d resting=%d loud=%.2f bands=%@", lv.silent ? 1 : 0, resting ? 1 : 0, lv.loudness,
                        lv.bands.map { String(Int($0 * 6 + 0.5)) }.joined()))
        }

        // No music for a while → hand the keyboard its normal lighting back until it starts again.
        if lv.silent { if silentSince == nil { silentSince = now } } else { silentSince = nil }
        if restoreWhenQuiet, let since = silentSince, now.timeIntervalSince(since) > quietDelay {
            if !resting { resting = true; keyboard.restore() }
            publishMeter(lv)
            return
        }
        if resting { resting = false }

        let lo = idleBrightness
        let hi = max(maxBrightness, lo)
        var level: Double
        var saturation: Double = 1

        if mode == .visualizer {
            let ok = keyboard.showBars(lv.bands, peaks: peakLevels,
                                       brightness: UInt8(min(max(hi * 255, 0), 255)))
            if ok != barsOnKeyboard { barsOnKeyboard = ok }
            if ok {
                if beat { flash = 1 }
                flash *= 0.86
                publishMeter(lv)
                return
            }
        } else if !barsOnKeyboard {
            barsOnKeyboard = true
        }

        switch mode {
        case .pulse, .visualizer:
            if beat { flash = 1 }
            flash *= 0.86
            hue += 0.25 + Double(lv.high) * 0.6
            let energy = Double(lv.bass) * 0.75 + Double(lv.loudness) * 0.25
            level = max(pow(energy, 1.4), flash * 0.9)

        case .spectrum:
            if beat { flash = 1 }
            flash *= 0.8
            let b = Double(lv.bass), m = Double(lv.mid), h = Double(lv.high)
            let total = b + m + h
            if total > 0.05 {
                // Weighted color: bass→red (0), mid→green (85), high→blue (170)
                let target = (m * 85 + h * 170) / total
                hue += (target - hue) * 0.15
            }
            saturation = 0.85 + 0.15 * (1 - flash) // whiten slightly on hits
            level = max(pow(Double(lv.loudness), 1.2), flash * 0.8)

        case .beatHop:
            if beat {
                flash = 1
                hue += 256 * 0.381966 // golden-ratio hop = always a clearly different color
            }
            flash *= 0.9
            level = max(flash, Double(lv.bass) * 0.35)
        }

        hue = hue.truncatingRemainder(dividingBy: 256)
        if hue < 0 { hue += 256 }

        // Smoothness: ease toward the target instead of jumping. Rising is quicker than falling,
        // like a breath in and a slow breath out. At 0 this is the raw, snappy response.
        let target = lv.silent ? 0 : min(max(level, 0), 1)
        let ease = target > smoothLevel ? pow(0.08, smoothness) : pow(0.03, smoothness)
        smoothLevel += (target - smoothLevel) * ease
        let brightness = lo + (hi - lo) * smoothLevel
        keyboard.show(brightness: UInt8(min(max(brightness * 255, 0), 255)),
                      hue: UInt8(hue) ,
                      saturation: UInt8(min(max(saturation * 255, 0), 255)))

        if frame % 20 == 0, UserDefaults.standard.bool(forKey: "debug") {
            klog(String(format: "levels bass=%.2f mid=%.2f high=%.2f loud=%.2f beats=%d silent=%d bright=%.2f", lv.bass, lv.mid, lv.high, lv.loudness, lv.beatCount, lv.silent ? 1 : 0, brightness))
        }

        // Update the menu's live meter at ~20 fps (keeps SwiftUI cheap).
        publishMeter(lv)
    }

    private func publishMeter(_ lv: Levels) {
        guard frame % 2 == 0 else { return }
        meter = lv
        peaks = peakLevels
        beatFlash = flash
        currentHue = hue / 256
    }
}
