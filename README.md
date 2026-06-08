# 🌀 FanControl for Mac

**A free, native, open-source macOS fan speed controller with an industrial control-panel UI.**  
Works on Apple Silicon (M1 / M2 / M3) **and** Intel Macs.

<!-- Replace this line with an actual screenshot once captured -->
<!-- ![FanControl UI screenshot](docs/screenshot.png) -->

<p align="center">
  <img src="docs/screenshot.png" alt="FanControl UI — industrial control panel aesthetic with LED displays, knobs, and acoustic cloaking panel" width="580">
</p>

---

## ✨ Features

| Feature | Details |
|---|---|
| 🎛️ **Industrial UI** | Analog knobs, orange LED displays, dot-matrix load graph |
| 🌡️ **Menu bar gauge** | Live RPM + CPU temperature always visible |
| ⚡ **Profiles** | Silent · Balanced · Turbo · Custom — one click |
| 🔊 **Acoustic Cloaking** | *Experimental* — psychoacoustic masking at exact fan harmonic frequencies |
| 🔄 **System revert** | Restores Apple thermal management instantly (also on quit) |
| 🍎 **Universal binary** | Native on Apple Silicon and Intel |
| 🆓 **Free & open source** | No ads, no subscription, no telemetry |

---

## 📥 Installation (Download — recommended)

> **macOS 12 Ventura or later required.**

1. Go to the [**Releases**](https://github.com/init1lham/mac-fan-control/releases/latest) page and download `FanControl.app.zip`
2. Unzip and drag **FanControl.app** to your `/Applications` folder
3. Launch the app
4. On first launch, a **SETUP** indicator appears — click it and then click **AUTHORIZE**
5. Enter your macOS password in the system dialog that appears (one-time only)
6. The indicator turns green — you're done ✓

### Why the admin password?

FanControl uses a small helper binary (`smc_reader`) to write to Apple's System Management Controller (SMC). The helper needs to run as root, so we set it as `setuid root` — exactly the same approach used by [smcFanControl](https://github.com/hholtmann/smcFanControl) and other fan tools. No background daemons or login items are installed.

---

## 🔨 Build from Source

**Requirements:** macOS 12+, Xcode Command Line Tools (`xcode-select --install`), Swift 5.9+

```bash
# Clone the repo
git clone https://github.com/init1lham/mac-fan-control.git
cd mac-fan-control

# Build everything (compiles smc_reader + Swift app, prompts for admin password once)
bash build.sh

# Open the app
open FanControl.app
```

That's it. The `build.sh` script:
1. Compiles `smc_reader.c` as a universal arm64 + x86_64 binary
2. Sets `setuid root` on it (triggers one macOS password prompt)
3. Builds the Swift app in release mode
4. Copies the binary into the `.app` bundle and ad-hoc signs it

---

## 🎮 Usage

### Fan panels
Each fan has its own panel with:
- **RPM knob** — visual indicator of current speed
- **LED display** — exact RPM readout
- **MAN / AUTO toggle** — flip up for manual control; a slider appears to set your target RPM

### Profiles
| Profile | Behaviour |
|---|---|
| **SILENT** | Sets both fans to minimum + 200 RPM |
| **BALANCED** | Returns both fans to Apple's thermal management |
| **TURBO** | Sets both fans to 90% of max RPM |
| **CUSTOM** | Remembered state for your own fan speeds |

### Menu bar
Click the menu bar item (shows current RPM and temperature) to open a quick-action popover with per-fan bars and profile shortcuts.

### Revert to System
The **↺ Revert to System** button in the menu bar popover instantly restores Apple's thermal management for all fans. This also happens automatically when you quit the app.

---

## 🔊 Acoustic Cloaking *(Experimental)*

Acoustic Cloaking is a psychoacoustic fan-noise masking system. It **does not physically reduce fan noise** — it generates a precisely tuned masking signal that makes the fan harder to consciously perceive.

### How it works

1. **Blade-pass frequency detection** — Fan noise is tonal. A fan with 7 blades spinning at 2 800 RPM produces a fundamental tone at `2800 / 60 × 7 = 327 Hz`, plus harmonics at 654 Hz, 981 Hz, etc.

2. **Biquad bandpass filter bank** — A bank of narrow IIR bandpass filters (Q = 8, ≈ one auditory critical band) is tuned to each harmonic of each fan. White noise is fed through these filters to produce narrow-band noise centred precisely on the fan's tonal components. Gain falls as `1/√n` per harmonic, matching the natural decay of fan harmonics.

3. **Simultaneous masking** — When the auditory system receives a broadband masker at the same frequency as a tone, the tone is partially suppressed in perception. By placing the masker *exactly* at the fan frequencies, the masking efficiency is far higher than broadband noise.

4. **Brown-noise floor** — A 20% brown-noise (−6 dB/oct) component blends the discrete frequency bands into a natural-sounding texture, avoiding the "filtered" quality of pure narrowband noise.

5. **Auto volume** — Volume scales automatically with fan speed: ~4% at idle, ~18% at full blast. You never have to touch it.

6. **Live adaptation** — When fan RPMs change, new buffers are synthesised (0.6 s debounce) and swapped in seamlessly without gaps.

The status line shows exactly what the engine is doing, e.g.:  
`AUTO · 327 Hz · 490 Hz  ·  12 bands · 8%`

> **Note:** Results vary by environment and headphone/speaker setup. Works best in quiet rooms with the effect subtly blending with ambient sound.

---

## 🏗️ Architecture

```
mac-fan-control/
├── smc_reader.c          C helper — reads/writes Apple SMC via IOKit
│                         Universal binary (arm64 + x86_64), setuid root
│
├── FanControlUI/         Swift Package (SwiftUI app)
│   └── Sources/FanControlApp/
│       └── FanControlApp.swift   All UI + logic in one file (~1 200 lines)
│           ├── FanController     @Observable — polls SMC every 2 s, keepalive writes
│           ├── AcousticCloakingEngine  @Observable — biquad synth, buffer chaining
│           ├── ContentView       Main window (three-panel industrial layout)
│           ├── MenuBarLabel/Popover   Menu bar gauge + quick-action popover
│           └── …                 Knob, LEDDisplay, DotMatrix, SpectrumView …
│
└── FanControl.app/       App bundle (binaries excluded from git — built by build.sh)
    └── Contents/
        ├── Info.plist
        ├── MacOS/        FanControl  +  smc_reader  (built locally)
        └── Resources/    AppIcon.icns
```

### SMC key reference

| Key | Purpose |
|---|---|
| `FNum` | Number of fans |
| `F0Ac` / `F1Ac` | Actual RPM (read) |
| `F0Tg` / `F1Tg` | Target RPM (write) |
| `F0Mn` / `F0Mx` | Min / max RPM |
| `F0Md` / `F1Md` | Override flag: `0x00` = auto, `0x01` = manual (Apple Silicon) |
| `Tp01`…`TaHP` | CPU die temperatures (Apple Silicon) |
| `TC0P`…`TCXC` | CPU temperatures (Intel) |

---

## 🤝 Contributing

Pull requests are welcome! Here are some good starting points:

- **More fan profiles** — e.g. a curve-based profile tied to temperature thresholds
- **Temperature graph** — extend the dot-matrix to show temperature history alongside RPM
- **Acoustic Cloaking improvements** — try different Q values, pink noise floor, or stereo decorrelation
- **Multi-fan support** — gracefully handle Macs with 3+ fans (Mac Pro, Mac Studio)
- **Localization** — the monospaced labels are English-only right now

### Development setup

```bash
git clone https://github.com/init1lham/mac-fan-control.git
cd mac-fan-control

# Build the C helper first (needed at runtime)
clang -arch arm64 -arch x86_64 \
  -framework IOKit -framework CoreFoundation \
  -O2 -o FanControl.app/Contents/MacOS/smc_reader smc_reader.c

# Set setuid (required for fan writes)
sudo chown root:wheel FanControl.app/Contents/MacOS/smc_reader
sudo chmod u+s        FanControl.app/Contents/MacOS/smc_reader

# Edit the Swift source
open FanControlUI/Sources/FanControlApp/FanControlApp.swift

# Quick build + run
cd FanControlUI && swift build && \
  cp .build/debug/FanControlApp ../FanControl.app/Contents/MacOS/FanControl && \
  open ../FanControl.app
```

---

## 📋 Requirements

- macOS 12.0 Ventura or later
- Apple Silicon (M1 / M2 / M3) **or** Intel Mac
- One-time admin password for `setuid` setup (handled in-app)
- ~2 MB disk space

---

## ⚠️ Disclaimer

Overriding fan speeds can cause thermal throttling or, in extreme cases, hardware stress if fans are kept too low under heavy load. Use **BALANCED** mode or the **Revert to System** option when doing CPU-intensive work. The authors are not responsible for any hardware issues arising from misuse.

---

## 📜 License

MIT — see [LICENSE](LICENSE) for details.

---

<p align="center">
  Made with ☕ and <a href="https://claude.ai">Claude</a>
</p>
