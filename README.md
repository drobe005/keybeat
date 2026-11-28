# KeyBeat

A macOS menu-bar app that makes a Keychron keyboard's RGB lighting react to whatever your Mac is playing. Works on stock firmware: nothing is flashed and nothing is saved to the keyboard.

## Modes

- **Pulse** – brightness breathes with the bass while the colour slowly drifts.
- **Spectrum** – colour follows the sound: bass is red, vocals green, highs blue.
- **Beat Hop** – every kick drum flashes and jumps to a new colour.
- **Visualizer** – retro spectrum analyzer on the keys: 16 key columns become LED bars with falling peak caps. Colour themes: Classic, Rainbow, Fire, Ice, Neon.

After a few seconds of silence the keyboard goes back to its normal lighting, and KeyBeat takes over again when music starts. Quitting (or even force-quitting) restores the original lighting.

## Requirements

- macOS 14.2 or later (uses Core Audio process taps to hear system audio; no virtual audio driver)
- Xcode command-line tools (`swiftc`)
- A Keychron keyboard with QMK/VIA-based firmware, connected by **USB cable** (lighting control is not available over Bluetooth)
- Pulse, Spectrum and Beat Hop should work on any such Keychron board. **Visualizer is only mapped for the K2 HE (ANSI)**; other boards fall back to Pulse.

## Build

```bash
./build.sh            # build KeyBeat.app here
./build.sh install    # build, copy to /Applications and launch
```

On first launch macOS asks for permission to record system audio. Audio is analysed on-device and never leaves the Mac.

## How it works

| File | Role |
| --- | --- |
| `Sources/AudioTap.swift` | Captures system audio with a Core Audio process tap |
| `Sources/Analyzer.swift` | FFT, bass/mid/high levels, 16-band spectrum, beat detection |
| `Sources/Keyboard.swift` | Talks to the keyboard over VIA raw HID (usage page `0xFF60`) |
| `Sources/KeyLayout.swift` | Physical LED positions for the K2 HE |
| `Sources/BarTheme.swift` | Visualizer colour themes |
| `Sources/Engine.swift` | Lighting loop and modes |
| `Sources/App.swift` | Menu-bar UI |

Whole-keyboard modes use the standard VIA lighting commands (`0x07`, RGB matrix channel). The Visualizer uses Keychron's own per-key and mixed-RGB commands (`0xA8`): each key gets a fixed colour, and every frame the app only tells the keyboard which keys are lit. None of these commands write to the keyboard's memory, so unplugging it always brings back the saved lighting.

## Known limits

- Per-key brightness is ignored by the stock firmware, so keys are either on or off.
- If you press save in Keychron Launcher while the Visualizer is running, its key colours could be stored on the keyboard.
- Debug log: `~/Library/Logs/KeyBeat.log` (`defaults write local.keybeat debug -bool true` for per-second levels).
