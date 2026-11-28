import Foundation
import IOKit.hid

/// Talks to a Keychron keyboard over its VIA raw-HID interface (usage page 0xFF60, usage 0x61) —
/// the same channel Keychron Launcher uses. Every change uses VIA's "set value" command, which does
/// NOT save to the keyboard's memory, so unplugging the keyboard always brings back your normal lighting.
final class Keyboard {
    struct Lighting: Equatable {
        var brightness: UInt8 = 0
        var effect: UInt8 = 0
        var speed: UInt8 = 0
        var hue: UInt8 = 0
        var sat: UInt8 = 0
    }

    private enum Cmd {
        static let getValue: UInt8 = 0x08
        static let setValue: UInt8 = 0x07
        static let rgbMatrixChannel: UInt8 = 0x03
        static let brightness: UInt8 = 0x01
        static let effect: UInt8 = 0x02
        static let speed: UInt8 = 0x03
        static let color: UInt8 = 0x04
        static let solidColorEffect: UInt8 = 0x01
    }

    /// Called on the main thread when a keyboard connects (name) or disconnects (nil).
    var onConnectionChange: ((String?) -> Void)?

    private let manager: IOHIDManager
    private(set) var device: IOHIDDevice?
    private(set) var name: String?
    private let inputBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 32)

    /// The lighting the keyboard had before we touched it, so it can be put back.
    private(set) var original: Lighting?
    private var partial = Lighting()
    private var received = Set<UInt8>()

    private var takenOver = false
    private var sentBrightness: Int = -1
    private var sentHue: Int = -1
    private var sentSat: Int = -1

    var isReady: Bool { device != nil && original != nil }

    // Per-key bars (Keychron's own 0xA8 lighting commands — what Launcher's "Per-key RGB" and "Mixed RGB" use)
    private enum KC {
        static let rgb: UInt8 = 0xA8
        static let getLedCount: UInt8 = 0x05
        static let getType: UInt8 = 0x07, setType: UInt8 = 0x08
        static let getColors: UInt8 = 0x09, setColors: UInt8 = 0x0A
        static let getRegions: UInt8 = 0x0C, setRegions: UInt8 = 0x0D
        static let getEffects: UInt8 = 0x0E, setEffects: UInt8 = 0x0F
        static let reactiveEffect: UInt8 = 18   // keys stay dark, flash when typed
        static let perKeyEffect: UInt8 = 23
        static let mixedEffect: UInt8 = 24
    }
    /// True once we know this keyboard can draw bars and we've backed up its per-key settings.
    private(set) var supportsBars = false
    private var pending: [[UInt8]] = []          // backup requests still waiting for an answer
    private var restorePackets: [[UInt8]] = []   // commands that put the per-key settings back
    private var barsActive = false
    private var barsUsed = false
    private var sentRegions: [UInt8] = []
    private var failedWrites = 0
    private var lastWriteErrorLog = Date.distantPast
    /// Colour scheme for the bars. Changing it repaints the keys on the next frame.
    var theme: BarTheme = .classic { didSet { if theme != oldValue { barsActive = false } } }

    init() {
        manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let match: [String: Any] = [
            kIOHIDVendorIDKey: 0x3434,          // Keychron
            kIOHIDPrimaryUsagePageKey: 0xFF60,  // VIA raw HID
            kIOHIDPrimaryUsageKey: 0x61,
        ]
        IOHIDManagerSetDeviceMatching(manager, match as CFDictionary)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { ctx, _, _, dev in
            Unmanaged<Keyboard>.fromOpaque(ctx!).takeUnretainedValue().attach(dev)
        }, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { ctx, _, _, dev in
            Unmanaged<Keyboard>.fromOpaque(ctx!).takeUnretainedValue().detach(dev)
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let opened = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if opened != kIOReturnSuccess {
            klog(String(format: "ERROR could not open the keyboard connection (IOReturn 0x%08x)", UInt32(bitPattern: opened)))
        }
    }

    private func attach(_ dev: IOHIDDevice) {
        guard device == nil else { return }
        device = dev
        name = IOHIDDeviceGetProperty(dev, kIOHIDProductKey as CFString) as? String ?? "Keychron keyboard"
        original = nil
        received = []
        takenOver = false
        supportsBars = false; pending = []; restorePackets = []; barsActive = false; barsUsed = false
        IOHIDDeviceRegisterInputReportCallback(dev, inputBuffer, 32, { ctx, _, _, _, _, report, length in
            let me = Unmanaged<Keyboard>.fromOpaque(ctx!).takeUnretainedValue()
            me.handleResponse(Array(UnsafeBufferPointer(start: report, count: length)))
        }, Unmanaged.passUnretained(self).toOpaque())
        klog("connected \(name ?? "?")")
        if let saved = Self.savedOriginal() {
            // A previous run was killed before it could restore; trust what it saved, not the
            // half-changed state the keyboard is in now.
            original = saved
            takenOver = true
            klog("using saved original lighting \(saved)")
            if let packets = Self.savedRestorePackets() {
                restorePackets = packets
                supportsBars = true
                barsUsed = true
            } else {
                send([KC.rgb, KC.getLedCount])
            }
        } else {
            send([KC.rgb, KC.getLedCount])
            // Ask for the current lighting so we can restore it later.
            for id in [Cmd.brightness, Cmd.effect, Cmd.speed, Cmd.color] {
                send([Cmd.getValue, Cmd.rgbMatrixChannel, id])
            }
        }
        onConnectionChange?(name)
        // The keyboard should answer within milliseconds. If it has not, say so.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.device == dev else { return }
            if self.original == nil {
                klog("ERROR keyboard did not report its current lighting; the app will not change it")
            }
            if !self.pending.isEmpty {
                klog("ERROR keyboard did not answer \(self.pending.count) per-key backup requests")
            }
        }
    }

    private func detach(_ dev: IOHIDDevice) {
        guard dev == device else { return }
        klog("disconnected")
        device = nil
        name = nil
        original = nil
        takenOver = false
        supportsBars = false
        onConnectionChange?(nil)
    }

    /// Answers to the 0xA8 commands: first the LED count, then the backup of the per-key settings.
    private func handleKeychronResponse(_ r: [UInt8]) {
        if r[1] == KC.getLedCount, pending.isEmpty, !supportsBars {
            guard Int(r[3]) == KeyLayout.ledCount, (name ?? "").contains("K2 HE") else {
                klog("per-key bars not available for this keyboard (\(r[3]) LEDs)")
                return
            }
            pending.append([KC.rgb, KC.getType])
            for start in stride(from: 0, to: KeyLayout.ledCount, by: 9) {
                pending.append([KC.rgb, KC.getColors, UInt8(start), UInt8(min(9, KeyLayout.ledCount - start))])
            }
            for start in stride(from: 0, to: KeyLayout.ledCount, by: 28) {
                pending.append([KC.rgb, KC.getRegions, UInt8(start), UInt8(min(28, KeyLayout.ledCount - start))])
            }
            for region: UInt8 in 0..<2 {
                pending.append([KC.rgb, KC.getEffects, region, 0, 3])
                pending.append([KC.rgb, KC.getEffects, region, 3, 2])
            }
            pending.forEach { send($0) }
            return
        }
        guard let req = pending.first, req[1] == r[1] else { return }
        pending.removeFirst()
        switch req[1] {
        case KC.getType:
            restorePackets.append([KC.rgb, KC.setType, r[3]])
        case KC.getColors:
            restorePackets.append([KC.rgb, KC.setColors, req[2], req[3]] + r[3..<(3 + Int(req[3]) * 3)])
        case KC.getRegions:
            restorePackets.append([KC.rgb, KC.setRegions, req[2], req[3]] + r[3..<(3 + Int(req[3]))])
        case KC.getEffects:
            restorePackets.append([KC.rgb, KC.setEffects, req[2], req[3], req[4]] + r[3..<(3 + Int(req[4]) * 8)])
        default: break
        }
        if pending.isEmpty {
            supportsBars = true
            klog("per-key bars available; backed up per-key settings (\(restorePackets.count) packets)")
        }
    }

    private func handleResponse(_ r: [UInt8]) {
        if r.count >= 32, r[0] == KC.rgb { handleKeychronResponse(r); return }
        guard original == nil, r.count >= 5, r[0] == Cmd.getValue, r[1] == Cmd.rgbMatrixChannel else { return }
        switch r[2] {
        case Cmd.brightness: partial.brightness = r[3]
        case Cmd.effect: partial.effect = r[3]
        case Cmd.speed: partial.speed = r[3]
        case Cmd.color: partial.hue = r[3]; partial.sat = r[4]
        default: return
        }
        received.insert(r[2])
        if received.count == 4 {
            original = partial
            klog("saved original lighting \(partial)")
        }
    }

    @discardableResult
    private func send(_ bytes: [UInt8]) -> Bool {
        guard let device else { return false }
        var report = [UInt8](repeating: 0, count: 32)
        for (i, b) in bytes.enumerated() { report[i] = b }
        let result = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, 0, &report, 32)
        if result == kIOReturnSuccess {
            if failedWrites > 0 {
                klog("keyboard writes working again after \(failedWrites) failed")
                failedWrites = 0
            }
            return true
        }
        // Frames go out 40 times a second, so report the first failure and then at most every 5 seconds.
        failedWrites += 1
        let now = Date()
        if failedWrites == 1 || now.timeIntervalSince(lastWriteErrorLog) > 5 {
            lastWriteErrorLog = now
            let command = bytes.prefix(2).map { String(format: "%02x", $0) }.joined(separator: " ")
            klog(String(format: "ERROR keyboard write failed (IOReturn 0x%08x, command %@, %d failed so far)",
                        UInt32(bitPattern: result), command, failedWrites))
        }
        return false
    }

    /// Push one frame of lighting. Only sends what actually changed.
    func show(brightness: UInt8, hue: UInt8, saturation: UInt8) {
        guard isReady else { return }
        takeOverIfNeeded()
        if barsActive { barsActive = false; sentBrightness = -1; sentHue = -1 }
        if sentBrightness < 0 {
            send([Cmd.setValue, Cmd.rgbMatrixChannel, Cmd.effect, Cmd.solidColorEffect])
        }
        if Int(hue) != sentHue || Int(saturation) != sentSat {
            send([Cmd.setValue, Cmd.rgbMatrixChannel, Cmd.color, hue, saturation])
            sentHue = Int(hue); sentSat = Int(saturation)
        }
        if Int(brightness) != sentBrightness { // every step, so slow fades don't look stepped
            send([Cmd.setValue, Cmd.rgbMatrixChannel, Cmd.brightness, brightness])
            sentBrightness = Int(brightness)
        }
    }

    private func takeOverIfNeeded() {
        guard !takenOver, let o = original else { return }
        Self.saveOriginal(o)
        takenOver = true
        sentBrightness = -1; sentHue = -1; sentSat = -1
    }

    /// Draw spectrum bars on the keys: each of the 16 key columns is a bar, rows are the LED segments.
    /// `bands` are 0...1, low → high frequency. Returns false if this keyboard can't do it.
    func showBars(_ bands: [Float], peaks: [Float], brightness: UInt8) -> Bool {
        guard isReady, supportsBars, bands.count == KeyLayout.bandCount, peaks.count == bands.count else { return false }
        takeOverIfNeeded()
        if !barsActive {
            if !barsUsed { Self.saveRestorePackets(restorePackets); barsUsed = true }
            // 1. Paint every key its fixed meter color (green at the bottom, red at the top).
            send([KC.rgb, KC.setType, 0])
            for start in stride(from: 0, to: KeyLayout.ledCount, by: 9) {
                let n = min(9, KeyLayout.ledCount - start)
                var packet: [UInt8] = [KC.rgb, KC.setColors, UInt8(start), UInt8(n)]
                for led in start..<(start + n) {
                    let c = theme.color(row: KeyLayout.keys[led].row, band: KeyLayout.keys[led].band)
                    packet += [c.hue, c.sat, 255]
                }
                send(packet)
            }
            // 2. Two groups of keys: group 0 shows its color, group 1 stays dark (and flashes white when typed).
            let time: [UInt8] = [0x88, 0x13, 0, 0]
            let none = [UInt8](repeating: 0, count: 8)
            send([KC.rgb, KC.setEffects, 0, 0, 3] + [KC.perKeyEffect, 0, 255, 127] + time + none + none)
            send([KC.rgb, KC.setEffects, 0, 3, 2] + none + none)
            if let u = theme.unlit {
                send([KC.rgb, KC.setEffects, 1, 0, 3] + [Cmd.solidColorEffect, u.hue, u.sat, 127] + time + none + none)
            } else {
                send([KC.rgb, KC.setEffects, 1, 0, 3] + [KC.reactiveEffect, 0, 0, 255] + time + none + none)
            }
            send([KC.rgb, KC.setEffects, 1, 3, 2] + none + none)
            sentRegions = []
            send([Cmd.setValue, Cmd.rgbMatrixChannel, Cmd.effect, KC.mixedEffect])
            barsActive = true
            sentBrightness = -1
        }

        // 3. Each frame, just say which keys are lit.
        let segments = bands.map { Int(($0 * Float(KeyLayout.rows)).rounded()) }
        // Peak cap: one key that hangs at the highest point a bar recently reached.
        let caps = peaks.map { Int(($0 * Float(KeyLayout.rows)).rounded()) }
        let spaceLit = KeyLayout.spaceBands.contains { segments[$0] >= 1 || caps[$0] == 1 }
        var regions = [UInt8](repeating: 1, count: KeyLayout.ledCount)
        for (i, key) in KeyLayout.keys.enumerated() {
            let height = KeyLayout.rows - key.row
            let lit = i == KeyLayout.spaceIndex ? spaceLit : (segments[key.band] >= height || caps[key.band] == height)
            regions[i] = lit ? 0 : 1
        }
        for start in stride(from: 0, to: KeyLayout.ledCount, by: 28) {
            let end = min(start + 28, KeyLayout.ledCount)
            if sentRegions.count == regions.count, sentRegions[start..<end] == regions[start..<end] { continue }
            send([KC.rgb, KC.setRegions, UInt8(start), UInt8(end - start)] + regions[start..<end])
        }
        sentRegions = regions

        if abs(Int(brightness) - sentBrightness) >= 2 {
            send([Cmd.setValue, Cmd.rgbMatrixChannel, Cmd.brightness, brightness])
            sentBrightness = Int(brightness)
        }
        return true
    }

    /// Put the keyboard back exactly how it was.
    func restore() {
        guard takenOver, let o = original else { return }
        if barsUsed { restorePackets.forEach { send($0) } }
        barsActive = false
        barsUsed = false
        send([Cmd.setValue, Cmd.rgbMatrixChannel, Cmd.effect, o.effect])
        send([Cmd.setValue, Cmd.rgbMatrixChannel, Cmd.speed, o.speed])
        send([Cmd.setValue, Cmd.rgbMatrixChannel, Cmd.color, o.hue, o.sat])
        send([Cmd.setValue, Cmd.rgbMatrixChannel, Cmd.brightness, o.brightness])
        takenOver = false
        sentBrightness = -1
        Self.clearSavedOriginal()
        klog("restored original lighting \(o)")
    }

    // MARK: Crash-safe memory of the original lighting

    private static let savedKey = "originalLighting"

    private static func saveOriginal(_ o: Lighting) {
        UserDefaults.standard.set([o.brightness, o.effect, o.speed, o.hue, o.sat].map(Int.init), forKey: savedKey)
    }

    private static func savedOriginal() -> Lighting? {
        guard let a = UserDefaults.standard.array(forKey: savedKey) as? [Int], a.count == 5 else { return nil }
        let b = a.map { UInt8(clamping: $0) }
        return Lighting(brightness: b[0], effect: b[1], speed: b[2], hue: b[3], sat: b[4])
    }

    private static func clearSavedOriginal() {
        UserDefaults.standard.removeObject(forKey: savedKey)
        UserDefaults.standard.removeObject(forKey: savedPacketsKey)
    }

    private static let savedPacketsKey = "originalPerKeyPackets"

    private static func saveRestorePackets(_ packets: [[UInt8]]) {
        UserDefaults.standard.set(packets.map { $0.map(Int.init) }, forKey: savedPacketsKey)
    }

    private static func savedRestorePackets() -> [[UInt8]]? {
        guard let a = UserDefaults.standard.array(forKey: savedPacketsKey) as? [[Int]], !a.isEmpty else { return nil }
        return a.map { $0.map { UInt8(clamping: $0) } }
    }
}
