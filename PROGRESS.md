# KeyBeat: project log

Running record of what this project is, what has been done, and what is still open. Newest entries go at the top of the Progress section.

## Project

- **What:** macOS menu-bar app that makes a Keychron keyboard's RGB lighting react to whatever the Mac is playing.
- **Keyboard:** Keychron K2 HE (ANSI), stock firmware. Nothing is flashed and nothing is saved to the keyboard.
- **Connection:** USB cable only. Keychron does not accept lighting control over Bluetooth.
- **Stack:** Swift, SwiftUI menu-bar app, Core Audio process tap, Accelerate FFT, IOKit HID. No dependencies.
- **Repo:** https://github.com/drobe005/keybeat (private)
- **Local folder:** `~/Documents/Development/KeyBeat`
- **Installed app:** `/Applications/KeyBeat.app`
- **Build:** `./build.sh` to build, `./build.sh install` to build, copy to Applications and launch.
- **Notion:** logged in the Handoff log under Claude Brain (2026-11-27).

## Status

Working and installed. All four modes run on the keyboard. The open items below are what is left to check.

## Progress

### 2026-11-28

**Error logging**
- Prompted by a friend asking whether the log had been checked for errors. The log was clean, but most failures were never written to it.
- Now logged with an `ERROR` prefix: failed keyboard writes (first failure, then at most every 5 seconds, plus a line when writes recover), failing to open the keyboard connection, the keyboard not answering the lighting or per-key backup requests within 3 seconds, audio capture failing to start, and the audio tap failing to restart after an output device change (also shown in the menu).
- Log lines now carry the date. The log rolls over to `KeyBeat.log.1` at 1 MB.
- The error paths have not been triggered on purpose. Normal start-up logs no errors.

**macOS system log check**
- Searched the macOS system log (what Console shows) for KeyBeat over 6 hours. No crashes, no audio or keyboard errors.
- One finding from our own code: SwiftUI logged "Publishing changes from within view updates" 10 times when menu controls were used. The switches and pickers now write their value after the view update finishes. Not yet confirmed by using the menu and rechecking.
- Everything else is logged by macOS for most menu-bar apps (FrontBoard scene messages, Biome "not properly entitled", Core Audio "AddInstanceForFactory", an AppKit layout warning). Six AppKit lines are redacted by macOS and could not be read.
- Check again with `/usr/bin/log show --last 1h --predicate 'process == "KeyBeat" AND messageType >= 16'`.

### 2026-11-27

**Smoothness setting**
- New Smoothness slider for Pulse, Spectrum and Beat Hop. Brightness eases toward the music instead of jumping, rising faster than it falls. At 0 it is the original snappy response, at 100 it is a slow breathing effect.
- Smoothness also applies to the Visualizer: bars glide up and down instead of snapping, which calms key flicker.
- Brightness now updates on every step so slow fades do not look stepped.

**Moved and published**
- Project moved to `~/Documents/Development/KeyBeat` and reconnected to the GitHub repo.
- Private GitHub repo created and first commit pushed. README and .gitignore added.
- Session logged in the Notion Handoff log.

**Improvements round**
- Normal lighting comes back after 5 seconds of silence and the app takes over again when music starts. Toggle in the menu. Tested with simulated silence.
- `./build.sh install` copies the app to Applications. Now signed with the Apple Development certificate so the audio permission survives rebuilds.
- Start at login toggle added to the menu.
- Peak caps on the keys: the highest recent key of each bar hangs for about half a second, then falls. The menu meter uses the same peaks.
- Colour themes for the Visualizer: Classic, Rainbow, Fire, Ice, Neon. Neon keeps unlit keys glowing blue so the board is usable in the dark.

**Visualizer mode**
- Found that the stock firmware accepts Keychron's per-key and Mixed RGB commands (`0xA8`), so spectrum bars on the keys work without flashing.
- 16 key columns act as bars, 6 rows as segments. Bass on the left, treble on the right.
- Each key gets a fixed colour once. Every frame the app only tells the keyboard which keys are lit.
- Menu meter replaced with a retro 16-band LED analyzer.
- Per-key colours and Mixed RGB settings are backed up at connect and restored on quit. Verified by reading the keyboard state back.

**First version**
- Audio capture with a Core Audio process tap. No virtual audio driver.
- FFT analysis: bass, mid, high levels, loudness, beat detection.
- Lighting over VIA raw HID (usage page `0xFF60`), VIA protocol v12.
- Modes: Pulse, Spectrum, Beat Hop. Sliders for beat sensitivity, max brightness, brightness when quiet.
- Original lighting saved at connect and restored on toggle off, quit, kill, and after a force quit (crash-safe copy in app preferences).

## Open items

- [ ] Try the Start at login toggle. It has not been clicked yet.
- [ ] Check each colour theme and the peak caps by eye. They were verified from keyboard state, not seen.
- [ ] Test sleep and wake.
- [ ] Test switching audio output (for example to headphones) mid-song.
- [ ] Test switching the keyboard to Bluetooth while the app runs.
- [ ] Add KeyBeat to the Design Work database and the Claude Brain index in Notion, if wanted.

## Ideas for later

- Finer bass resolution so the left bars separate kick from bassline.
- Better beat detection for music without a clear kick drum.
- Warn if Keychron Launcher is open, since saving there while the Visualizer runs could store its colours on the keyboard.
- Layout maps for other Keychron boards. The Visualizer is only mapped for the K2 HE ANSI.

## Technical notes

- K2 HE reports 84 LEDs. LED index to row and column comes from `0xA8 0x06`. Physical positions are in `Sources/KeyLayout.swift`.
- Effect numbers on this firmware: 1 solid colour, 18 reactive simple, 23 Per-key RGB, 24 Mixed RGB (the highest).
- Mixed RGB has 2 regions. Region 0 runs Per-key RGB (lit keys). Region 1 runs reactive simple (dark keys that flash when typed), or solid colour for the Neon theme.
- Stock firmware ignores per-key brightness. Keys are on or off only. Overall brightness is still controllable.
- None of the commands used write to the keyboard's memory. Unplugging the keyboard always brings back the saved lighting.
- Log: `~/Library/Logs/KeyBeat.log`. Find problems with `grep ERROR ~/Library/Logs/KeyBeat.log`. Per-second levels with `defaults write local.keybeat debug -bool true`. Simulate silence with `defaults write local.keybeat debugSilent -bool true`.
