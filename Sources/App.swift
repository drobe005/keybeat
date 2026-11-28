import SwiftUI
import AppKit
import ServiceManagement

@main
struct KeyBeatApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var engine = Engine.shared

    var body: some Scene {
        MenuBarExtra {
            ControlPanel().environmentObject(engine)
        } label: {
            Image(systemName: engine.enabled ? "waveform" : "keyboard")
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = Engine.shared
        // Restore lighting on Ctrl-C / `kill` / logout too, not just the Quit button.
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler {
                MainActor.assumeIsolated { Engine.shared.shutdown() }
                exit(0)
            }
            src.resume()
            signalSources.append(src)
        }
    }
    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { Engine.shared.shutdown() }
    }
}

struct ControlPanel: View {
    @EnvironmentObject var engine: Engine

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("KeyBeat").font(.headline)
                Spacer()
                Toggle("", isOn: later($engine.enabled)).toggleStyle(.switch).labelsHidden()
            }

            status

            SpectrumMeter(bands: engine.meter.bands, peaks: engine.peaks,
                          theme: engine.mode == .visualizer ? engine.theme : .classic)
                .frame(height: 84)

            VStack(alignment: .leading, spacing: 6) {
                Picker("Mode", selection: later($engine.mode)) {
                    ForEach(LightMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text(engine.mode.blurb).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if engine.mode == .visualizer && !engine.barsOnKeyboard && engine.keyboardName != nil {
                    Text("This keyboard can't show bars on its keys, so it's pulsing instead.")
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if engine.mode == .visualizer {
                Picker("Colours", selection: later($engine.theme)) {
                    ForEach(BarTheme.allCases) { Text($0.rawValue).tag($0) }
                }
            }

            slider("Smoothness", value: $engine.smoothness)
            slider("Beat sensitivity", value: $engine.sensitivity)
            slider("Max brightness", value: $engine.maxBrightness)
            slider("Brightness when quiet", value: $engine.idleBrightness, range: 0...0.6)

            Toggle("Normal lighting when music stops", isOn: later($engine.restoreWhenQuiet))
            Toggle("Start at login", isOn: Binding(get: { startsAtLogin }, set: setStartAtLogin))
            if let loginError {
                Text(loginError).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }

            Divider()
            HStack {
                Text("Turning KeyBeat off restores your normal lighting.")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(16)
        .frame(width: 380)
    }

    @State private var startsAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    private func setStartAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = Bundle.main.bundlePath.hasPrefix("/Applications")
                ? "Couldn't change the login setting: \(error.localizedDescription)"
                : "Move KeyBeat to the Applications folder first (run ./build.sh install)."
        }
        startsAtLogin = SMAppService.mainApp.status == .enabled
    }

    @ViewBuilder private var status: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(engine.keyboardName ?? "Keyboard not found. Plug it in with the USB cable.",
                  systemImage: engine.keyboardName == nil ? "exclamationmark.triangle" : "keyboard")
                .foregroundStyle(engine.keyboardName == nil ? .orange : .primary)
            if let err = engine.audioError {
                Label("Can't hear audio: \(err). Allow KeyBeat under System Settings › Privacy & Security › Screen & System Audio Recording.",
                      systemImage: "speaker.slash")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else if engine.enabled && engine.resting {
                Label("No music playing. Keyboard is on its normal lighting.", systemImage: "moon.zzz").foregroundStyle(.secondary)
            } else if engine.enabled && engine.meter.silent {
                Label("Waiting for music…", systemImage: "music.note").foregroundStyle(.secondary)
            }
        }
        .font(.callout)
    }

    /// Switches and pickers report a new value while SwiftUI is still updating the view. Writing it to
    /// the engine at that moment makes SwiftUI log "Publishing changes from within view updates", so
    /// the write waits for the update to finish.
    private func later<T>(_ binding: Binding<T>) -> Binding<T> {
        Binding(get: { binding.wrappedValue },
                set: { value in DispatchQueue.main.async { binding.wrappedValue = value } })
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double> = 0...1) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.callout)
                Spacer()
                Text("\(Int(value.wrappedValue * 100))%").font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
        }
    }
}

/// 80s hi-fi style LED spectrum analyzer: segmented bars, green → yellow → red, with falling peak caps.
struct SpectrumMeter: View {
    let bands: [Float]
    let peaks: [Float]
    let theme: BarTheme
    private let segments = 12

    var body: some View {
        Canvas { ctx, size in
            let gap: CGFloat = 2
            let inset: CGFloat = 6
            let colW = (size.width - inset * 2 - gap * CGFloat(bands.count - 1)) / CGFloat(bands.count)
            let segH = (size.height - inset * 2 - gap * CGFloat(segments - 1)) / CGFloat(segments)
            for (b, level) in bands.enumerated() {
                let lit = Int((level * Float(segments)).rounded())
                let peak = Int((peaks[b] * Float(segments)).rounded())
                for s in 0..<segments {
                    let rect = CGRect(x: inset + CGFloat(b) * (colW + gap),
                                      y: size.height - inset - CGFloat(s + 1) * segH - CGFloat(s) * gap,
                                      width: colW, height: segH)
                    let on = s < lit || (s == peak - 1 && peak > 0)
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 1),
                             with: .color(color(for: s, band: b).opacity(on ? 1 : 0.13)))
                }
            }
        }
        .background(Color.black, in: RoundedRectangle(cornerRadius: 8))
    }

    private func color(for segment: Int, band: Int) -> Color {
        let f = Double(segment) / Double(segments - 1)
        if theme != .classic {
            // Mirror what the keys show: map this segment onto the keyboard's 6 rows.
            let row = (KeyLayout.rows - 1) - min(KeyLayout.rows - 1, segment * KeyLayout.rows / segments)
            let c = theme.color(row: row, band: band)
            return Color(hue: Double(c.hue) / 255, saturation: Double(c.sat) / 255, brightness: 1)
        }
        if f > 0.85 { return Color(red: 1.0, green: 0.25, blue: 0.2) }
        if f > 0.62 { return Color(red: 1.0, green: 0.78, blue: 0.2) }
        return Color(red: 0.35, green: 0.9, blue: 0.3)
    }
}
