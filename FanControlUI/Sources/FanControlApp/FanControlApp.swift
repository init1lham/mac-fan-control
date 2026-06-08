import SwiftUI
import Foundation
import AVFoundation

// MARK: - Data Model

struct Fan: Identifiable, Equatable {
    var id: Int
    var name: String
    var rpm: Double
    var min: Double
    var max: Double
    var target: Double
    var pct: Double
    var manual: Bool
}

func parseFans(_ data: Data) -> ([Fan], Double) {
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let arr = json["fans"] as? [[String: Any]] else { return ([], -1) }
    let fans: [Fan] = arr.enumerated().map { i, d in
        Fan(id: i, name: d["name"] as? String ?? "Fan \(i)",
            rpm: d["rpm"] as? Double ?? 0,
            min: d["min"] as? Double ?? 1000,
            max: d["max"] as? Double ?? 6500,
            target: d["target"] as? Double ?? 0,
            pct: d["pct"] as? Double ?? 0,
            manual: d["manual"] as? Bool ?? false)
    }
    let temp = json["temp"] as? Double ?? -1
    return (fans, temp)
}

// MARK: - Controller

@MainActor
@Observable
final class FanController {
    var fans: [Fan] = []
    var temperature: Double = -1
    var manualTargets: [Int: Double] = [:]
    var isSetup = false

    nonisolated let smcPath: String
    nonisolated(unsafe) private var loop: Task<Void, Never>?

    init() {
        smcPath = Self.locateSMC()
        checkSetup()
        startLoop()
    }

    deinit { loop?.cancel() }

    nonisolated static func locateSMC() -> String {
        let candidates: [String?] = [
            Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("smc_reader").path,
            Bundle.main.resourceURL?.appendingPathComponent("smc_reader").path,
            FileManager.default.currentDirectoryPath + "/smc_reader"
        ]
        return candidates.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0) } ?? "./smc_reader"
    }

    private func checkSetup() {
        guard let a = try? FileManager.default.attributesOfItem(atPath: smcPath),
              let p = a[.posixPermissions] as? Int else { return }
        isSetup = (p & 0o4000) != 0
    }

    private func startLoop() {
        loop = Task { [weak self] in
            while !Task.isCancelled {
                if let s = self { await s.tick() }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func tick() async {
        let targets = manualTargets
        let path = smcPath
        let data: Data? = await Task.detached(priority: .background) {
            for (idx, rpm) in targets {
                let p = Process(); p.executableURL = URL(fileURLWithPath: path)
                p.arguments = ["set", "\(idx)", "\(Int(rpm))"]
                try? p.run(); p.waitUntilExit()
            }
            let p = Process(); p.executableURL = URL(fileURLWithPath: path)
            let pipe = Pipe(); p.standardOutput = pipe
            try? p.run(); p.waitUntilExit()
            return pipe.fileHandleForReading.readDataToEndOfFile()
        }.value
        if let d = data {
            let (newFans, newTemp) = parseFans(d)
            fans = newFans
            temperature = newTemp
        }
    }

    func setSpeed(_ idx: Int, rpm: Double) {
        manualTargets[idx] = rpm
        let path = smcPath
        Task.detached(priority: .userInitiated) {
            let p = Process(); p.executableURL = URL(fileURLWithPath: path)
            p.arguments = ["set", "\(idx)", "\(Int(rpm))"]
            try? p.run(); p.waitUntilExit()
        }
    }

    func setAuto(_ idx: Int) {
        manualTargets.removeValue(forKey: idx)
        let path = smcPath
        Task.detached(priority: .userInitiated) {
            let p = Process(); p.executableURL = URL(fileURLWithPath: path)
            p.arguments = ["auto", "\(idx)"]
            try? p.run(); p.waitUntilExit()
        }
    }

    func revertAll() {
        manualTargets.removeAll()
        let path = smcPath
        Task.detached(priority: .userInitiated) {
            let p = Process(); p.executableURL = URL(fileURLWithPath: path)
            p.arguments = ["auto"]
            try? p.run(); p.waitUntilExit()
        }
    }

    func doSetup() async -> (Bool, String?) {
        let path = smcPath
        let result = await Task.detached { () -> (Bool, String?) in
            let script = "do shell script \"chown root:wheel '\(path)' && chmod u+s '\(path)'\" with administrator privileges"
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", script]
            let ep = Pipe(); p.standardError = ep
            try? p.run(); p.waitUntilExit()
            if p.terminationStatus == 0 { return (true, nil) }
            let e = String(data: ep.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
            return (false, e)
        }.value
        if result.0 { isSetup = true }
        return result
    }
}

// MARK: - App Delegate (quit dialog + revert)

class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let alert = NSAlert()
        alert.messageText = "Quit Fan Control?"
        alert.informativeText = "Your fan speed will revert back to system settings."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning

        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }

        // Revert all fans synchronously before exit
        let path = FanController.locateSMC()
        if FileManager.default.fileExists(atPath: path) {
            let p = Process(); p.executableURL = URL(fileURLWithPath: path)
            p.arguments = ["auto"]
            try? p.run(); p.waitUntilExit()
        }
        return .terminateNow
    }

    // Keep alive in menu bar after window closes
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

// MARK: - Acoustic Cloaking Engine

@MainActor
@Observable
final class AcousticCloakingEngine {

    // ── Public state ─────────────────────────────────────────────────────────
    var isActive = false         { didSet { isActive ? start() : stop() } }
    /// Updated by the view on each SMC tick; triggers a debounced buffer refresh
    var fanRPMs: [Double] = []   { didSet { guard isActive else { return }; debouncedRefresh() } }
    /// Updated after each synthesis pass for the status display
    var activeFreqs: [Double] = []
    var autoVolume: Float = 0.0

    var primaryFreqs: [Double] { fanRPMs.map { $0 / 60.0 * Double(Self.blades) } }

    var statusText: String {
        guard isActive, !activeFreqs.isEmpty else { return "" }
        let fStr = activeFreqs.prefix(2).map { "\(Int($0)) Hz" }.joined(separator: " · ")
        let bands = activeFreqs.count * Self.harmonicsPerFan
        return "AUTO · \(fStr)  ·  \(bands) bands · \(Int(autoVolume * 100))%"
    }

    // ── Audio graph (nonisolated(unsafe) — accessed from deinit + audio thread) ─
    nonisolated(unsafe) private var audioEngine: AVAudioEngine?
    nonisolated(unsafe) private var playerNode: AVAudioPlayerNode?
    nonisolated(unsafe) private var currentBuffer: AVAudioPCMBuffer?
    nonisolated(unsafe) private let lock = NSLock()

    private var debounceTask: Task<Void, Never>?

    private static let blades = 7
    private static let sampleRate: Double = 44100
    private static let bufDur: Double = 0.5          // seconds per scheduled buffer chunk
    private static let harmonicsPerFan = 6

    deinit { playerNode?.stop(); audioEngine?.stop() }

    // ── Start ─────────────────────────────────────────────────────────────────
    private func start() {
        let eng    = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let fmt    = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 2)!
        eng.attach(player)
        eng.connect(player, to: eng.mainMixerNode, format: fmt)
        do {
            try eng.start()
            player.play()
            audioEngine = eng
            playerNode  = player
            refreshBuffer(kickstart: true)
        } catch {
            isActive = false
        }
    }

    // ── Stop ──────────────────────────────────────────────────────────────────
    private func stop() {
        debounceTask?.cancel(); debounceTask = nil
        playerNode?.stop(); audioEngine?.stop()
        playerNode = nil; audioEngine = nil
        lock.lock(); currentBuffer = nil; lock.unlock()
        activeFreqs = []; autoVolume = 0
    }

    // ── Debounced refresh — called whenever fanRPMs changes ───────────────────
    private func debouncedRefresh() {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)   // 0.6 s
            guard !Task.isCancelled, let self else { return }
            self.refreshBuffer(kickstart: false)
        }
    }

    // ── Build buffer off-actor, then hot-swap it into the loop ────────────────
    private func refreshBuffer(kickstart: Bool) {
        let rpms         = fanRPMs
        let sr           = Self.sampleRate
        let frames       = Int(sr * Self.bufDur)
        let avgRPM       = rpms.isEmpty ? 2000.0 : rpms.reduce(0, +) / Double(rpms.count)
        let vol          = Float((0.04 + (avgRPM - 1000.0) / 5500.0 * 0.14).clamped(0.03, 0.20))
        let fundamentals = rpms.map { $0 / 60.0 * Double(Self.blades) }

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let buf = AcousticCloakingEngine.synthesise(
                fundamentals: fundamentals,
                sampleRate:   sr,
                frames:       frames,
                level:        vol)
            await MainActor.run {
                self.autoVolume  = vol
                self.activeFreqs = fundamentals
            }
            self.lock.lock()
            self.currentBuffer = buf
            self.lock.unlock()
            if kickstart { self.loop() }
        }
    }

    // ── Buffer-chaining loop — runs on the AVAudio thread ─────────────────────
    nonisolated func loop() {
        lock.lock()
        let buf = currentBuffer
        lock.unlock()
        guard let buf, let player = playerNode else { return }
        player.scheduleBuffer(buf, completionCallbackType: .dataConsumed) { [weak self] _ in
            self?.loop()
        }
    }

    // ── Biquad bandpass synthesis ─────────────────────────────────────────────
    /// Generates narrow-band masking noise at each fan's fundamental + harmonics.
    /// Q = 8 (≈ one critical band); gain ∝ 1/√n per harmonic; 20% brown floor.
    nonisolated static func synthesise(fundamentals: [Double],
                                       sampleRate: Double,
                                       frames: Int,
                                       level: Float) -> AVAudioPCMBuffer {

        // Transposed Direct Form II bandpass — constant peak gain at f0
        struct BQ {
            var b0, b2, a1, a2: Double   // b1 = 0 always for bandpass
            var s1 = 0.0, s2 = 0.0

            init(f0: Double, Q: Double, sr: Double) {
                let w0    = 2.0 * Double.pi * f0 / sr
                let alpha = sin(w0) / (2.0 * Q)
                let a0    = 1.0 + alpha
                b0 =  alpha / a0
                b2 = -alpha / a0
                a1 = -2.0 * cos(w0) / a0
                a2 = (1.0 - alpha) / a0
            }

            mutating func tick(_ x: Double) -> Double {
                let y  = b0 * x + s1
                let ns1 = -a1 * y + s2        // b1 = 0 so that term drops
                s2 = b2 * x - a2 * y
                s1 = ns1
                return y
            }
        }

        // Build independent per-channel filter banks
        var filtersL = [BQ]()
        var filtersR = [BQ]()
        var gains    = [Float]()

        for f0 in fundamentals {
            for n in 1...6 {   // 6 harmonics per fan
                let fc = f0 * Double(n)
                guard fc > 30.0, fc < sampleRate * 0.5 - 100.0 else { continue }
                let bq = BQ(f0: fc, Q: 8.0, sr: sampleRate)
                filtersL.append(bq)
                filtersR.append(bq)
                gains.append(Float(1.0 / sqrt(Double(n))))
            }
        }

        let fmt = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames))!
        buf.frameLength = AVAudioFrameCount(frames)
        let lCh = buf.floatChannelData![0]
        let rCh = buf.floatChannelData![1]

        let nFilters = filtersL.count
        // Normalise so total band energy ≈ level; empty bank → quiet brown floor
        let norm: Float = nFilters > 0
            ? Float(1.0 / sqrt(Double(nFilters))) * level
            : level * 0.5

        // Brown noise leaky integrator (−6 dB/oct) — blends bands into natural texture
        var brownL = 0.0, brownR = 0.0

        for i in 0..<frames {
            let wL = Double.random(in: -1.0...1.0)
            let wR = Double.random(in: -1.0...1.0)

            brownL = brownL * 0.998 + wL * 0.022
            brownR = brownR * 0.998 + wR * 0.022

            // 20% brown floor + bandpass bank
            var sumL = brownL * 0.20
            var sumR = brownR * 0.20
            for k in 0..<nFilters {
                sumL += filtersL[k].tick(wL) * Double(gains[k])
                sumR += filtersR[k].tick(wR) * Double(gains[k])
            }

            lCh[i] = Float(sumL) * norm
            rCh[i] = Float(sumR) * norm
        }

        return buf
    }
}

// MARK: - Colors

extension Color {
    static let aluminum      = Color(red: 0.72, green: 0.72, blue: 0.70)
    static let aluminumDark  = Color(red: 0.59, green: 0.59, blue: 0.57)
    static let aluminumLight = Color(red: 0.84, green: 0.84, blue: 0.82)
    static let ledOn         = Color(red: 1.0,  green: 0.58, blue: 0.04)
    static let ledOff        = Color(red: 0.20, green: 0.11, blue: 0.01)
    static let ledBg         = Color(red: 0.07, green: 0.07, blue: 0.05)
    static let toggleOrange  = Color(red: 0.88, green: 0.37, blue: 0.12)
    static let btnSilent     = Color(red: 0.30, green: 0.70, blue: 0.73)
    static let btnTurbo      = Color(red: 0.88, green: 0.14, blue: 0.10)
    static let btnCustom     = Color(red: 0.95, green: 0.78, blue: 0.18)
}

extension Double {
    func clamped(_ lo: Double, _ hi: Double) -> Double { Swift.min(Swift.max(self, lo), hi) }
}

// MARK: - Window Configurator (drag + no fullscreen)

struct WindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async {
            guard let w = v.window else { return }
            w.isMovableByWindowBackground = true
            // Disable fullscreen
            var b = w.collectionBehavior
            b.remove(.fullScreenPrimary)
            b.remove(.fullScreenAuxiliary)
            w.collectionBehavior = b
        }
        return v
    }
    func updateNSView(_ v: NSView, context: Context) {}
}

// MARK: - LED Display

struct LEDDisplay: View {
    let text: String
    var size: CGFloat = 18

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3)
                .fill(Color.ledBg)
                .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
            Text(text)
                .font(.system(size: size, weight: .bold, design: .monospaced))
                .foregroundStyle(Color.ledOn)
                .shadow(color: Color.ledOn.opacity(0.55), radius: 5)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
    }
}

// MARK: - Knob

struct Knob: View {
    let fraction: Double

    private var angle: Angle { .degrees(-135 + fraction.clamped(0, 1) * 270) }

    var body: some View {
        ZStack {
            // Tick marks
            ForEach(0..<25, id: \.self) { i in
                Capsule()
                    .fill(Color.black.opacity(i % 6 == 0 ? 0.45 : 0.22))
                    .frame(width: 1.5, height: i % 6 == 0 ? 6 : 3)
                    .offset(y: -27)
                    .rotationEffect(.degrees(-135 + Double(i) * 270 / 24))
            }
            // Body
            Circle()
                .fill(RadialGradient(
                    colors: [Color(red: 0.64, green: 0.64, blue: 0.62),
                             Color(red: 0.37, green: 0.37, blue: 0.35)],
                    center: UnitPoint(x: 0.38, y: 0.32),
                    startRadius: 2, endRadius: 26))
                .frame(width: 44, height: 44)
                .shadow(color: .black.opacity(0.45), radius: 3, y: 2)
                .overlay(Circle().strokeBorder(.black.opacity(0.4), lineWidth: 1))
            // Indicator dot
            Circle()
                .fill(Color.white.opacity(0.9))
                .frame(width: 4, height: 4)
                .offset(y: -14)
                .rotationEffect(angle)
        }
        .frame(width: 60, height: 60)
    }
}

// MARK: - Mode Toggle

struct ModeToggle: View {
    let isManual: Bool
    let onToggle: () -> Void

    var body: some View {
        VStack(spacing: 3) {
            HStack(spacing: 2) {
                Text("▲").font(.system(size: 7)).foregroundStyle(Color.black.opacity(0.45))
                Text("MAN").font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.black.opacity(0.6))
            }
            ZStack {
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color(red: 0.26, green: 0.26, blue: 0.24))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.black.opacity(0.5), lineWidth: 1))
                    .frame(width: 20, height: 42)
                RoundedRectangle(cornerRadius: 4)
                    .fill(LinearGradient(
                        colors: [Color(red: 0.92, green: 0.42, blue: 0.14),
                                 Color(red: 0.52, green: 0.15, blue: 0.04)],
                        startPoint: .top, endPoint: .bottom))
                    .frame(width: 13, height: 18)
                    .offset(y: isManual ? -9 : 9)
                    .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
                    .animation(.spring(response: 0.18, dampingFraction: 0.7), value: isManual)
            }
            .onTapGesture { onToggle() }
            HStack(spacing: 2) {
                Text("▼").font(.system(size: 7)).foregroundStyle(Color.black.opacity(0.45))
                Text("AUTO").font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.black.opacity(0.6))
            }
        }
    }
}

// MARK: - Dot Matrix

struct DotMatrix: View {
    var history: [Double]
    let cols = 20, rows = 9

    var body: some View {
        Canvas { ctx, size in
            let cw = size.width / CGFloat(cols)
            let rh = size.height / CGFloat(rows)
            let r = Swift.min(cw, rh) * 0.27
            for col in 0..<cols {
                let hIdx = history.isEmpty ? 0 : (col * history.count / cols)
                let val = hIdx < history.count ? history[hIdx].clamped(0, 1) : 0.0
                let litFrom = rows - 1 - Int(val * Double(rows - 1))
                for row in 0..<rows {
                    let cx = (CGFloat(col) + 0.5) * cw
                    let cy = (CGFloat(row) + 0.5) * rh
                    let rect = CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)
                    ctx.fill(Path(ellipseIn: rect),
                             with: .color(row >= litFrom
                                ? Color.ledOn.opacity(0.88)
                                : Color.ledOff.opacity(0.42)))
                }
            }
        }
    }
}

// MARK: - Experimental Badge

struct ExperimentalBadge: View {
    var body: some View {
        Text("EXPERIMENTAL")
            .font(.system(size: 7, weight: .heavy, design: .monospaced))
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Color.orange.opacity(0.82), in: Capsule())
    }
}

// MARK: - Spectrum View
// Renders a log-frequency canvas (50–4000 Hz) showing:
//  • Amber fill  – shaped brown-noise masking envelope
//  • Orange spikes – estimated fan tonal peaks at harmonics

struct SpectrumView: View {
    let primaryFreqs: [Double]   // blade-pass fundamental Hz for each fan

    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            let logLo = log10(50.0), logHi = log10(4000.0)

            func xHz(_ hz: Double) -> CGFloat {
                CGFloat((log10(Swift.max(hz, 50)) - logLo) / (logHi - logLo)) * w
            }

            // ── Frequency grid ───────────────────────────────────────────────
            for hz in [100.0, 200.0, 500.0, 1000.0, 2000.0] {
                var p = Path()
                let x = xHz(hz)
                p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: h))
                ctx.stroke(p, with: .color(.white.opacity(0.07)), lineWidth: 0.5)
            }

            // ── Brown-noise + EQ masking envelope ────────────────────────────
            let steps = 160
            var pts = [CGPoint]()
            pts.reserveCapacity(steps + 1)
            for i in 0...steps {
                let hz = pow(10.0, logLo + Double(i) / Double(steps) * (logHi - logLo))
                // Brown-noise baseline: ~−6 dB/oct from a peak near 50 Hz
                var lvl = 0.90 - log10(hz / 50.0) * 0.25
                // Low-shelf bump  (mirrors band[1])
                let shelfD = (log10(hz) - log10(140.0)) / 0.28
                lvl += Swift.max(0, 1.0 - shelfD * shelfD) * 0.16
                // Parametric peaks at fan blade-pass frequencies (bands [2],[3])
                for (fi, f0) in primaryFreqs.prefix(2).enumerated() {
                    for (ji, harmonic) in [1.0, 2.0, 3.0].enumerated() {
                        let fc  = f0 * harmonic
                        let bwL = 0.22 - Double(ji) * 0.04          // bandwidth in log decades
                        let d   = (log10(hz) - log10(fc)) / bwL
                        let bump = Swift.max(0, 1.0 - d * d) * (0.28 / (1 + Double(fi) + Double(ji) * 0.6))
                        lvl += bump
                    }
                }
                // High-shelf cut  (mirrors band[4])
                let hsDist = (log10(hz) - log10(1600.0)) / 0.14
                if hsDist > 0 { lvl -= hsDist * 0.38 }
                lvl = Swift.min(1.0, Swift.max(0.01, lvl))
                pts.append(CGPoint(x: xHz(hz), y: h - CGFloat(lvl) * h * 0.80))
            }

            // Fill under envelope
            var fill = Path()
            fill.move(to: pts[0])
            pts.dropFirst().forEach { fill.addLine(to: $0) }
            fill.addLine(to: CGPoint(x: w, y: h)); fill.addLine(to: CGPoint(x: 0, y: h)); fill.closeSubpath()
            ctx.fill(fill, with: .color(Color.ledOn.opacity(0.11)))

            // Stroke envelope
            var curve = Path()
            curve.move(to: pts[0])
            pts.dropFirst().forEach { curve.addLine(to: $0) }
            ctx.stroke(curve, with: .color(Color.ledOn.opacity(0.58)), lineWidth: 1.0)

            // ── Fan tonal peaks (orange spikes) ──────────────────────────────
            for f0 in primaryFreqs {
                for (k, harmonic) in [1.0, 2.0, 3.0, 4.0].enumerated() {
                    let fc = f0 * harmonic
                    guard fc >= 50, fc < 4000 else { continue }
                    let x      = xHz(fc)
                    let peakH  = h * CGFloat(0.84 / pow(harmonic, 0.76))
                    let alpha  = Swift.max(0.22, 1.0 - Double(k) * 0.22)
                    let lw     = Swift.max(0.5, CGFloat(2.0 - Double(k) * 0.42))
                    var spike  = Path()
                    spike.move(to: CGPoint(x: x, y: h)); spike.addLine(to: CGPoint(x: x, y: h - peakH))
                    ctx.stroke(spike,
                               with: .color(Color(red: 1.0, green: 0.34, blue: 0.08).opacity(alpha)),
                               lineWidth: lw)
                }
            }
        }
        .background(Color.ledBg, in: RoundedRectangle(cornerRadius: 3))
    }
}

// MARK: - Acoustic Cloaking Panel

struct AcousticCloakingPanel: View {
    @Environment(AcousticCloakingEngine.self) private var engine
    let fans: [Fan]

    var body: some View {
        VStack(spacing: 0) {

            // ── Header row ────────────────────────────────────────────────────
            HStack(spacing: 8) {
                Image(systemName: engine.isActive ? "waveform.circle.fill" : "waveform.circle")
                    .font(.system(size: 15))
                    .foregroundStyle(engine.isActive ? Color.ledOn : Color.black.opacity(0.40))
                    .animation(.easeInOut(duration: 0.25), value: engine.isActive)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text("ACOUSTIC CLOAKING")
                            .font(.system(size: 10, weight: .heavy, design: .monospaced))
                            .foregroundStyle(engine.isActive ? Color.ledOn : Color.black.opacity(0.66))
                            .animation(.easeInOut(duration: 0.25), value: engine.isActive)
                        ExperimentalBadge()
                    }
                    Text("Psychoacoustic fan-noise masking")
                        .font(.system(size: 8, design: .monospaced))
                        .foregroundStyle(Color.black.opacity(0.36))
                }

                Spacer()

                // Power toggle
                Button {
                    withAnimation(.spring(response: 0.22, dampingFraction: 0.75)) {
                        engine.isActive.toggle()
                    }
                } label: {
                    ZStack {
                        Circle()
                            .fill(engine.isActive
                                  ? Color.ledOn.opacity(0.16)
                                  : Color.aluminumDark.opacity(0.55))
                            .frame(width: 28, height: 28)
                            .overlay(Circle().strokeBorder(
                                engine.isActive ? Color.ledOn.opacity(0.65) : Color.black.opacity(0.26),
                                lineWidth: 1.0))
                        Image(systemName: "power")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(engine.isActive ? Color.ledOn : Color.black.opacity(0.40))
                    }
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            // ── Expanded content (active only) ────────────────────────────────
            if engine.isActive {
                Rectangle().fill(Color.black.opacity(0.15)).frame(height: 1)

                // Spectrum visualization
                SpectrumView(primaryFreqs: engine.primaryFreqs)
                    .frame(height: 78)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)

                Rectangle().fill(Color.black.opacity(0.12)).frame(height: 1)

                // Auto status — shows synthesised band layout and auto-computed volume
                HStack(spacing: 6) {
                    Image(systemName: "waveform.path")
                        .font(.system(size: 9))
                        .foregroundStyle(Color.ledOn.opacity(0.70))
                    Text(engine.statusText.isEmpty ? "Synthesising…" : engine.statusText)
                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.ledOn.opacity(0.70))
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)

                Rectangle().fill(Color.black.opacity(0.10)).frame(height: 1)

                // Warning
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 9))
                        .foregroundStyle(Color.orange.opacity(0.68))
                    Text("Experimental. May increase perceived silence in quiet environments.")
                        .font(.system(size: 8, design: .monospaced))
                        .foregroundStyle(Color.black.opacity(0.34))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
        }
        .background(Color.aluminum)
        .onChange(of: fans) { _, f in engine.fanRPMs = f.map(\.rpm) }
        .onAppear                { engine.fanRPMs = fans.map(\.rpm) }
    }
}

// MARK: - Profile Button Style

struct ProfStyle: ButtonStyle {
    let color: Color
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7)
                .fill(selected ? color : Color.aluminumDark)
                .overlay(RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(.black.opacity(0.28), lineWidth: 1.5))
            configuration.label
                .font(.system(size: 10, weight: .heavy, design: .monospaced))
                .foregroundStyle(selected ? Color.white : Color.black.opacity(0.42))
        }
        .frame(width: 76, height: 44)
        .scaleEffect(configuration.isPressed ? 0.93 : 1.0)
        .brightness(configuration.isPressed ? -0.04 : 0)
        .animation(.easeInOut(duration: 0.08), value: configuration.isPressed)
    }
}

// MARK: - Fan Panel

struct FanPanel: View {
    let label: String
    let subtitle: String
    let fan: Fan?
    let isManual: Bool
    let targetRPM: Double
    let onToggle: () -> Void
    let onSetSpeed: (Double) -> Void

    @State private var sliderVal: Double = 1500

    private var rpmText: String {
        let r = fan?.rpm ?? 0
        return r >= 1000 ? String(format: "%.1fk", r / 1000) : "\(Int(r))"
    }
    private var fraction: Double {
        guard let f = fan, f.max > f.min else { return 0 }
        return ((f.rpm - f.min) / (f.max - f.min)).clamped(0, 1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack {
                Text(label)
                    .font(.system(size: 12, weight: .heavy, design: .monospaced))
                    .foregroundStyle(Color.black.opacity(0.70))
                Spacer()
                Text(subtitle)
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.black.opacity(0.40))
            }
            .padding(.horizontal, 11)
            .padding(.top, 9)
            .padding(.bottom, 6)

            Rectangle().fill(Color.black.opacity(0.20)).frame(height: 1)

            // Knob + LED row
            HStack(alignment: .center, spacing: 6) {
                VStack(spacing: 2) {
                    Knob(fraction: fraction)
                    Text("RPM")
                        .font(.system(size: 7, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.black.opacity(0.40))
                }
                VStack(spacing: 4) {
                    LEDDisplay(text: rpmText, size: 17)
                        .frame(width: 80, height: 34)
                    Text("MODE")
                        .font(.system(size: 7, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.black.opacity(0.40))
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)

            Rectangle().fill(Color.black.opacity(0.14)).frame(height: 1)

            // Toggle row
            HStack {
                Spacer()
                ModeToggle(isManual: isManual, onToggle: onToggle)
                Spacer()
            }
            .padding(.vertical, 8)

            // Slider — only in manual mode
            if isManual, let f = fan {
                VStack(spacing: 2) {
                    Slider(value: $sliderVal, in: f.min...f.max, onEditingChanged: { editing in
                        if !editing { onSetSpeed(sliderVal) }
                    })
                    .tint(Color.ledOn)
                    .padding(.horizontal, 11)
                    Text("\(Int(sliderVal)) RPM")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(Color.black.opacity(0.50))
                }
                .padding(.bottom, 8)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
                .onAppear { sliderVal = targetRPM }
                .onChange(of: targetRPM) { _, v in sliderVal = v }
            }
        }
        .frame(width: 176)
        .background(Color.aluminum)
    }
}

// MARK: - Center Panel

struct CenterPanel: View {
    let fans: [Fan]
    let temperature: Double
    @State private var history: [Double] = Array(repeating: 0, count: 20)

    private var avgPct: Double {
        guard !fans.isEmpty else { return 0 }
        return fans.map(\.pct).reduce(0, +) / Double(fans.count)
    }
    private var tempText: String {
        temperature > 0 ? String(format: "%.0f°C", temperature) : "--°C"
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top: temp + load LEDs
            HStack(spacing: 8) {
                VStack(spacing: 2) {
                    LEDDisplay(text: tempText, size: 14)
                        .frame(width: 72, height: 28)
                    Text("TEMP")
                        .font(.system(size: 7, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.black.opacity(0.40))
                }
                VStack(spacing: 2) {
                    LEDDisplay(text: String(format: "%.0f%%", avgPct), size: 14)
                        .frame(width: 60, height: 28)
                    Text("LOAD")
                        .font(.system(size: 7, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.black.opacity(0.40))
                }
            }
            .padding(.top, 9)
            .padding(.bottom, 7)

            Rectangle().fill(Color.black.opacity(0.20)).frame(height: 1)

            // Dot matrix
            ZStack {
                RoundedRectangle(cornerRadius: 3).fill(Color.ledBg).padding(7)
                DotMatrix(history: history).padding(11)
            }

            Rectangle().fill(Color.black.opacity(0.20)).frame(height: 1)

            HStack {
                Text("MIN").font(.system(size: 7, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.black.opacity(0.35))
                Spacer()
                Text("MAX").font(.system(size: 7, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.black.opacity(0.35))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
        }
        .frame(width: 176)
        .background(Color.aluminum)
        .onChange(of: avgPct) { _, v in
            history.append(v / 100)
            if history.count > 20 { history.removeFirst() }
        }
    }
}

// MARK: - Menu Bar Popover

struct MenuBarPopover: View {
    let ctrl: FanController
    let cloak: AcousticCloakingEngine
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack {
                Image(systemName: "fan")
                    .foregroundStyle(Color.secondary)
                Text("FAN CONTROL")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.primary)
                Spacer()
                if ctrl.temperature > 0 {
                    Text(String(format: "%.0f°C", ctrl.temperature))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(ctrl.temperature > 90 ? Color.red : Color.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            Divider()

            // Fan rows
            ForEach(ctrl.fans) { fan in
                VStack(spacing: 3) {
                    HStack {
                        Text(fan.name)
                            .font(.system(size: 11, design: .monospaced))
                        Spacer()
                        if fan.manual {
                            Text("MANUAL")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(Color.orange)
                        }
                        Text("\(Int(fan.rpm)) RPM")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    }
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(Color.secondary.opacity(0.18))
                                .frame(height: 4)
                            RoundedRectangle(cornerRadius: 2)
                                .fill(fan.manual ? Color.orange : Color.accentColor)
                                .frame(width: geo.size.width * (fan.pct / 100).clamped(0, 1), height: 4)
                        }
                    }
                    .frame(height: 4)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                Divider()
            }

            // Quick actions
            VStack(spacing: 1) {
                Text("QUICK ACTIONS")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    .padding(.bottom, 3)

                HStack(spacing: 6) {
                    quickBtn("Silent",   color: .btnSilent)  { applyProfile("SILENT") }
                    quickBtn("Balanced", color: .accentColor) { applyProfile("BALANCED") }
                    quickBtn("Turbo",    color: .btnTurbo)   { applyProfile("TURBO") }
                }
                .padding(.horizontal, 12)

                // Acoustic cloaking toggle
                Button {
                    cloak.isActive.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: cloak.isActive ? "waveform.circle.fill" : "waveform.circle")
                            .foregroundStyle(cloak.isActive ? Color.ledOn : Color.secondary)
                        Text(cloak.isActive ? "Cloaking ON" : "Acoustic Cloaking")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(cloak.isActive ? Color.ledOn : Color.secondary)
                        Spacer()
                        if cloak.isActive {
                            Text(String(format: "%.0f%%", cloak.autoVolume * 100))
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(Color.ledOn.opacity(0.7))
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(cloak.isActive
                                ? Color.ledOn.opacity(0.08)
                                : Color.clear,
                                in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(cloak.isActive ? Color.ledOn.opacity(0.25) : Color.clear, lineWidth: 1))
                    .padding(.horizontal, 12)
                }
                .buttonStyle(.plain)
                .padding(.bottom, 8)
            }

            Divider()

            // Revert + open + quit
            VStack(spacing: 0) {
                menuRow(icon: "arrow.counterclockwise", label: "Revert to System") {
                    ctrl.revertAll()
                }
                menuRow(icon: "macwindow", label: "Open Fan Control") {
                    NSApp.windows.first(where: { $0.title == "Fan Control" || !$0.isFloatingPanel })?.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                }
                menuRow(icon: "power", label: "Quit") {
                    NSApp.terminate(nil)
                }
            }
        }
        .frame(width: 240)
        .background(Color(NSColor.windowBackgroundColor))
    }

    private func quickBtn(_ title: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(color.opacity(0.18), in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(color.opacity(0.4), lineWidth: 1))
                .foregroundStyle(color)
        }
        .buttonStyle(.plain)
    }

    private func menuRow(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: icon)
                .font(.system(size: 12))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(Color.clear)
    }

    private func applyProfile(_ p: String) {
        switch p {
        case "SILENT":
            let r0 = (ctrl.fans.first(where: { $0.id == 0 })?.min ?? 1000) + 200
            let r1 = (ctrl.fans.first(where: { $0.id == 1 })?.min ?? 1000) + 200
            ctrl.setSpeed(0, rpm: r0); ctrl.setSpeed(1, rpm: r1)
        case "TURBO":
            let r0 = (ctrl.fans.first(where: { $0.id == 0 })?.max ?? 6500) * 0.9
            let r1 = (ctrl.fans.first(where: { $0.id == 1 })?.max ?? 6500) * 0.9
            ctrl.setSpeed(0, rpm: r0); ctrl.setSpeed(1, rpm: r1)
        case "BALANCED":
            ctrl.setAuto(0); ctrl.setAuto(1)
        default: break
        }
    }
}

// MARK: - Menu Bar Label

struct MenuBarLabel: View {
    let ctrl: FanController

    private var avgRPM: String {
        guard !ctrl.fans.isEmpty else { return "···" }
        let avg = ctrl.fans.map(\.rpm).reduce(0, +) / Double(ctrl.fans.count)
        return avg >= 1000 ? String(format: "%.1fk", avg / 1000) : "\(Int(avg))"
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "fan")
                .imageScale(.small)
            Text(avgRPM)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
            if ctrl.temperature > 0 {
                Text("·")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(String(format: "%.0f°", ctrl.temperature))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
            }
        }
    }
}

// MARK: - Setup Sheet

struct SetupSheet: View {
    @Environment(\.dismiss) var dismiss
    let ctrl: FanController
    @State private var working = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.shield")
                .font(.system(size: 32))
                .foregroundStyle(Color.aluminumDark)
                .padding(.top, 4)
            Text("FAN.CTRL SETUP")
                .font(.system(size: 14, weight: .heavy, design: .monospaced))
                .foregroundStyle(Color.black.opacity(0.70))
            Text("Authorize one-time administrator\naccess to control fan speeds.")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Color.black.opacity(0.52))
                .multilineTextAlignment(.center)
            if let err = error {
                Text(err.prefix(80))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.red)
                    .padding(.horizontal)
            }
            Button {
                working = true
                Task {
                    let (ok, err) = await ctrl.doSetup()
                    working = false
                    if ok { dismiss() } else { error = err }
                }
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.aluminumDark)
                        .frame(width: 150, height: 36)
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.black.opacity(0.28), lineWidth: 1))
                    if working { ProgressView().scaleEffect(0.7) }
                    else {
                        Text("AUTHORIZE")
                            .font(.system(size: 11, weight: .heavy, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.82))
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(working)
        }
        .padding(32)
        .background(Color.aluminum)
        .frame(width: 290, height: 210)
    }
}

// MARK: - Main Content View

struct ContentView: View {
    @Environment(FanController.self) private var ctrl
    @State private var profile = "BALANCED"
    @State private var showSetup = false

    private var fan0: Fan? { ctrl.fans.first { $0.id == 0 } }
    private var fan1: Fan? { ctrl.fans.first { $0.id == 1 } }
    private var isManual0: Bool { ctrl.manualTargets[0] != nil }
    private var isManual1: Bool { ctrl.manualTargets[1] != nil }
    private var target0: Double { ctrl.manualTargets[0] ?? fan0?.rpm ?? 1500 }
    private var target1: Double { ctrl.manualTargets[1] ?? fan1?.rpm ?? 1500 }

    var body: some View {
        VStack(spacing: 0) {
            // Three-panel row
            HStack(spacing: 0) {
                FanPanel(label: "L-FAN", subtitle: "CPU/GPU",
                         fan: fan0, isManual: isManual0, targetRPM: target0,
                         onToggle: { if isManual0 { ctrl.setAuto(0) } else { ctrl.setSpeed(0, rpm: fan0?.rpm ?? 1500) } },
                         onSetSpeed: { ctrl.setSpeed(0, rpm: $0) })

                Rectangle().fill(Color.black.opacity(0.22)).frame(width: 1)

                CenterPanel(fans: ctrl.fans, temperature: ctrl.temperature)

                Rectangle().fill(Color.black.opacity(0.22)).frame(width: 1)

                FanPanel(label: "R-FAN", subtitle: "GPU",
                         fan: fan1, isManual: isManual1, targetRPM: target1,
                         onToggle: { if isManual1 { ctrl.setAuto(1) } else { ctrl.setSpeed(1, rpm: fan1?.rpm ?? 1500) } },
                         onSetSpeed: { ctrl.setSpeed(1, rpm: $0) })
            }

            Rectangle().fill(Color.black.opacity(0.22)).frame(height: 1)

            // Profiles
            VStack(spacing: 6) {
                Text("PROFILES")
                    .font(.system(size: 8, weight: .heavy, design: .monospaced))
                    .foregroundStyle(Color.black.opacity(0.40))
                    .padding(.top, 9)

                HStack(spacing: 6) {
                    Button("SILENT")   { applyProfile("SILENT")   }.buttonStyle(ProfStyle(color: .btnSilent,     selected: profile == "SILENT"))
                    Button("BALANCED") { applyProfile("BALANCED") }.buttonStyle(ProfStyle(color: .aluminumDark,  selected: profile == "BALANCED"))
                    Button("TURBO")    { applyProfile("TURBO")    }.buttonStyle(ProfStyle(color: .btnTurbo,      selected: profile == "TURBO"))
                    Button("CUSTOM")   { profile = "CUSTOM"        }.buttonStyle(ProfStyle(color: .btnCustom,    selected: profile == "CUSTOM"))
                }
                .padding(.bottom, 9)
            }

            Rectangle().fill(Color.black.opacity(0.22)).frame(height: 1)

            // Acoustic Cloaking
            AcousticCloakingPanel(fans: ctrl.fans)

            Rectangle().fill(Color.black.opacity(0.15)).frame(height: 1)

            // Footer
            HStack(spacing: 6) {
                Circle()
                    .fill(ctrl.isSetup ? Color.green : Color.orange)
                    .frame(width: 6, height: 6)
                Text(ctrl.isSetup ? "READY" : "SETUP")
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.black.opacity(0.48))
                    .onTapGesture { if !ctrl.isSetup { showSetup = true } }

                Spacer()

                Text("FAN.CTRL ✦ APPLE M1 PRO")
                    .font(.system(size: 8, design: .monospaced))
                    .foregroundStyle(Color.black.opacity(0.30))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(Color.aluminum)
        .background(WindowConfigurator())
        .animation(.easeInOut(duration: 0.2), value: isManual0 || isManual1)
        .sheet(isPresented: $showSetup) { SetupSheet(ctrl: ctrl) }
        .onAppear { if !ctrl.isSetup { showSetup = true } }
    }

    private func applyProfile(_ p: String) {
        profile = p
        switch p {
        case "SILENT":
            ctrl.setSpeed(0, rpm: (fan0?.min ?? 1000) + 200)
            ctrl.setSpeed(1, rpm: (fan1?.min ?? 1000) + 200)
        case "TURBO":
            ctrl.setSpeed(0, rpm: (fan0?.max ?? 6500) * 0.9)
            ctrl.setSpeed(1, rpm: (fan1?.max ?? 6500) * 0.9)
        case "BALANCED":
            ctrl.setAuto(0); ctrl.setAuto(1)
        default: break
        }
    }
}

// MARK: - App Entry

@main
struct FanControlApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var ctrl  = FanController()
    @State private var cloak = AcousticCloakingEngine()

    var body: some Scene {
        WindowGroup("Fan Control") {
            ContentView()
                .environment(ctrl)
                .environment(cloak)  // AcousticCloakingPanel reads this
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .toolbar) {}
        }

        MenuBarExtra {
            MenuBarPopover(ctrl: ctrl, cloak: cloak)
        } label: {
            MenuBarLabel(ctrl: ctrl)
        }
        .menuBarExtraStyle(.window)
    }
}
