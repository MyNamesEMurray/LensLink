import Foundation
import AVFoundation
import Combine
import SwiftUI

/// Defaults keys shared between the streamer and the views. Kept out of
/// `Streamer` (which is `@MainActor`) so a `@AppStorage` property
/// initializer can reference them without an isolation hop.
enum StreamerDefaults {
    /// Whether the Live screen shows the health pill. StreamingView owns it
    /// via `@AppStorage`; the streamer reads it to decide whether sampling
    /// health is worth waking SwiftUI for.
    static let showHealth = "showStreamHealth"
    /// Options → Pro interface: the Live screen's cinema-camera layout.
    static let proInterface = "proInterface"
}

/// Glues camera → encoder → network together and exposes state for SwiftUI.
@MainActor
final class Streamer: ObservableObject {
    enum Status: Equatable {
        case idle
        case armed
        case unarmedStandby
        /// Remote start: OBS is connected and can start the camera from
        /// the computer; the camera itself isn't running yet.
        case standby
        case connecting
        case streaming
        /// Connected, camera running, nothing going out: the stream is
        /// held rather than ended, so OBS keeps the source and a resume
        /// is one tap away. Deliberately not an error — the operator (or
        /// iOS, when another app takes the camera) asked for it.
        case paused
        case error(String)

        /// The single canonical status word/phrase used by every surface
        /// (see docs/UI_DESIGN.md §2).
        var displayName: String {
            switch self {
            case .idle: return L("Not connected")
            case .armed: return L("Armed")
            case .unarmedStandby: return L("OBS connected")
            case .standby: return L("Ready")
            case .connecting: return L("Waiting")
            case .streaming: return L("Live")
            case .paused: return L("Paused")
            case .error(let message): return message
            }
        }

        /// The status dot/label colour from the shared palette.
        var tint: Color {
            switch self {
            case .idle: return Theme.idleGrey
            case .armed: return Theme.connectAmber
            case .unarmedStandby: return Theme.connectAmber
            case .standby: return Theme.connectAmber
            case .connecting: return Theme.connectAmber
            case .streaming: return Theme.liveGreen
            case .paused: return Theme.connectAmber
            case .error: return Theme.errorRed
            }
        }
    }

    /// What the Live screen shows once the 10 s idle fuse burns down —
    /// the phone is mounted and nobody is touching it, so the screen can
    /// stop being a control panel. Any touch brings the controls back and
    /// restarts the fuse.
    enum IdleAppearance: String, CaseIterable, Identifiable {
        /// Nothing happens: the controls stay up for the whole stream.
        case standard
        /// Clean feed — the preview alone, no chips, panel or hints, so
        /// the mounted phone reads as a monitor. The tally border stays
        /// (knowing you're on air is not a control), and the health pill
        /// stays if Stats is on, which is how you keep numbers on a
        /// clean screen.
        case clean
        /// Near-black tap-to-wake overlay with the brightness dropped —
        /// the battery saver.
        case dim

        var id: String { rawValue }

        /// UI label, American English per docs/UI_DESIGN.md.
        var displayName: String {
            switch self {
            case .standard: return L("Standard")
            case .clean: return L("Clean feed")
            case .dim: return L("Dim screen")
            }
        }
    }

    enum Stabilization: String, CaseIterable, Identifiable {
        case off
        case standard
        case cinematic

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .off: return L("Off")
            case .standard: return L("Standard")
            case .cinematic: return L("Cinematic (high delay)")
            }
        }

        var mode: AVCaptureVideoStabilizationMode {
            switch self {
            case .off: return .off
            case .standard: return .standard
            case .cinematic: return .cinematic
            }
        }
    }

    /// Anti-flicker: the mains frequency the auto shutter rounds to. Auto
    /// takes it from the phone's Region; iOS has no flicker API.
    enum AntiFlicker: String, CaseIterable, Identifiable {
        case auto
        case hz50 = "50"
        case hz60 = "60"

        var id: String { rawValue }

        var mainsHz: Int {
            switch self {
            case .auto: return Self.regionMainsHz
            case .hz50: return 50
            case .hz60: return 60
            }
        }

        var displayName: String {
            switch self {
            case .auto: return "\(L("Auto")) (\(Self.regionMainsHz) Hz)"
            case .hz50: return "50 Hz"
            case .hz60: return "60 Hz"
            }
        }

        /// Japan is split (west 60 Hz, east 50 Hz); it counts as 60 here.
        private static let sixtyHzRegions: Set<String> = [
            "AG", "AS", "AW", "BM", "BR", "BS", "BZ", "CA", "CO", "CR", "CU",
            "DO", "EC", "FM", "GT", "GU", "GY", "HN", "HT", "JP", "KN", "KR",
            "KY", "LR", "MH", "MP", "MS", "MX", "NI", "PA", "PE", "PH", "PR",
            "PW", "SA", "SR", "SV", "TC", "TT", "TW", "UM", "US", "VE", "VG",
            "VI",
        ]

        static let regionMainsHz: Int =
            sixtyHzRegions.contains(Locale.current.regionCode ?? "US") ? 60 : 50
    }

    /// Shared instance: the SwiftUI scene, the Siri App Intents, and the
    /// lenslink:// URL handler must all drive the same streamer.
    static let shared = Streamer()

    /// Reads the idle-view preference, migrating the "dimWhileStreaming"
    /// switch this setting replaced: it was on by default, so an absent
    /// value means `.dim` too, and only someone who had turned it off
    /// lands on `.standard`.
    private static func storedIdleAppearance(
        _ defaults: UserDefaults) -> IdleAppearance {
        if let raw = defaults.string(forKey: "idleAppearance"),
           let stored = IdleAppearance(rawValue: raw) {
            return stored
        }
        let dimmed = defaults.object(forKey: "dimWhileStreaming") as? Bool
        return (dimmed ?? true) ? .dim : .standard
    }

    // Settings (persisted to UserDefaults)
    @Published var resolution: CameraManager.Resolution {
        didSet { UserDefaults.standard.set(resolution.rawValue, forKey: "resolution") }
    }
    @Published var fps: Int {
        didSet { UserDefaults.standard.set(fps, forKey: "fps") }
    }
    /// The frame rates any picker may offer before the camera's own
    /// filter. 120 and 240 appear only where the camera has them. 24 (cinema) and
    /// 25/50 (PAL) are captured natively — the sensor's frame duration is
    /// set to the rate, nothing is dropped or retimed — so they match a
    /// 24 or 25 fps OBS canvas and edit timeline frame for frame.
    var candidateFrameRates: [Int] {
        [24, 25, 30, 50, 60, 120, 240]
    }

    /// How hard to push the connection (Camera → Bitrate). Balanced is the
    /// table in CameraManager.Resolution.bitrate — sized to be safe on
    /// ordinary Wi-Fi — and the adaptive loop only ever backs off from it.
    /// Maximum starts above it and probes upward while the link stays
    /// clean, to a ceiling set by the transport (USB carries far more
    /// than Wi-Fi), and switches the encoder to its quality-first settings
    /// (see VideoEncoder.maximumQuality) and the full-sensor formats.
    enum StreamQuality: String, CaseIterable, Identifiable {
        case balanced
        case maximum
        var id: String { rawValue }
        var displayName: String {
            switch self {
            case .balanced: return L("Stable")
            case .maximum: return L("Maximum")
            }
        }
    }
    /// Maximum unless the user picks Balanced: the adaptive loop finds
    /// what the link carries and backs off the moment it congests.
    @Published var quality: StreamQuality =
        StreamQuality(rawValue: UserDefaults.standard.string(forKey: Streamer.qualityChoiceKey)
                      ?? "") ?? .maximum {
        didSet {
            UserDefaults.standard.set(quality.rawValue, forKey: Self.qualityChoiceKey)
            updateSensorReadoutPreference()
            // The encoder's settings and the format choice both follow
            // the quality, so a live stream rebuilds like a format change
            // — which also restarts the adaptive loop at the new target.
            if quality != oldValue {
                encoderSpeedFallback = false
            }
            if isStreaming, quality != oldValue {
                reconfigureLiveCapture(formatChanged: true)
            }
            scheduleStateSend()
        }
    }

    // A new key, so every phone starts on the new Maximum default: a
    // value stored by an earlier build predates it.
    private static let qualityChoiceKey = "streamQualityChoice"

    private func updateSensorReadoutPreference() {
        CameraManager.preferFullSensorReadout =
            quality == .maximum
    }

    /// The adaptive loop's watchdog tripped: in Maximum, with the encoder
    /// in quality mode, frames went out well under the capture rate with
    /// the network clean — the encoder itself couldn't keep up. Set for
    /// the rest of the stream; the encoder is rebuilt with speed priority
    /// and everything else Maximum does stays on.
    private var encoderSpeedFallback = false

    /// Quality-over-speed for the encoder: Maximum, within the pixel rate
    /// the hardware handles in that mode, and not after the watchdog has
    /// caught it falling behind.
    private func encoderQualityPriority(width: Int32, height: Int32) -> Bool {
        quality == .maximum && !encoderSpeedFallback
            && VideoEncoder.qualityPriorityAffordable(width: width, height: height,
                                                      fps: Int32(fps))
    }
    /// The cameras this device actually has (Main / Ultra Wide / …).
    let availableLenses: [CameraManager.Lens]
    let lensFactors: [Double]

    @Published var selectedLens: CameraManager.Lens {
        didSet {
            UserDefaults.standard.set(selectedLens.id, forKey: "selectedLens")
            // The outgoing lens's controls are still live here; the
            // reconfigure below resets them for the new one.
            if selectedLens != oldValue {
                rememberCurrentSettings(for: oldValue.id)
            }
            let oldResolution = resolution
            let oldFps = fps
            clampCaptureSettings()
            // Live lens switch: reconfigure capture under the running
            // connection. If clamping changed resolution/fps, the encoder
            // (fixed dimensions) must be rebuilt and OBS re-configured —
            // feeding differently-sized buffers into the old session
            // breaks the stream.
            if isStreaming {
                reconfigureLiveCapture(
                    formatChanged: resolution != oldResolution
                        || fps != oldFps,
                    lensSwitched: selectedLens != oldValue)
            }
        }
    }

    private func reconfigureLiveCapture(formatChanged: Bool,
                                        lensSwitched: Bool = false) {
        // The colour capture actually delivered — the output can refuse
        // 10-bit and degrade to SDR, so everything downstream (encoder,
        // VIDEO_CONFIG, STATE) keys off configure's return, not the ask.
        let color: StreamColor
        do {
            color = try PerfProbe.shared.timed("reconfigure \(captureResolution.rawValue) \(fps) fps") {
                try camera.configure(lens: selectedLens,
                                     resolution: captureResolution,
                                     fps: Int32(fps),
                                     color: activeColor,
                                     wantsDepth: greenScreenEnabled
                                        || activeBlurTest == .depth,
                                     cinematic: activeBlurTest == .cinematic)
            }
        } catch {
            // Never swallow this: a failed reconfigure leaves the session
            // without input/output — a black stream labelled "Live".
            status = .error(error.localizedDescription)
            stopKeepingError()
            return
        }
        resetCameraControls()

        // Same HEVC fallback as start(): the codec setting may have been
        // switched (remotely or locally) to one this device can't encode.
        let activeCodec = (codec == .hevc && !VideoEncoder.isSupported(.hevc))
            ? VideoCodec.h264 : codec
        if let oldEncoder = encoder,
           formatChanged || oldEncoder.codec != activeCodec
               || oldEncoder.color != color {
            rebuildEncoder(codec: activeCodec, color: color)
        } else if greenScreenEnabled || activeBlurTest != .off, let encoder {
            // Lens-only reconfigure while green screen is on: the
            // encoder survives, but the compositor must be rebuilt
            // (fresh depth state for the new lens geometry) and depth
            // availability re-read — Ultra Wide/Telephoto have no
            // depth sibling. Green screen OFF skips this entirely.
            wireCameraToEncoder(encoder, color: color)
        } else {
            // A lens switch with blur off still changes which blur
            // modes can run.
            updateBlurTestStatus(color: color)
        }

        // Re-dress the camera: this path runs for a lens switch (the
        // "launch the front camera and it comes up configured" case) and
        // for any live format/colour change, all of which have just reset
        // the controls above. What this lens was last set to comes back.
        applyRememberedSettings(restoringZoom: !lensSwitched)

        encoder?.requestKeyframe()
        scheduleStateSend()
    }

    /// Tears down the running encoder and builds a fresh one for the
    /// current capture size (fixed-dimension encoders can't follow a
    /// resolution/orientation change), re-announcing the format to OBS.
    private func rebuildEncoder(codec activeCodec: VideoCodec,
                                color: StreamColor) {
        guard let oldEncoder = encoder else { return }
        let size = resolution.size
        let newEncoder = VideoEncoder(
            codec: activeCodec,
            width: size.width, height: size.height,
            fps: Int32(fps),
            bitrate: resolution.bitrate(for: activeCodec, color: color, fps: fps),
            color: color,
            maximumQuality: quality == .maximum,
            qualityPriority: encoderQualityPriority(width: size.width,
                                                    height: size.height))
        // VTCompressionSessionCreate blocks for seconds while the old
        // session still holds a saturated hardware encoder (4K 120 fps
        // Log): free it first, and create the new one off main.
        encoderGeneration += 1
        let generation = encoderGeneration
        oldEncoder.stop {
            let failure: Error?
            do { try newEncoder.start(); failure = nil } catch { failure = error }
            Task { @MainActor [weak self] in
                guard let self, self.isStreaming,
                      self.encoderGeneration == generation else {
                    newEncoder.stop()
                    return
                }
                if let failure {
                    self.status = .error(failure.localizedDescription)
                    self.stopKeepingError()
                    return
                }
                self.installEncoder(newEncoder, size: size,
                                    codec: activeCodec, color: color)
            }
        }
    }

    /// Bumped by every rebuild and stream end, so a rebuild that
    /// finishes after either is dropped.
    private var encoderGeneration = 0

    private func installEncoder(_ newEncoder: VideoEncoder,
                                size: (width: Int32, height: Int32),
                                codec activeCodec: VideoCodec,
                                color: StreamColor) {
        newEncoder.onEncodedFrame = { [weak self] frame in
            self?.client.sendVideoFrame(frame)
        }
        wireCameraToEncoder(newEncoder, color: color)
        encoder = newEncoder
        if isPaused { startPausedStill() }
        client.sendVideoConfig(codec: activeCodec,
                               width: size.width, height: size.height,
                               fps: Int32(fps),
                               color: color)
        startAdaptiveBitrate(
            target: resolution.bitrate(for: activeCodec, color: color, fps: fps))
    }

    /// Points capture output at `encoder`, routed through the green
    /// screen compositor when armed. The arm condition is green screen
    /// ON *and* `color == .sdr` — configure()'s RETURN, not the ask:
    /// the capture degrade path can flip a 10-bit request to SDR, and
    /// green screen's BT.709 green is only correct on the SDR path.
    /// Disarmed keeps the literal pre-green-screen closure, so OFF adds
    /// zero work to the per-frame hot path. Called after every
    /// camera.configure at both closure-assignment sites (start /
    /// rebuildEncoder) plus the lens-only reconfigure while armed.
    private func wireCameraToEncoder(_ encoder: VideoEncoder,
                                     color: StreamColor) {
        if greenScreenEnabled, color == .sdr {
            // A fresh instance per (re)configure: the compositor's
            // Vision request and cached depth map are stream-shaped
            // state, and a lens/format change must not leak a stale
            // depth map into the new geometry. nil = Metal/shader
            // unavailable — stream uncomposited (the compositor logs).
            compositor = FrameCompositor(targetFps: Int32(fps))
        } else if activeBlurTest == .depth, color == .sdr {
            compositor = FrameCompositor(targetFps: Int32(fps),
                                         mode: .backgroundBlur)
        } else {
            compositor = nil
        }
        updateBlurTestStatus(color: color)
        greenScreenDistance.value = Float(greenScreenMaxDistance)
        blurPreviewActive = compositor?.mode == .backgroundBlur
        greenScreenDepthActive = compositor?.mode == .greenScreen
            && camera.depthAssistActive
        if zoom > camera.maxZoomFactor { zoom = camera.maxZoomFactor }
        greenScreenAutoCutoff = 0
        compositor?.onAutoCutoff = { [weak self] metres in
            Task { @MainActor in self?.greenScreenAutoCutoff = Double(metres) }
        }
        let reframe = makeReframeStep()
        if let compositor {
            let preview = compositor.mode == .backgroundBlur ? blurPreview : nil
            camera.onSampleBuffer = { [weak encoder, compositor, reframe,
                                       still = pausedStill,
                                       gate = pauseGate] sampleBuffer in
                guard !gate.value else {
                    still.note(sampleBuffer)
                    return
                }
                // Fail-open is the compositor's contract: any
                // Vision/Metal failure returns the original buffer
                // untouched; nil only on pool exhaustion — drop the
                // frame, never queue.
                guard let composed = compositor.composite(sampleBuffer: sampleBuffer) else {
                    return
                }
                preview?.show(composed)
                if let output = reframe(composed) {
                    // What the still is drawn from is what OBS was
                    // seeing: the composited frame, green screen and all.
                    still.note(output)
                    encoder?.encode(output)
                }
            }
            camera.onDepthData = { [compositor,
                                    distance = greenScreenDistance] depth in
                // Capture queue: the compositor's properties are
                // confined there, so the cutoff crosses over on this
                // ~15 Hz depth path, not per video frame.
                compositor.maxDistance = distance.value
                compositor.updateDepth(depth)
            }
        } else {
            camera.onSampleBuffer = { [weak encoder, reframe,
                                       still = pausedStill,
                                       gate = pauseGate] captured in
                // The gate sits here, at the encoder's input: while a
                // stream is held the camera's frames simply aren't
                // encoded, which leaves the send path free to carry the
                // one frame that should go out — the paused still.
                guard !gate.value else {
                    still.note(captured)
                    return
                }
                guard let sampleBuffer = reframe(captured) else { return }
                still.note(sampleBuffer)
                encoder?.encode(sampleBuffer)
            }
            camera.onDepthData = nil
        }
    }
    @Published var codec: VideoCodec {
        didSet {
            UserDefaults.standard.set(codec.rawValue, forKey: "videoCodec")
            // HLG and Apple Log are 10-bit HEVC Main10 only; switching
            // to H.264 resets the colour to Standard (mirrors the mic
            // toggles' exclusivity).
            if codec == .h264 && colorSetting != .sdr {
                colorSetting = .sdr
            }
        }
    }
    /// The colour pipeline the user chose: Standard (8-bit BT.709),
    /// HDR (10-bit HLG), or Apple Log (10-bit, iOS 17+). Non-Standard is
    /// HEVC only — choosing it forces the codec — and it degrades to SDR
    /// (never a dead stream) when the device or the current lens/format
    /// can't capture it; see `activeColor`.
    @Published var colorSetting: StreamColor {
        didSet {
            UserDefaults.standard.set(colorSetting.rawValue,
                                      forKey: "streamColor")
            if colorSetting != .sdr && codec != .hevc {
                codec = .hevc
            }
            // Green screen is SDR-only (its composite paints BT.709
            // video-range green): choosing HDR or Apple Log turns it
            // off — the mirror of greenScreenEnabled forcing Standard.
            // No re-entry: that didSet only ever writes
            // `colorSetting = .sdr`, which this `!= .sdr` branch never
            // matches, so the codec/colour/green-screen triangle
            // terminates.
            if colorSetting != .sdr && greenScreenEnabled {
                greenScreenEnabled = false
            }
            // The capture pixel format and the encoder profile both
            // follow the colour, so a live stream rebuilds like a
            // format change.
            if isStreaming && colorSetting != oldValue {
                reconfigureLiveCapture(formatChanged: true)
            }
        }
    }
    /// Virtual green screen: the phone segments the person (optionally
    /// depth-gated) and paints everything else chroma green *before*
    /// encoding, so the wire carries ordinary video and OBS keys it
    /// like a physical green screen (docs/PROTOCOL.md §7–8). SDR-only:
    /// enabling forces Standard colour, and picking a non-SDR colour
    /// turns this off (see colorSetting's didSet for why the pair
    /// terminates).
    @Published var greenScreenEnabled: Bool {
        didSet {
            UserDefaults.standard.set(greenScreenEnabled,
                                      forKey: "greenScreen")
            if greenScreenEnabled { greenScreenOffered = true }
            var reconfigured = false
            if greenScreenEnabled && reframeHQ {
                reframeHQ = false
                reconfigured = isStreaming
            }
            if greenScreenEnabled && colorSetting != .sdr {
                // Forcing Standard runs colorSetting's didSet, which
                // reconfigures a live stream itself (with green screen
                // already on) — the else-if keeps one toggle to one
                // reconfigure.
                colorSetting = .sdr
            } else if isStreaming && greenScreenEnabled != oldValue
                        && colorSetting == .sdr && !reconfigured {
                // Arm/disarm changes the capture wiring and the depth
                // request (wantsDepth), so a live change rebuilds like
                // a format change. The colorSetting == .sdr guard skips
                // the redundant rebuild when this didSet was ENTERED
                // from colorSetting.didSet (a non-SDR pick disarming
                // green screen): that caller reconfigures for the new
                // colour right after we return — without the guard, one
                // user action would tear the session down twice.
                reconfigureLiveCapture(formatChanged: true)
            }
        }
    }
    /// Background blur test (TestFlight only; the Live screen and the
    /// web panel switch it): our own depth blur on the compositor, or
    /// Apple's Cinematic video. Green screen wins when both are on.
    enum BlurTest: String, CaseIterable { case off, depth, cinematic }
    @Published var blurTest = BlurTest(
        rawValue: UserDefaults.standard.string(forKey: "perf.blurTest") ?? "") ?? .off {
        didSet {
            UserDefaults.standard.set(blurTest.rawValue, forKey: "perf.blurTest")
            PerfProbe.shared.log("blur test \(blurTest.rawValue)")
            if isStreaming && blurTest != oldValue && !greenScreenEnabled {
                reconfigureLiveCapture(formatChanged: true)
            }
        }
    }
    /// The blur modes the running stream's lens and format can run,
    /// `.off` first; empty while not streaming, outside TestFlight, or
    /// with green screen on (the control hides).
    @Published private(set) var blurModes: [BlurTest] = []
    /// Depth blur is armed, so the Live preview shows its frames.
    @Published private(set) var blurPreviewActive = false
    let blurPreview = BlurPreviewSink()
    /// The mode in force: the pick, or Off where the pick can't run.
    var effectiveBlur: BlurTest { blurModes.contains(blurTest) ? blurTest : .off }
    private var activeBlurTest: BlurTest {
        PerfProbe.available && !greenScreenEnabled ? blurTest : .off
    }

    private func updateBlurTestStatus(color: StreamColor) {
        let format = "\(captureResolution.rawValue) \(fps) fps"
        if PerfProbe.available && !greenScreenEnabled {
            var modes: [BlurTest] = [.off]
            if color == .sdr { modes.append(.depth) }
            if CameraManager.supportsCinematic(resolution: captureResolution,
                                               fps: Int32(fps), lens: selectedLens,
                                               color: color) {
                modes.append(.cinematic)
            }
            blurModes = modes
        } else {
            blurModes = []
        }
        let blurTestStatus: String
        switch activeBlurTest {
        case .off:
            blurTestStatus = greenScreenEnabled && blurTest != .off
                ? "Off: green screen is on" : "Off"
        case .depth:
            if compositor == nil {
                blurTestStatus = color == .sdr
                    ? "Depth blur failed to start (Metal)"
                    : "Depth blur needs Standard colour"
            } else if camera.depthAssistActive {
                blurTestStatus = "Depth blur on, with depth at \(format)"
            } else {
                blurTestStatus = "Depth blur on, person mask only: no depth at \(format) on this lens"
            }
        case .cinematic:
            if camera.cinematicActive {
                blurTestStatus = "Cinematic on at \(format)"
            } else if #available(iOS 26.0, *) {
                blurTestStatus = "Cinematic not available at \(format) on this lens: needs Main or front lens, 1080p or 4K at 30 fps"
            } else {
                blurTestStatus = "Cinematic needs iOS 26"
            }
        }
        PerfProbe.shared.log("blur test: \(blurTestStatus)")
    }

    /// Whether the live view and remote UIs offer the green screen
    /// toggle this stream: on at start, or turned on since. A hold that
    /// turns it off mid-stream keeps the toggle, so it can come back.
    @Published private(set) var greenScreenOffered = false
    /// Depth-assisted max subject distance in metres: anything farther
    /// is background even where the person mask disagrees. 0 = no
    /// cutoff ("All"), `autoSubjectDistance` (-1) = Auto, which keeps
    /// the cutoff just behind the person; otherwise 0.5–5.0. A live
    /// change only updates the compositor's shader parameter (via
    /// `greenScreenDistance`, on the capture queue) — no reconfigure.
    @Published var greenScreenMaxDistance: Double {
        didSet {
            UserDefaults.standard.set(greenScreenMaxDistance,
                                      forKey: "greenScreenMaxDistance")
            greenScreenDistance.value = Float(greenScreenMaxDistance)
            scheduleStateSend()
        }
    }
    /// True while the live stream is green-screen composited *and*
    /// depth assist actually armed (TrueDepth front / LiDAR rear Main
    /// lens with a depth-capable format). The Live screen's Subject
    /// distance row keys off this; segmentation-only streams hide it.
    @Published private(set) var greenScreenDepthActive = false
    static let autoSubjectDistance = -1.0
    /// Where Auto has put the cutoff, in metres; 0 until it has measured
    /// someone.
    @Published private(set) var greenScreenAutoCutoff = 0.0
    /// The colour pipeline the next capture/encode will use — the single
    /// source of truth every configure/encoder/config-send site reads.
    var activeColor: StreamColor { color(for: resolution, fps: fps) }

    /// `activeColor`'s degrade rule, parameterised so remote format
    /// requests can be validated for a combo before it's applied: the
    /// chosen colour falls back to SDR — never to a black stream, and
    /// never sideways to the other 10-bit pipeline (a Log stream that
    /// silently turned HLG would be graded wrong; predictable beats
    /// clever) — when the encoder can't do Main10 or the combo has no
    /// matching capture format. Below iOS 17 Apple Log has no capture
    /// formats at all, so `.log` can never survive this check there.
    private func color(for resolution: CameraManager.Resolution,
                       fps: Int) -> StreamColor {
        guard colorSetting != .sdr, VideoEncoder.hdrSupported,
              CameraManager.supports(resolution: resolution, fps: Int32(fps),
                                     lens: selectedLens,
                                     color: colorSetting) else {
            return .sdr
        }
        return colorSetting
    }
    /// What the Live screen becomes once you stop touching it, and
    /// whether the Setup screen's standby dim runs at all (only `.dim`
    /// does — a form has no feed to keep clean).
    @Published var idleAppearance: IdleAppearance {
        didSet {
            UserDefaults.standard.set(idleAppearance.rawValue,
                                      forKey: "idleAppearance")
        }
    }
    /// Send phone-mic audio as a lip-sync calibration reference (never
    /// played out — the plugin correlates it against your real mic).
    /// Mutually exclusive with `sendMicAudio` — one mic, one role.
    @Published var sendAudioReference: Bool {
        didSet {
            UserDefaults.standard.set(sendAudioReference, forKey: "sendAudioReference")
            if sendAudioReference && sendMicAudio {
                sendMicAudio = false
            }
        }
    }
    /// Send phone-mic audio as the OBS source's *playable* audio — the
    /// phone as a wireless microphone.
    @Published var sendMicAudio: Bool {
        didSet {
            UserDefaults.standard.set(sendMicAudio, forKey: "sendMicAudio")
            if sendMicAudio && sendAudioReference {
                sendAudioReference = false
            }
        }
    }
    /// Which microphone feeds the capture (an `AudioReference.MicOption`
    /// id; "auto" = system routing). Hot-switchable mid-stream, from the
    /// Live screen or the web panel's mic row.
    @Published var selectedMicID: String {
        didSet {
            UserDefaults.standard.set(selectedMicID, forKey: "selectedMic")
            audioReference?.preferredMicID = selectedMicID
            if audioReference != nil {
                AudioReference.select(micID: selectedMicID)
            }
            scheduleStateSend()
        }
    }
    /// Selectable mics. Cached: reading the list is a blocking call to
    /// the audio server, too slow for a view body or every STATE send.
    /// Refreshed off main on route changes and when mic capture starts.
    @Published private(set) var micOptions = [AudioReference.MicOption(id: "auto", name: "Auto (iOS default)")]

    private func refreshMicOptions() {
        DispatchQueue.global(qos: .utility).async {
            let mics = AudioReference.availableMics()
            Task { @MainActor [weak self] in
                guard let self, self.micOptions != mics else { return }
                self.micOptions = mics
                self.scheduleStateSend()
            }
        }
    }
    @Published var armOnOpen: Bool {
        didSet {
            UserDefaults.standard.set(armOnOpen, forKey: "armOnOpen")
        }
    }
    @Published var micPermissionDenied = false
    /// Whether the listener is advertising over Bonjour (nil = not
    /// listening). false = iOS denied Local Network permission and the
    /// app fell back to a plain listener — the Connect screen points at
    /// the Settings toggle so the OBS dropdown's silence is explained.
    @Published private(set) var discoverable: Bool?

    private let localNetworkPrompt = LocalNetworkPrompt()
    private var localNetworkPrompted = false

    /// The advertise was denied. Advertising never presents the Local
    /// Network dialog (or creates the Settings toggle) by itself — run
    /// the one-shot browse that does, once per launch. If the user
    /// grants, bounce the idle listener so it comes back advertising; a
    /// live stream keeps its connection and advertises from next start.
    private func promptForLocalNetwork() {
        guard !localNetworkPrompted else { return }
        localNetworkPrompted = true
        localNetworkPrompt.trigger { [weak self] granted in
            Task { @MainActor [weak self] in
                guard let self, granted, !self.isStreaming else { return }
                self.stopStandby()
                self.updateStandby()
            }
        }
    }

    // Live camera controls (also driven remotely via CONTROL packets)
    @Published var zoom: CGFloat = 1 {
        didSet {
            camera.setZoom(zoom)
            scheduleStateSend()
        }
    }
    @Published var exposureBias: Float = 0 {
        didSet {
            camera.setExposureBias(exposureBias)
            scheduleStateSend()
        }
    }
    enum FocusSetting: Equatable {
        case auto
        case locked
    }
    /// Faces first while focus is on auto: the camera keeps focus and
    /// exposure on the faces it sees. A tap point outranks it until the
    /// scene changes; a lock ignores it. Always on at launch (no app
    /// setting); remote surfaces can still turn it off for the session.
    @Published var faceFocus: Bool = true {
        didSet {
            camera.setFaceDrivenFocus(faceFocus)
            scheduleStateSend()
        }
    }
    /// The 180° rule for auto exposure (`CameraManager.setNaturalBlur`).
    /// Always on at launch (no app setting); the Shutter chip's button
    /// and the web panel can still turn it off for the session.
    @Published var naturalBlur: Bool = true {
        didSet {
            camera.setNaturalBlur(naturalBlur)
            scheduleStateSend()
        }
    }
    @Published var antiFlicker: AntiFlicker =
        AntiFlicker(rawValue: UserDefaults.standard.string(forKey: "antiFlicker") ?? "") ?? .auto {
        didSet {
            UserDefaults.standard.set(antiFlicker.rawValue, forKey: "antiFlicker")
            camera.setMainsHz(antiFlicker.mainsHz)
            scheduleStateSend()
        }
    }
    @Published var stabilization: Stabilization =
        Stabilization(rawValue: UserDefaults.standard.string(forKey: "stabilization") ?? "") ?? .off {
        didSet {
            UserDefaults.standard.set(stabilization.rawValue, forKey: "stabilization")
            camera.setStabilization(stabilization.mode)
            scheduleStateSend()
        }
    }
    @Published var focusSetting: FocusSetting = .auto {
        didSet {
            applyFocus()
            scheduleStateSend()
        }
    }
    @Published var lensPosition: Float = 0.5 {
        didSet {
            if focusSetting == .locked { applyFocus() }
            scheduleStateSend()
        }
    }
    @Published var flashlightOn: Bool = false {
        didSet {
            camera.setFlashlight(flashlightOn ? flashlightLevel : 0)
            scheduleStateSend()
        }
    }
    /// The lens row's Flashlight dial, 0.01 to 1. Remembered, so the
    /// light comes back at the brightness it was left at.
    @Published var flashlightLevel: Float =
        (UserDefaults.standard.object(forKey: "flashlightLevel") as? NSNumber)?.floatValue ?? 1 {
        didSet {
            UserDefaults.standard.set(flashlightLevel, forKey: "flashlightLevel")
            if flashlightOn { camera.setFlashlight(flashlightLevel) }
            scheduleStateSend()
        }
    }
    enum WhiteBalanceSetting: Equatable {
        case auto
        case locked
    }
    @Published var whiteBalanceSetting: WhiteBalanceSetting = .auto {
        didSet {
            if whiteBalanceSetting == .auto { whiteBalanceTint = 0 }
            applyWhiteBalance()
            scheduleStateSend()
        }
    }
    /// Colour temperature (Kelvin) used while white balance is locked.
    @Published var whiteBalanceTemperature: Float = 5000 {
        didSet {
            if whiteBalanceSetting == .locked { applyWhiteBalance() }
            scheduleStateSend()
        }
    }
    @Published var whiteBalanceTint: Float = 0 {
        didSet {
            if whiteBalanceSetting == .locked { applyWhiteBalance() }
            scheduleStateSend()
        }
    }

    func calibrateWhiteBalance(at devicePoint: CGPoint = CGPoint(x: 0.5, y: 0.5)) {
        camera.calibrateWhiteBalance(at: devicePoint, completion: calibrationDone)
    }

    /// The web panel's eyedropper: a point in the streamed picture.
    func calibrateWhiteBalance(atPicture point: CGPoint) {
        camera.calibrateWhiteBalance(atPicture: point, completion: calibrationDone)
    }

    private var calibrationDone:
        (AVCaptureDevice.WhiteBalanceTemperatureAndTintValues?) -> Void {
        { [weak self] values in
            Task { @MainActor [weak self] in
                guard let self, let values else { return }
                self.keepingCalibratedGains = true
                self.whiteBalanceSetting = .locked
                self.whiteBalanceTint = min(max(values.tint, -150), 150)
                self.whiteBalanceTemperature = values.temperature
                self.keepingCalibratedGains = false
            }
        }
    }
    /// ISO and shutter each on auto or by hand. Both on auto is iOS's
    /// own auto exposure; one by hand runs the other from the meter
    /// (`CameraManager.setPriorityExposure`).
    struct ExposureSetting: Equatable {
        var isoManual = false
        var shutterManual = false
        static let auto = ExposureSetting()
        static let manual = ExposureSetting(isoManual: true, shutterManual: true)
    }
    @Published var exposureSetting: ExposureSetting = .auto {
        didSet {
            applyExposure()
            scheduleStateSend()
        }
    }
    @Published var iso: Float = 200 {
        didSet {
            if exposureSetting.isoManual { applyExposure() }
            scheduleStateSend()
        }
    }
    @Published var shutterSeconds: Double = 1.0 / 60 {
        didSet {
            if exposureSetting.shutterManual { applyExposure() }
            scheduleStateSend()
        }
    }

    // MARK: - Pro interface

    /// The Live screen's cinema-camera layout (Options → Pro interface).
    @Published var proInterface: Bool =
        UserDefaults.standard.bool(forKey: StreamerDefaults.proInterface) {
        didSet {
            UserDefaults.standard.set(proInterface, forKey: StreamerDefaults.proInterface)
            updateScopeTools()
        }
    }

    /// What the phone draws over its own preview (docs/PROTOCOL.md
    /// `monitor`). Never part of the stream; remembered across launches.
    struct MonitorSettings: Codable, Equatable {
        var guide = Guide.off
    }

    enum Guide: String, Codable, CaseIterable, Identifiable {
        case off
        case grid
        case wide = "2.39"
        case flat = "1.85"
        case academy = "4:3"
        var id: String { rawValue }
        /// Picture width over height, for the frame-line guides.
        var aspect: CGFloat? {
            switch self {
            case .wide: return 2.39
            case .flat: return 1.85
            case .academy: return 4.0 / 3.0
            case .off, .grid: return nil
            }
        }
    }

    private static let monitorKey = "monitorSettings"

    @Published var monitor: MonitorSettings = {
        guard let data = UserDefaults.standard.data(forKey: Streamer.monitorKey),
              let stored = try? JSONDecoder().decode(MonitorSettings.self, from: data)
        else { return MonitorSettings() }
        return stored
    }() {
        didSet {
            if let data = try? JSONEncoder().encode(monitor) {
                UserDefaults.standard.set(data, forKey: Self.monitorKey)
            }
            updateScopeTools()
            scheduleStateSend()
        }
    }

    /// The Pro interface's mic meter.
    let scope = MonitorScope()

    private func updateScopeTools() {
        let metering = proInterface
        scope.updateTools { $0.metering = metering }
    }

    /// Colour pipelines this phone can stream, for `set_format`'s `color`.
    var colorOptions: [StreamColor] {
        guard VideoEncoder.hdrSupported else { return [.sdr] }
        return CameraManager.appleLogCaptureAvailable ? [.sdr, .hlg, .log] : [.sdr, .hlg]
    }

    /// A remote focus pull in flight (`focus` with `rampSeconds`).
    private var focusRamp: Task<Void, Never>?

    /// Moves focus to `target` over `seconds`, locking it as it goes.
    func pullFocus(to target: Float, over seconds: Double) {
        focusRamp?.cancel()
        let start = lensPosition
        focusSetting = .locked
        guard seconds > 0 else {
            lensPosition = target
            return
        }
        focusRamp = Task { @MainActor [weak self] in
            let begun = Date()
            while !Task.isCancelled {
                let t = min(Date().timeIntervalSince(begun) / seconds, 1)
                // Ease in and out: a pull that starts and lands softly.
                let eased = Float(t * t * (3 - 2 * t))
                self?.lensPosition = start + (target - start) * eased
                if t >= 1 { break }
                try? await Task.sleep(nanoseconds: 33_000_000)
            }
        }
    }

    private var batterySink: AnyCancellable?
    private var thermalObserver: NSObjectProtocol?

    private static func thermalName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        default: return "nominal"
        }
    }

    // MARK: - Remembered camera settings

    /// What a camera was last set to — exposure, white balance, zoom and
    /// focus — kept per lens across streams and lens switches, so a shot
    /// dialled in once stays dialled in. No names, no screen: the Camera
    /// app doesn't ask you to save looks either, it just remembers.
    /// Always on; there is no setting.
    struct RememberedSettings: Codable {
        var exposureManual: Bool
        var isoManual: Bool?
        var shutterManual: Bool?
        var exposureBias: Float
        var iso: Float
        var shutterSeconds: Double
        var whiteBalanceLocked: Bool
        var whiteBalanceTemperature: Float
        var whiteBalanceTint: Float?
        var zoom: Double
        var focusLocked: Bool
        var lensPosition: Float
    }

    private static let rememberedSettingsKey = "rememberedCameraSettings"

    /// Always on (no setting).
    private let rememberCameraSettings = true

    private func rememberedSettings() -> [String: RememberedSettings] {
        guard let data = UserDefaults.standard.data(
                forKey: Self.rememberedSettingsKey),
              let stored = try? JSONDecoder().decode(
                [String: RememberedSettings].self, from: data) else {
            return [:]
        }
        return stored
    }

    /// Stores the live controls under the lens they belong to. Called
    /// from the debounced STATE send (so every change while streaming
    /// lands within a moment) and once more at stop.
    private func rememberCurrentSettings(for lensID: String) {
        guard rememberCameraSettings, isStreaming else { return }
        var stored = rememberedSettings()
        stored[lensID] = RememberedSettings(
            exposureManual: exposureSetting != .auto,
            isoManual: exposureSetting.isoManual,
            shutterManual: exposureSetting.shutterManual,
            exposureBias: exposureBias,
            iso: iso,
            shutterSeconds: shutterSeconds,
            whiteBalanceLocked: whiteBalanceSetting == .locked,
            whiteBalanceTemperature: whiteBalanceTemperature,
            whiteBalanceTint: whiteBalanceTint,
            zoom: Double(zoom),
            focusLocked: focusSetting == .locked,
            lensPosition: lensPosition)
        if let data = try? JSONEncoder().encode(stored) {
            UserDefaults.standard.set(data, forKey: Self.rememberedSettingsKey)
        }
    }

    /// Puts a camera back the way it was left. Called after
    /// `resetCameraControls` at stream start and after a live lens
    /// switch; silent when nothing is stored or the switch is off. The
    /// didSets clamp every value to the running format's real limits.
    private func applyRememberedSettings(restoringZoom: Bool = true) {
        guard rememberCameraSettings,
              let saved = rememberedSettings()[selectedLens.id] else { return }
        // Values before the mode: the mode's didSet is what pushes them
        // to the device, so setting it last applies the pair in one go
        // instead of briefly running the old ISO.
        exposureBias = saved.exposureBias
        iso = saved.iso
        shutterSeconds = saved.shutterSeconds
        exposureSetting = ExposureSetting(
            isoManual: saved.isoManual ?? saved.exposureManual,
            shutterManual: saved.shutterManual ?? saved.exposureManual)
        whiteBalanceTemperature = saved.whiteBalanceTemperature
        whiteBalanceSetting = saved.whiteBalanceLocked ? .locked : .auto
        whiteBalanceTint = saved.whiteBalanceTint ?? 0
        if restoringZoom {
            zoom = min(max(CGFloat(saved.zoom), 1), camera.maxZoomFactor)
        }
        lensPosition = saved.lensPosition
        focusSetting = saved.focusLocked ? .locked : .auto
        scheduleStateSend()
    }

    private var keepingCalibratedGains = false

    private func applyWhiteBalance() {
        guard !keepingCalibratedGains else { return }
        switch whiteBalanceSetting {
        case .auto:
            camera.setAutoWhiteBalance()
        case .locked:
            camera.lockWhiteBalance(temperature: whiteBalanceTemperature,
                                    tint: whiteBalanceTint)
        }
    }

    private func applyExposure() {
        switch exposureSetting {
        case .auto:
            camera.setAutoExposure()
        case .manual:
            camera.setManualExposure(iso: iso, shutterSeconds: shutterSeconds)
        default:
            camera.setPriorityExposure(
                iso: exposureSetting.isoManual ? iso : nil,
                shutterSeconds: exposureSetting.shutterManual ? shutterSeconds : nil)
        }
    }

    /// Tap-to-focus from the Live screen. Routed through here (not straight
    /// to the camera) so a focus tap keeps a manual ISO/shutter lock intact.
    func focusAndExpose(at devicePoint: CGPoint) {
        if focusSetting == .locked { focusSetting = .auto }
        camera.focusAndExpose(at: devicePoint,
                              includeExposure: exposureSetting == .auto)
    }

    /// Long press on the Live screen: pins the point, so auto focus and
    /// exposure keep metering that spot of the frame until a tap or a
    /// focus mode change lets it go.
    func lockFocusAndExposure(at devicePoint: CGPoint) {
        if focusSetting == .locked { focusSetting = .auto }
        camera.focusAndExpose(at: devicePoint,
                              includeExposure: exposureSetting == .auto,
                              pinned: true)
    }

    /// Auto's shutter as a lock freezes it: snapped to anti-flicker's
    /// n / (2 × mains) like the auto cap, so a lock never lands on an
    /// odd reading such as 1/143. Values set by hand are never snapped.
    private func frozenShutter(_ live: CameraManager.LiveValues) -> Double {
        CameraManager.flickerSafe(live.shutterSeconds, mainsHz: camera.mainsHz,
                                  longest: camera.maxShutterSeconds(fps: Int32(fps)))
    }

    /// What the tray's lock button freezes. ISO and shutter lock one at
    /// a time from their own chips; `exposure` is the pair, for the EV
    /// chip and Lock all.
    enum LockTarget {
        case exposure, iso, shutter, whiteBalance, focus
    }

    var lockTargets: [LockTarget] {
        [LockTarget.exposure, .whiteBalance, .focus].filter {
            switch $0 {
            case .whiteBalance: return camera.supportsWhiteBalanceLock
            case .focus: return true
            default: return camera.supportsManualExposure
            }
        }
    }

    func isLocked(_ target: LockTarget) -> Bool {
        switch target {
        case .exposure: return exposureSetting == .manual
        case .iso: return exposureSetting.isoManual
        case .shutter: return exposureSetting.shutterManual
        case .whiteBalance: return whiteBalanceSetting == .locked
        case .focus: return focusSetting == .locked
        }
    }

    var allLocked: Bool { lockTargets.allSatisfy(isLocked) }

    /// Locking freezes what auto is doing right now, so the picture
    /// doesn't jump; values go in before the mode, whose didSet applies
    /// them in one go.
    func setLocked(_ target: LockTarget, _ locked: Bool) {
        guard locked != isLocked(target) else { return }
        guard locked else {
            switch target {
            case .exposure: exposureSetting = .auto
            case .iso: exposureSetting.isoManual = false
            case .shutter: exposureSetting.shutterManual = false
            case .whiteBalance: whiteBalanceSetting = .auto
            case .focus: focusSetting = .auto
            }
            return
        }
        let live = camera.liveValues
        switch target {
        case .exposure:
            if let live {
                let shutter = exposureSetting.shutterManual ? shutterSeconds : frozenShutter(live)
                // ISO takes up the snap, so the picture keeps its brightness.
                if !exposureSetting.isoManual {
                    let range = camera.isoRange
                    iso = min(max(live.iso * Float(live.shutterSeconds / shutter),
                                  range.lowerBound), range.upperBound)
                }
                shutterSeconds = shutter
            }
            exposureSetting = .manual
        case .iso:
            if let live { iso = live.iso }
            exposureSetting.isoManual = true
        case .shutter:
            if let live { shutterSeconds = frozenShutter(live) }
            exposureSetting.shutterManual = true
        case .whiteBalance:
            if let live {
                whiteBalanceTemperature = live.temperature
                whiteBalanceTint = min(max(live.tint, -150), 150)
            }
            whiteBalanceSetting = .locked
        case .focus:
            if let lens = live?.lensPosition { lensPosition = lens }
            focusSetting = .locked
        }
    }

    func setAllLocked(_ locked: Bool) {
        lockTargets.forEach { setLocked($0, locked) }
    }

    /// Debounced push of the control state to the plugin (for its web UI).
    private var stateSendPending = false

    private func scheduleStateSend() {
        guard isStreaming, !stateSendPending else { return }
        stateSendPending = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard let self else { return }
            self.stateSendPending = false
            guard self.isStreaming else { return }
            self.client.sendState(self.controlStateSnapshot())
            self.rememberCurrentSettings(for: self.selectedLens.id)
        }
    }

    private func controlStateSnapshot() -> [String: Any] {
        let (resolutions, frameRates) = formatCapabilities()
        // The running encoder is ground truth for what's on the wire —
        // capture may have degraded HLG to SDR (see configure) — and the
        // settings' intent covers the idle case.
        let color = encoder?.color ?? activeColor
        // While HLG or Apple Log is active the only valid codec is HEVC;
        // advertising just it makes remote UIs refuse h264 switches
        // through the existing set_format validation machinery.
        let codecs: [String]
        switch color {
        case .sdr:
            codecs = VideoCodec.allCases
                .filter { VideoEncoder.isSupported($0) }
                .map { $0.rawValue }
        case .hlg, .log:
            codecs = [VideoCodec.hevc.rawValue]
        }
        var state: [String: Any] = [
            "paused": isPaused,
            "pauseReason": pauseReason?.rawValue ?? "",
            "zoom": Double(zoom),
            "maxZoom": Double(camera.maxZoomFactor),
            "exposureBias": Double(exposureBias),
            "focusMode": focusSetting == .locked ? "locked" : "auto",
            "lensPosition": Double(lensPosition),
            "faceFocus": faceFocus,
            "naturalBlur": naturalBlur,
            "antiFlicker": antiFlicker.rawValue,
            "supportsFaceFocus": camera.supportsFaceDrivenFocus,
            "flashlight": flashlightOn,
            "flashlightLevel": Double(flashlightLevel),
            "hasFlashlight": camera.hasFlashlight,
            "camera": selectedLens.position == .front ? "front" : "back",
            "lens": selectedLens.label,
            "lenses": availableLenses.map { $0.label },
            // White balance / manual exposure (docs/PROTOCOL.md §8); the
            // supports* flags let remote UIs hide what this camera lacks.
            "whiteBalanceMode": whiteBalanceSetting == .locked ? "locked" : "auto",
            "whiteBalanceTemperature": Double(whiteBalanceTemperature),
            "whiteBalanceTint": Double(whiteBalanceTint),
            "supportsWhiteBalanceLock": camera.supportsWhiteBalanceLock,
            "exposureMode": exposureSetting == .auto ? "auto" : "manual",
            "isoMode": exposureSetting.isoManual ? "manual" : "auto",
            "shutterMode": exposureSetting.shutterManual ? "manual" : "auto",
            "iso": Double(iso),
            "minISO": Double(camera.isoRange.lowerBound),
            "maxISO": Double(camera.isoRange.upperBound),
            "shutterSeconds": shutterSeconds,
            "minShutterSeconds": camera.minShutterSeconds,
            "maxShutterSeconds": camera.maxShutterSeconds(fps: Int32(fps)),
            "supportsManualExposure": camera.supportsManualExposure,
            // Format state + what this lens supports, so remote UIs can
            // offer set_format pickers with only valid choices.
            "resolution": resolution.rawValue,
            "fps": fps,
            "codec": (encoder?.codec ?? codec).rawValue,
            "resolutions": resolutions,
            "frameRates": frameRates,
            "codecs": codecs,
            "quality": quality.rawValue,
            "stabilization": stabilization.rawValue,
            "lensFactors": lensFactors,
        ]
        if camera.maxZoomFactor > 1,
           let crop = CameraManager.nativeCropZoomFactor(
               resolution: captureResolution, fps: Int32(fps), color: activeColor) {
            state["cropZoom"] = Double(crop)
        }
        // Absent = SDR — remote UIs key off the keys' absence, and an
        // SDR snapshot must look exactly as it did before HDR existed.
        // HLG keeps the original "hdr" flag byte-for-byte; Apple Log is
        // announced as "color": "log" instead (and never "hdr" — a Log
        // stream is scene-referred, not display HDR).
        switch color {
        case .sdr:
            break
        case .hlg:
            state["hdr"] = true
        case .log:
            state["color"] = StreamColor.log.rawValue
        }
        // Green screen (docs/PROTOCOL.md §8): the support flag is
        // advertised while the stream offers green screen (remote UIs
        // gate their row on it); the
        // live keys appear only while actually armed — the compositor,
        // not the setting, is the truth — so a snapshot with green
        // screen off matches today's apart from supportsGreenScreen.
        if Self.reframeAvailable {
            state["supportsReframe"] = true
            if biggerCaptureResolution != nil { state["supportsReframeHQ"] = true }
            if reframeHQ { state["reframeHQ"] = true }
            if reframeWindow.isActive {
                state["reframe"] = ["zoom": reframeWindow.zoom,
                                    "x": reframeWindow.x, "y": reframeWindow.y]
            }
        }
        state["supportsGreenScreen"] = greenScreenOffered
        if !blurModes.isEmpty {
            state["blur"] = effectiveBlur.rawValue
            state["blurModes"] = blurModes.map(\.rawValue)
        }
        if compositor?.mode == .greenScreen {
            state["greenScreen"] = true
            // Only when true: absent reads as false to every truthiness
            // consumer, and each byte matters — an OLD plugin's STATE
            // cache is 1024 bytes with silent truncation, so the armed
            // snapshot should grow as little as possible.
            if camera.depthAssistActive {
                state["greenScreenDepth"] = true
            }
            if greenScreenMaxDistance != 0 {
                state["greenScreenMaxDistance"] = greenScreenMaxDistance
            }
        }
        // Mic picker (docs/PROTOCOL.md §8): only while the phone mic is
        // live as the source's audio — remote UIs key their row off
        // micEnabled, and the list is only meaningful with capture up.
        if VideoEncoder.hdrSupported {
            state["colors"] = runnableColors().map { $0.rawValue }
        }
        if let percent = BatteryMonitor.shared.percent {
            state["battery"] = percent
        }
        state["thermal"] = Self.thermalName(ProcessInfo.processInfo.thermalState)
        state["monitor"] = [
            "guide": monitor.guide.rawValue,
        ] as [String: Any]
        if sendMicAudio, audioReference != nil {
            state["micEnabled"] = true
            state["mic"] = selectedMicID
            state["mics"] = micOptions.map { ["id": $0.id, "name": $0.name] }
        }
        return state
    }

    /// Capability lists for the STATE snapshot. Cached per lens+resolution:
    /// `CameraManager.supports` walks the device's format table, and the
    /// snapshot is resent on every (debounced) control change — e.g. for
    /// the whole length of a zoom drag.
    private var capabilityCache: (key: String, resolutions: [String], frameRates: [Int])?
    private var colorCache: (key: String, colors: [StreamColor])?

    /// The colours the current resolution and frame rate can capture, so
    /// remote UIs never offer one that would fall back to SDR.
    private func runnableColors() -> [StreamColor] {
        let key = "\(selectedLens.id)|\(resolution.rawValue)|\(fps)"
        if let cached = colorCache, cached.key == key { return cached.colors }
        let colors = colorOptions.filter {
            $0 == .sdr || CameraManager.supports(resolution: resolution, fps: Int32(fps),
                                                 lens: selectedLens, color: $0)
        }
        colorCache = (key, colors)
        return colors
    }

    private func formatCapabilities() -> ([String], [Int]) {
        // The colour is part of the key: changing the colour choice
        // changes which combos are supported, and a stale list would let
        // remote UIs offer combos the 10-bit pipelines can't capture.
        let color = activeColor
        let key = "\(selectedLens.id)|\(resolution.rawValue)|\(color.rawValue)"
        if let cached = capabilityCache, cached.key == key {
            return (cached.resolutions, cached.frameRates)
        }
        let resolutions = CameraManager.Resolution.allCases.filter {
            CameraManager.supports(resolution: $0, fps: 30, lens: selectedLens,
                                   color: color)
        }.map { $0.rawValue }
        let frameRates = candidateFrameRates.filter {
            CameraManager.supports(resolution: resolution, fps: Int32($0),
                                   lens: selectedLens, color: color)
        }
        capabilityCache = (key, resolutions, frameRates)
        return (resolutions, frameRates)
    }

    private func applyFocus() {
        switch focusSetting {
        case .auto:
            camera.setContinuousAutoFocus(
                resetExposure: exposureSetting == .auto)
        case .locked:
            camera.lockFocus(lensPosition: lensPosition)
        }
    }

    private func resetCameraControls() {
        zoom = 1
        exposureBias = 0
        focusSetting = .auto
        flashlightOn = false
        whiteBalanceSetting = .auto
        exposureSetting = .auto
        // Manual values reset to mid-range defaults for the new device
        // (the sliders clamp to the active format's real limits).
        whiteBalanceTemperature = 5000
        iso = 200
        shutterSeconds = 1.0 / Double(max(fps, 30))
    }

    // State
    @Published private(set) var status: Status = .idle {
        didSet { noteFeedbackChange(status: oldValue) }
    }
    @Published private(set) var isStreaming = false

    /// Held, not ended: the connection, the camera and the encoder all
    /// stay up while video stops going out, so resuming costs a keyframe
    /// rather than a reconnect. Two things set it — the operator (from
    /// the Live screen, the web panel or OBS) and iOS, when capture is
    /// interrupted (another app takes the camera on an iPad, say).
    @Published private(set) var isPaused = false
    /// Why, for the surfaces that explain it: "user" or "camera".
    @Published private(set) var pauseReason: PauseReason?

    /// The held picture OBS sees, drawn here rather than in the plugin:
    /// encoded and sent like any other frame, it reaches every decode
    /// pipeline instead of only the standard one (PausedStill explains
    /// why that matters).
    private let pausedStill = PausedStill()
    /// Read on the capture queue, written here: while set, camera frames
    /// are not encoded at all.
    private let pauseGate = Locked(false)
    /// Re-sends the still about once a second while paused, so a source
    /// that reconnects or a scene that comes back mid-pause still finds
    /// a picture that says "paused" rather than the last live frame.
    private var pausedStillTask: Task<Void, Never>?

    enum PauseReason: String {
        case user
        /// iOS took the camera away (a capture interruption, such as
        /// another app opening the camera beside LensLink on an iPad).
        /// Resumes on its own when capture comes back.
        case camera
    }

    /// Draws the held picture once and re-sends it about once a second.
    ///
    /// Repeating costs almost nothing — a static frame compresses to
    /// tens of bytes — and it covers the cases a single frame misses: a
    /// source shown again mid-pause, a plugin that reconnects, a
    /// keyframe lost on the way. Every one is forced to a keyframe so it
    /// stands alone. If the camera never delivered a frame there is
    /// nothing to draw from and the source keeps its last picture, which
    /// is no worse than before.
    private func startPausedStill() {
        pausedStillTask?.cancel()
        let size = resolution.size
        guard let frame = pausedStill.makeFrame(width: Int(size.width),
                                                height: Int(size.height)) else {
            pausedStillTask = nil
            return
        }
        pausedStillTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.isPaused, self.isStreaming,
                      let encoder = self.encoder else { return }
                encoder.requestKeyframe()
                encoder.encode(pixelBuffer: frame,
                               pts: CMClockGetTime(CMClockGetHostTimeClock()))
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    /// Holds or resumes the stream. A camera-side pause keeps whatever
    /// status message explains it (that message is the actionable part);
    /// an operator pause says "Paused" and nothing else, because nothing
    /// is wrong.
    func setPaused(_ paused: Bool, reason: PauseReason) {
        guard isStreaming else { return }
        guard paused != isPaused else { return }
        isPaused = paused
        pauseReason = paused ? reason : nil
        // Stops the camera's frames reaching the encoder (and lets them
        // through again), so the only thing that can go out while held
        // is the still below.
        pauseGate.value = paused
        if paused {
            if reason == .user {
                status = .paused
            }
            startPausedStill()
        } else {
            pausedStillTask?.cancel()
            pausedStillTask = nil
            status = lastClientState == .connected ? .streaming : .connecting
            // OBS is sitting on the still; it needs a self-contained
            // frame to start decoding live video again.
            encoder?.requestKeyframe()
        }
        scheduleStateSend()
    }
    @Published var cameraPermissionDenied = false

    /// Tally: what OBS is doing with this camera right now. `live` means it
    /// is part of the program — what the audience sees. `preview` means it
    /// is visible somewhere (preview, a projector) but not on air.
    enum Tally: String {
        case off
        case preview
        case live
    }

    /// Lip-sync auto-calibration progress, as reported by the plugin. The
    /// plugin measures the microphone's latency, locks it in, and then
    /// tracks the camera latency on its own — these are the stages of that
    /// (see docs/UI_DESIGN.md for the vocabulary and colours).
    enum SyncState: String {
        case off
        case measuring
        case locked
        case relocking
    }

    /// Pushed by the plugin on change only, so these cost nothing while
    /// they're steady.
    @Published private(set) var tally: Tally = .off {
        didSet { noteFeedbackChange(tally: oldValue) }
    }
    /// What the plugin said about itself on connect (`identify`): the
    /// computer's host name, its OBS version, and the transport it dialed
    /// over ("usb" or "lan"). nil until told, and cleared with the
    /// connection, so a stale name never outlives the OBS it named.
    @Published private(set) var obsHost: String?
    @Published private(set) var obsVersion: String?
    @Published private(set) var obsTransport: String?
    @Published private(set) var syncState: SyncState = .off {
        didSet { noteFeedbackChange(sync: oldValue) }
    }

    private struct FeedbackBaseline {
        var status: Status
        var tally: Tally
        var sync: SyncState
    }

    private var feedbackBaseline: FeedbackBaseline?

    private func noteFeedbackChange(status oldStatus: Status? = nil,
                                    tally oldTally: Tally? = nil,
                                    sync oldSync: SyncState? = nil) {
        guard feedbackBaseline == nil else { return }
        feedbackBaseline = FeedbackBaseline(status: oldStatus ?? status,
                                            tally: oldTally ?? tally,
                                            sync: oldSync ?? syncState)
        Task { @MainActor [weak self] in
            self?.deliverFeedback()
        }
    }

    private func deliverFeedback() {
        guard let before = feedbackBaseline else { return }
        feedbackBaseline = nil

        if before.status != status {
            switch status {
            case .streaming:
                AssistiveTech.announce(status.displayName)
                if before.status != .paused {
                    AssistiveTech.haptic(.success)
                }
            case .paused:
                AssistiveTech.announce(status.displayName)
            case .error:
                AssistiveTech.announce(status.displayName)
                if before.status == .streaming || before.status == .paused {
                    AssistiveTech.haptic(.warning)
                }
            case .connecting:
                if isStreaming,
                   before.status == .streaming || before.status == .paused {
                    AssistiveTech.announce(TallyStatus.connectionLost.displayName)
                    AssistiveTech.haptic(.warning)
                }
            case .idle, .armed, .unarmedStandby, .standby:
                break
            }
        }
        if isStreaming, before.tally != .live, tally == .live {
            AssistiveTech.announce(TallyStatus.onAir.displayName)
        }
        if isStreaming, before.sync != .locked, syncState == .locked {
            AssistiveTech.announce(L("Sync locked"))
        }
    }

    /// Asks the plugin to drop its locked mic latency and calibrate afresh
    /// (the sync pill's tap). Optimistically shows "Recalibrating" so the
    /// tap has immediate feedback; the plugin's next tally push corrects it
    /// if the request was lost.
    func requestRecalibrate() {
        guard syncState == .locked else { return }
        syncState = .relocking
        client.sendRequest(["cmd": "recalibrate"])
    }

    /// Per-second stream health for the Live screen's optional overlay.
    /// Sampled by the adaptive-bitrate loop (already 1 Hz), so the overlay
    /// costs nothing beyond what's measured anyway.
    struct StreamHealth: Equatable {
        var fps = 0
        var megabitsPerSecond = 0.0
        var droppedFrames = 0
    }

    /// Only published while the overlay is actually on screen. It's a 1 Hz
    /// `@Published` write on the main actor, so publishing it unwatched
    /// invalidates the whole Live view once a second for a value nothing
    /// reads — including while dimmed, which is meant to be idle.
    @Published private(set) var health: StreamHealth?
    /// Counters are cumulative across connections; baseline them at each
    /// stream start so the overlay shows this stream's drops, not the
    /// app-lifetime total.
    private var healthDroppedBaseline = 0

    /// Keeps resolution/fps within what the selected lens supports.
    func clampCaptureSettings() {
        // Colour-aware: if the current combo can't capture the chosen
        // colour, activeColor has already degraded to .sdr and the
        // checks match today's — clamping never changes resolution just
        // to preserve HDR or Log.
        let color = activeColor
        let supported = { (r: CameraManager.Resolution, f: Int) in
            CameraManager.supports(resolution: r, fps: Int32(f),
                                   lens: self.selectedLens, color: color)
        }
        if supported(resolution, fps) { return }
        if supported(resolution, 30) {
            fps = 30
            return
        }
        for fallback in [CameraManager.Resolution.hd1080, .hd720] {
            if supported(fallback, fps) {
                resolution = fallback
                return
            }
            if supported(fallback, 30) {
                resolution = fallback
                fps = 30
                return
            }
        }
    }

    let camera = CameraManager()
    private var encoder: VideoEncoder?
    private let client = StreamClient()
    private var audioReference: AudioReference?

    /// The green screen compositor — exists exactly while armed (green
    /// screen ON and the colour capture actually delivered is SDR),
    /// created by `wireCameraToEncoder` and released on disarm/stop.
    /// nil with green screen on means arming failed (no Metal) and the
    /// stream runs uncomposited — the STATE snapshot stays honest by
    /// keying off this, not the setting.
    private var compositor: FrameCompositor?
    /// Bridges the main-actor `greenScreenMaxDistance` onto the capture
    /// queue, where the compositor's `maxDistance` is confined.
    private let greenScreenDistance = Locked<Float>(0)
    private let reframeCell = ReframeCell()
    @Published var reframeHQ: Bool = UserDefaults.standard.bool(forKey: "reframeHQ") {
        didSet {
            UserDefaults.standard.set(reframeHQ, forKey: "reframeHQ")
            var reconfigured = false
            if reframeHQ && greenScreenEnabled {
                greenScreenEnabled = false
                reconfigured = isStreaming && colorSetting == .sdr
            }
            if isStreaming && reframeHQ != oldValue && !reconfigured {
                reconfigureLiveCapture(formatChanged: true)
            }
            scheduleStateSend()
        }
    }
    private var reframeHQCache: (key: String, ok: Bool)?

    private var biggerCaptureResolution: CameraManager.Resolution? {
        let bigger: CameraManager.Resolution
        switch resolution {
        case .hd720: bigger = .hd1080
        case .hd1080: bigger = .uhd4k
        case .uhd4k: return nil
        }
        let key = "\(selectedLens.id)|\(bigger.rawValue)|\(fps)|\(activeColor.rawValue)"
        if let cached = reframeHQCache, cached.key == key {
            return cached.ok ? bigger : nil
        }
        let ok = CameraManager.supports(resolution: bigger, fps: Int32(fps),
                                        lens: selectedLens, color: activeColor)
        reframeHQCache = (key, ok)
        return ok ? bigger : nil
    }

    static var reframeAvailable: Bool {
        if #available(iOS 16.0, *) { return FrameReframer.canCreate }
        return false
    }

    private var captureResolution: CameraManager.Resolution {
        reframeHQ && Self.reframeAvailable
            ? biggerCaptureResolution ?? resolution : resolution
    }

    private func makeReframeStep() -> (CMSampleBuffer) -> CMSampleBuffer? {
        guard #available(iOS 16.0, *) else { return { $0 } }
        let size = resolution.size
        guard let reframer = FrameReframer(width: Int(size.width),
                                           height: Int(size.height)) else {
            return { $0 }
        }
        let cell = reframeCell
        return { FrameReframer.apply(reframer, to: $0, cell: cell) }
    }
    @Published private(set) var reframeWindow = ReframeCell.Window()

    init() {
        let defaults = UserDefaults.standard
        resolution = CameraManager.Resolution(
            rawValue: defaults.string(forKey: "resolution") ?? "") ?? .hd720
        let storedFps = defaults.integer(forKey: "fps")
        fps = storedFps > 0 ? storedFps : 30
        let lenses = CameraManager.availableLenses()
        let present = lenses.isEmpty ? [CameraManager.defaultLens] : lenses
        availableLenses = present
        lensFactors = present.map { CameraManager.zoomFactorRelativeToMain($0) ?? 1 }
        let savedLensID = defaults.string(forKey: "selectedLens")
        selectedLens = availableLenses.first { $0.id == savedLensID }
            ?? availableLenses[0]
        let storedCodec = VideoCodec(rawValue: defaults.string(forKey: "videoCodec") ?? "")
            ?? (VideoEncoder.isSupported(.hevc) ? .hevc : .h264)
        codec = storedCodec
        // Colour choice, stored under "streamColor". One-time migration
        // from the boolean-era "hdrEnabled" key: true → .hlg. The old
        // key is read only while "streamColor" is absent and is never
        // written again — the first colour didSet persists the new key,
        // and "hdrEnabled" just goes stale.
        let storedColor: StreamColor
        if let raw = defaults.string(forKey: "streamColor"),
           let parsed = StreamColor(rawValue: raw) {
            storedColor = parsed
        } else {
            storedColor = defaults.bool(forKey: "hdrEnabled") ? .hlg : .sdr
        }
        // didSet doesn't run during init; enforce the HEVC-only rule here
        // (stored defaults could disagree after an edit or migration).
        let resolvedColor: StreamColor =
            storedCodec == .hevc ? storedColor : .sdr
        colorSetting = resolvedColor
        // didSet doesn't run during init; enforce the SDR-only green
        // screen rule here too. When the stored defaults disagree
        // (green screen saved on alongside a non-SDR colour), the
        // COLOUR wins and green screen loads off — deliberately:
        // silently swapping the colour pipeline would change the look
        // of every frame on the wire, while a dropped green screen is
        // one visible toggle away.
        greenScreenEnabled = resolvedColor == .sdr
            && defaults.bool(forKey: "greenScreen")
        // Auto until the user picks otherwise. Out-of-range persisted
        // cutoffs (an edited plist) reset to "no cutoff" rather than
        // clamping to an edge the user never chose.
        let storedDistance = defaults.object(forKey: "greenScreenMaxDistance")
            as? Double ?? Streamer.autoSubjectDistance
        greenScreenMaxDistance =
            (0.5...5.0).contains(storedDistance)
                || storedDistance == Streamer.autoSubjectDistance
                ? storedDistance : 0
        idleAppearance = Streamer.storedIdleAppearance(defaults)
        sendAudioReference = defaults.bool(forKey: "sendAudioReference")
        // didSet doesn't run during init; enforce the exclusivity here.
        sendMicAudio = defaults.bool(forKey: "sendMicAudio")
            && !defaults.bool(forKey: "sendAudioReference")
        selectedMicID = defaults.string(forKey: "selectedMic") ?? "auto"
        armOnOpen = defaults.bool(forKey: "armOnOpen")

        camera.setFaceDrivenFocus(faceFocus)
        camera.setMainsHz(antiFlicker.mainsHz)
        camera.setNaturalBlur(naturalBlur)
        camera.setStabilization(stabilization.mode)
        updateSensorReadoutPreference()
        client.onStateChange = { [weak self] state in
            Task { @MainActor [weak self] in
                self?.handleClientState(state)
            }
        }
        // Battery and heat ride the STATE snapshot (docs/PROTOCOL.md §8).
        batterySink = BatteryMonitor.shared.$percent.removeDuplicates()
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.scheduleStateSend() }
            }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshMicOptions() }
        }
        refreshMicOptions()
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleStateSend() }
        }
        camera.onSystemPressure = { [weak self] level in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // .serious halves the bitrate; .critical quarters it (on
                // top of CameraManager halving the frame rate). The
                // adaptive loop applies the cap within a second and ramps
                // back up after recovery.
                switch level {
                case .serious: self.thermalBitrateScale = 0.5
                case .critical: self.thermalBitrateScale = 0.25
                default: self.thermalBitrateScale = 1.0
                }
                print("System pressure \(level.rawValue) -> "
                      + "bitrate scale \(self.thermalBitrateScale)")
            }
        }
        client.onDiscoveryChange = { [weak self] discoverable in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.discoverable = discoverable
                if discoverable == false {
                    self.promptForLocalNetwork()
                }
            }
        }
        client.onControl = { [weak self] json in
            Task { @MainActor [weak self] in
                self?.handleRemoteControl(json)
                self?.client.controlHandled()
            }
        }
        client.onFrameDropped = { [weak self] in
            Task { @MainActor [weak self] in
                self?.encoder?.requestKeyframe()
            }
        }
        camera.onInterruption = { [weak self] interruption in
            Task { @MainActor [weak self] in
                guard let self, self.isStreaming,
                      self.pauseReason != .user else { return }
                switch interruption {
                case .began(let reason):
                    // Held, not broken: OBS is told the stream is paused
                    // (so it can say so instead of sitting on a frozen
                    // frame), while the status keeps the sentence that
                    // explains what to do about it.
                    self.setPaused(true, reason: .camera)
                    self.status = .error(
                        Streamer.interruptionMessage(reason))
                case .ended:
                    // Capture restarted; requestKeyframe inside
                    // setPaused gives OBS something decodable to
                    // restart on.
                    self.setPaused(false, reason: .camera)
                    if !self.isPaused {
                        self.status = self.lastClientState == .connected
                            ? .streaming : .connecting
                    }
                }
            }
        }

        // The broadcast extension listens on the same port; a screen
        // broadcast and the standby listener can't coexist. Release the
        // port whenever the screen is being captured.
        screenCaptured = UIScreen.main.isCaptured
        NotificationCenter.default.addObserver(
            forName: UIScreen.capturedDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.screenCaptured = UIScreen.main.isCaptured
                self.updateStandby()
            }
        }
#if DEBUG
        applyScreenshotStage()
#endif
    }

    /// Why capture stopped, in the operator's terms. The multiple-apps
    /// reason reaches here only on iPads too old to share the camera with
    /// a second app on screen — newer ones keep streaming, see
    /// `isMultitaskingCameraAccessEnabled` in CameraManager — so naming
    /// Split View tells the user exactly what to undo.
    private static func interruptionMessage(
        _ reason: AVCaptureSession.InterruptionReason?
    ) -> String {
        switch reason {
        case .videoDeviceNotAvailableWithMultipleForegroundApps:
            return L("Camera paused — this iPad can't share the camera on screen")
        case .videoDeviceNotAvailableInBackground:
            return L("Camera paused — app left the screen")
        case .videoDeviceNotAvailableDueToSystemPressure:
            return L("Camera paused — device too hot")
        default:
            return L("Camera paused — in use by another app")
        }
    }

    // MARK: - Standby (remote start)
    //
    // While the app is foreground and idle, the listener stays up in
    // "standby": the HELLO advertises `standby: true`, so OBS can find
    // and connect to the phone, plus whether remote start is armed. Only
    // an armed app honours `start_stream` — from the plugin's
    // auto-start, the source's "Start camera on the phone" button, or
    // the web panel — so opening the app never hands OBS the camera by
    // itself. The camera never runs in standby; iOS suspends the
    // listener with the app, so remote start only works while LensLink
    // is on screen. Auto-lock counts as leaving the screen, so an armed
    // standby also holds the idle timer — otherwise the phone locks
    // itself a few minutes after OBS disconnects and remote start
    // silently dies (ContentView dims the screen to keep this cheap).

    /// Published for ContentView's standby dim overlay.
    @Published private(set) var standbyActive = false
    @Published private(set) var remoteStartArmed = false {
        didSet { client.setArmed(remoteStartArmed) }
    }
    var awaitingRemoteStart: Bool { standbyActive && remoteStartArmed }
    private var standbyOBSConnected = false
    /// Scene foreground state, driven by LensLinkApp.
    private var isForeground = false
    /// A screen broadcast owns port 9979; standby must release it.
    private var screenCaptured = false

    func sceneDidActivate() {
        if !isForeground && armOnOpen {
            remoteStartArmed = true
        }
        isForeground = true
        updateStandby()
        refreshStandbyStatus()
    }

    func sceneDidEnterBackground() {
        isForeground = false
        // The camera can't capture in the background; stop cleanly so
        // OBS shows a blank source instead of a frozen frame. The standby
        // listener goes too: a suspended app can't be remote-started.
        endStream()
        remoteStartArmed = false
        stopStandby()
    }

    func setRemoteStartArmed(_ armed: Bool) {
        remoteStartArmed = armed
        updateStandby()
        refreshStandbyStatus()
    }

    private func updateStandby() {
        guard !isStreaming else { return }
#if DEBUG
        guard !ScreenshotStage.isActive else { return }
#endif
        let want = isForeground && !screenCaptured
        if want && !standbyActive {
            standbyActive = true
            standbyOBSConnected = false
            refreshStandbyStatus()
            client.setStandby(true)
            client.start(port: OBSCProtocol.usbPort)
        } else if !want {
            stopStandby()
        }
        updateIdleTimer()
    }

    private func stopStandby() {
        guard standbyActive else { return }
        standbyActive = false
        standbyOBSConnected = false
        updateIdleTimer()
        client.setStandby(false)
        client.disconnect()
        refreshStandbyStatus()
    }

    private func refreshStandbyStatus() {
        switch status {
        case .idle, .armed, .unarmedStandby, .standby:
            break
        case .connecting, .streaming, .paused, .error:
            return
        }
        if !standbyActive {
            status = .idle
        } else if standbyOBSConnected {
            status = remoteStartArmed ? .standby : .unarmedStandby
        } else {
            status = remoteStartArmed ? .armed : .idle
        }
    }

    /// The phone must not auto-lock while it's needed: streaming (iOS
    /// stops background camera capture) or armed standby (locking
    /// suspends the listener, and remote start can't reach a suspended
    /// app).
    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = isStreaming || awaitingRemoteStart
    }

    // MARK: - Remote control (from the OBS plugin / web panel)

    private func handleRemoteControl(_ json: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: json),
              let command = object as? [String: Any],
              let cmd = command["cmd"] as? String else { return }

        // Stream lifecycle commands work regardless of streaming state,
        // but only while the user has remote start armed.
        switch cmd {
        case "start_stream":
            if remoteStartArmed, !isStreaming {
                Task { await start() }
            } else if !isStreaming {
                client.announce()
            }
            return
        case "pause_stream", "resume_stream":
            // Pause needs no remote-start permission: it holds a stream
            // the user already started, and can't turn the camera on.
            setPaused(cmd == "pause_stream", reason: .user)
            return
        case "stop_stream":
            // Like pause, stop needs no remote-start permission: it can
            // only turn the camera off. It's the web panel's Stop, the
            // source's Stop button, and the plugin's "Disconnect when
            // hidden".
            if isStreaming {
                endStream()
            }
            return
        case "identify":
            // Before the isStreaming guard for the same reason as tally:
            // it arrives on connect, and the Home screen is where the
            // name matters most.
            obsHost = (command["host"] as? String).flatMap {
                $0.isEmpty ? nil : String($0.prefix(64))
            }
            obsVersion = (command["obs"] as? String).flatMap {
                $0.isEmpty ? nil : String($0.prefix(64))
            }
            obsTransport = (command["transport"] as? String).map { String($0.prefix(64)) }
            return
        case "tally":
            // Handled before the isStreaming guard: the plugin announces
            // tally on connect, which for a remote-start setup is while
            // the app is still idle in standby.
            let program = command["program"] as? Bool ?? false
            let preview = command["preview"] as? Bool ?? false
            tally = program ? .live : (preview ? .preview : .off)
            syncState = (command["sync"] as? String)
                .flatMap(SyncState.init(rawValue:)) ?? .off
            return
        case "reference":
            // The plugin stops the lip-sync reference once its calibration
            // locks (a live mic capture and ~256 kbit/s that teach it
            // nothing more) and asks for it back for periodic re-checks.
            // This only ever modulates a reference the user enabled: it
            // never starts a capture whose Options toggle is off, and
            // never touches the phone-mic-as-source capture (type 10) —
            // that one belongs to the "Send phone mic to OBS" setting.
            guard sendAudioReference, !sendMicAudio else { return }
            let on = command["on"] as? Bool ?? true
            if !on {
                if micCapturePurpose == .lipSyncReference {
                    stopMicCapture()
                }
            } else if audioReference == nil, isStreaming {
                Task { await startMicCapture(purpose: .lipSyncReference) }
            }
            return
        default:
            break
        }

        guard isStreaming else { return }

        // Clamp remote values before storing: the camera clamps for
        // itself, but an out-of-range @Published value would put sliders
        // out of range and misreport state to the web panel.
        switch cmd {
        case "zoom":
            if let value = command["value"] as? Double {
                zoom = min(max(CGFloat(value), 1), camera.maxZoomFactor)
            }
        case "exposure_bias":
            if let value = command["value"] as? Double {
                let range = camera.exposureBiasRange
                exposureBias = min(max(Float(value), range.lowerBound),
                                   range.upperBound)
            }
        case "focus":
            if let position = command["lensPosition"] as? Double {
                let target = min(max(Float(position), 0), 1)
                if let ramp = (command["rampSeconds"] as? NSNumber)?.doubleValue {
                    pullFocus(to: target, over: min(max(ramp, 0), 10))
                } else {
                    focusRamp?.cancel()
                    lensPosition = target
                }
            }
            if let faces = command["faces"] as? Bool {
                faceFocus = faces
            }
            if let mode = command["mode"] as? String {
                focusSetting = mode == "locked" ? .locked : .auto
            }
        case "flashlight":
            if let level = (command["level"] as? NSNumber)?.floatValue {
                flashlightLevel = min(max(level, 0.01), 1)
            }
            if let on = command["on"] as? Bool {
                flashlightOn = on
            }
        case "natural_blur":
            if let on = command["on"] as? Bool {
                naturalBlur = on
            }
        case "anti_flicker":
            if let mode = (command["mode"] as? String).flatMap(AntiFlicker.init(rawValue:)) {
                antiFlicker = mode
            }
        case "flip":
            flipCamera()
        case "white_balance" where command["mode"] as? String == "calibrate":
            if let x = (command["x"] as? NSNumber)?.doubleValue,
               let y = (command["y"] as? NSNumber)?.doubleValue {
                calibrateWhiteBalance(atPicture: CGPoint(x: min(max(x, 0), 1),
                                                         y: min(max(y, 0), 1)))
            } else {
                calibrateWhiteBalance()
            }
        case "lock":
            let on = command["on"] as? Bool ?? true
            switch command["target"] as? String {
            case "all": setAllLocked(on)
            case "exposure": setLocked(.exposure, on)
            case "iso": setLocked(.iso, on)
            case "shutter": setLocked(.shutter, on)
            case "whiteBalance": setLocked(.whiteBalance, on)
            case "focus": setLocked(.focus, on)
            default: break
            }
        case "stabilization":
            if let raw = command["mode"] as? String,
               let parsed = Stabilization(rawValue: raw) {
                stabilization = parsed
            }
        case "white_balance":
            if let value = (command["temperature"] as? NSNumber)?.floatValue {
                whiteBalanceTemperature = min(max(value, 2500), 8000)
            }
            if let value = (command["tint"] as? NSNumber)?.floatValue {
                whiteBalanceTint = min(max(value, -150), 150)
            }
            whiteBalanceSetting =
                (command["mode"] as? String) == "locked" ? .locked : .auto
        case "exposure":
            if let value = (command["iso"] as? NSNumber)?.floatValue {
                let range = camera.isoRange
                iso = min(max(value, range.lowerBound), range.upperBound)
            }
            if let value = (command["shutterSeconds"] as? NSNumber)?.doubleValue {
                shutterSeconds = min(max(value, camera.minShutterSeconds),
                                     camera.maxShutterSeconds(fps: Int32(fps)))
            }
            // isoMode/shutterMode set one of the pair; mode, from a panel
            // that predates them, sets both.
            let mode = (command["mode"] as? String).map { $0 == "manual" }
            exposureSetting = ExposureSetting(
                isoManual: (command["isoMode"] as? String).map { $0 == "manual" }
                    ?? mode ?? exposureSetting.isoManual,
                shutterManual: (command["shutterMode"] as? String).map { $0 == "manual" }
                    ?? mode ?? exposureSetting.shutterManual)
        case "set_quality":
            if let raw = command["quality"] as? String,
               let parsed = StreamQuality(rawValue: raw) {
                quality = parsed
            }
        case "set_format":
            applyRemoteFormat(command)
        case "monitor":
            var next = monitor
            if let raw = command["guide"] as? String,
               let guide = Guide(rawValue: raw) { next.guide = guide }
            if next != monitor { monitor = next }
        case "mic":
            // Validate against the live list: a stale remote UI can name a
            // mic that just left (Bluetooth), and the id must not stick.
            if let id = command["id"] as? String,
               micOptions.contains(where: { $0.id == id }) {
                selectedMicID = id
            }
        case "selectLens":
            if let label = command["label"] as? String,
               let lens = availableLenses.first(where: { $0.label == label }),
               CameraManager.supports(resolution: resolution,
                                      fps: Int32(fps), lens: lens) {
                selectedLens = lens
            }
        case "blur":
            if PerfProbe.available, let raw = command["mode"] as? String,
               let mode = BlurTest(rawValue: raw), mode != blurTest,
               blurModes.contains(mode) {
                blurTest = mode
            }
        case "green_screen":
            // Either field may arrive alone (docs/PROTOCOL.md §7). The
            // toggle goes through the didSet chain (SDR forcing + live
            // reconfigure); the cutoff is Auto when negative, 0 for no
            // cutoff, else clamped to 0.5–5.0 m. Screen-mirror connections never reach
            // here — the broadcast extension runs its own process
            // without a Streamer.
            if let on = command["on"] as? Bool, on != greenScreenEnabled {
                greenScreenEnabled = on
            }
            if let distance = (command["maxDistance"] as? NSNumber)?.doubleValue {
                greenScreenMaxDistance = distance < 0 ? Self.autoSubjectDistance
                    : distance == 0 ? 0 : min(max(distance, 0.5), 5.0)
            }
        case "reframe":
            if let hq = command["hq"] as? Bool, hq != reframeHQ { reframeHQ = hq }
            var next = reframeWindow
            if let zoom = (command["zoom"] as? NSNumber)?.doubleValue { next.zoom = zoom }
            if let x = (command["x"] as? NSNumber)?.doubleValue { next.x = x }
            if let y = (command["y"] as? NSNumber)?.doubleValue { next.y = y }
            reframeCell.window = next
            reframeWindow = reframeCell.window
            scheduleStateSend()
        default:
            break
        }
    }

    /// Remote format change (resolution / frame rate / codec) from the
    /// plugin's web panel. Any subset of fields may be present; the combo
    /// is validated against the current lens and ignored if unsupported —
    /// the STATE snapshot advertises what's valid, so a remote UI only
    /// offers combos that work.
    func applyRemoteFormat(_ command: [String: Any]) {
        // The colour pipeline first: its didSet forces HEVC and rebuilds
        // a live stream, and the codec check below must see the new one.
        if let raw = command["color"] as? String,
           let parsed = StreamColor(rawValue: raw),
           colorOptions.contains(parsed), parsed != colorSetting {
            colorSetting = parsed
        }
        guard command.keys.contains(where: { ["resolution", "fps", "codec"].contains($0) })
        else { return }
        var newResolution = resolution
        var newFps = fps
        var newCodec = codec

        if let raw = command["resolution"] as? String {
            guard let parsed = CameraManager.Resolution(rawValue: raw) else { return }
            newResolution = parsed
        }
        if let value = (command["fps"] as? NSNumber)?.intValue {
            // The advertised list is the contract: a high rate is only
            // on it while the experimental toggle is.
            guard candidateFrameRates.contains(value) else { return }
            newFps = value
        }
        if let raw = command["codec"] as? String {
            guard let parsed = VideoCodec(rawValue: raw),
                  VideoEncoder.isSupported(parsed) else { return }
            // Double-guard: while HLG or Apple Log is on the advertised
            // codec list is HEVC-only, but a stale remote UI could still
            // ask — refuse rather than let the didSet chain silently
            // drop the colour choice.
            guard !(colorSetting != .sdr && parsed != .hevc) else { return }
            newCodec = parsed
        }
        guard CameraManager.supports(resolution: newResolution,
                                     fps: Int32(newFps),
                                     lens: selectedLens,
                                     color: color(for: newResolution,
                                                  fps: newFps)) else { return }

        let formatChanged = newResolution != resolution || newFps != fps
        let codecChanged = newCodec != codec
        guard formatChanged || codecChanged else { return }
        resolution = newResolution
        fps = newFps
        codec = newCodec
        // reconfigure also rebuilds the encoder on a codec-only change
        // (it compares the running encoder's codec itself).
        reconfigureLiveCapture(formatChanged: formatChanged)
    }

    /// Switches front/back if a lens on the other side supports the
    /// current resolution/fps (the selectedLens observer reconfigures
    /// capture mid-stream).
    func flipCamera() {
        let newPosition: AVCaptureDevice.Position =
            selectedLens.position == .front ? .back : .front
        guard let lens = availableLenses.first(where: {
            $0.position == newPosition &&
            CameraManager.supports(resolution: resolution, fps: Int32(fps),
                                   lens: $0)
        }) else { return }
        selectedLens = lens
    }

    // MARK: - Streaming lifecycle

    /// Set synchronously before the first await: `guard !isStreaming`
    /// alone lets a second tap re-enter during the permission prompt and
    /// leak a live encoder.
    private var isStarting = false

    func start() async {
        guard !isStreaming, !isStarting else { return }
        PerfProbe.shared.log("start camera")
        defer { PerfProbe.shared.log("start camera returned") }
        isStarting = true
        defer { isStarting = false }
        greenScreenOffered = greenScreenEnabled

        guard await CameraManager.requestPermission() else {
            cameraPermissionDenied = true
            status = .error(L("Camera access denied — enable it in Settings"))
            return
        }

        // Fall back to H.264 automatically if this device can't encode HEVC.
        let activeCodec = (codec == .hevc && !VideoEncoder.isSupported(.hevc))
            ? VideoCodec.h264 : codec

        // Camera first: the encoder must be built for the colour capture
        // actually delivers (the output can refuse 10-bit and degrade to
        // SDR), so configure's return decides the profile and bitrate.
        let size = resolution.size
        let encoder: VideoEncoder
        do {
            // Off the main thread: configuring a 4K or 120 fps format
            // takes long enough to freeze the Live screen as it opens.
            let camera = camera, lens = selectedLens, capture = captureResolution
            let rate = Int32(fps)
            let ask = activeColor
            let depth = greenScreenEnabled || activeBlurTest == .depth
            let cinematic = activeBlurTest == .cinematic
            let begun = CACurrentMediaTime()
            let color = try await withCheckedThrowingContinuation { done in
                DispatchQueue.global(qos: .userInitiated).async {
                    done.resume(with: Result {
                        try camera.configure(lens: lens, resolution: capture, fps: rate,
                                             color: ask,
                                             wantsDepth: depth,
                                             cinematic: cinematic)
                    })
                }
            }
            PerfProbe.shared.log(String(format: "start configure took %.0f ms",
                                        (CACurrentMediaTime() - begun) * 1000))
            encoder = VideoEncoder(codec: activeCodec,
                                   width: size.width, height: size.height,
                                   fps: Int32(fps),
                                   bitrate: resolution.bitrate(for: activeCodec,
                                                               color: color,
                                                               fps: fps),
                                   color: color,
                                   maximumQuality: quality == .maximum,
                                   qualityPriority: encoderQualityPriority(
                                       width: size.width, height: size.height))
            try encoder.start()
        } catch {
            status = .error(error.localizedDescription)
            return
        }

        encoder.onEncodedFrame = { [weak self] frame in
            self?.client.sendVideoFrame(frame)
        }
        // encoder.color is configure()'s returned colour verbatim (the
        // encoder was just built from it) — the green screen arm check
        // keys off the return, not the ask.
        wireCameraToEncoder(encoder, color: encoder.color)
        self.encoder = encoder

        isStreaming = true
        status = .connecting
        updateIdleTimer()
        updateScopeTools()

        camera.start()
        resetCameraControls()
        applyRememberedSettings()
        healthDroppedBaseline = client.statsSnapshot().framesDropped
        startAdaptiveBitrate(target: resolution.bitrate(for: activeCodec,
                                                        color: encoder.color,
                                                        fps: fps))
        client.setStandby(false)
        if standbyActive {
            // Remote start: reuse the standby transport. If OBS is already
            // connected it's waiting for the video config — run the
            // on-connect sends now (no state change will fire).
            standbyActive = false
            standbyOBSConnected = false
            if lastClientState == .connected {
                handleClientState(.connected)
            }
        } else {
            client.start(port: OBSCProtocol.usbPort)
        }

        if sendAudioReference {
            await startMicCapture(purpose: .lipSyncReference)
        } else if sendMicAudio {
            await startMicCapture(purpose: .playback)
        }
    }

    /// What the current mic capture is for, so a remote "reference off"
    /// can never stop a capture serving the phone-mic-as-source role.
    private var micCapturePurpose: AudioReference.Purpose?

    /// Captures the phone mic — as the lip-sync calibration reference
    /// (packet type 9, never heard) or as the source's playable audio
    /// (packet type 10, same wire format as screen-mirror audio).
    private func startMicCapture(purpose: AudioReference.Purpose) async {
        guard await AudioReference.requestPermission() else {
            micPermissionDenied = true
            return
        }
        guard isStreaming, audioReference == nil else { return }
        let capture = AudioReference(purpose: purpose)
        capture.preferredMicID = selectedMicID
        capture.onPCM = { [weak self, scope] pcm, pts in
            scope.noteAudio(pcm)
            switch purpose {
            case .lipSyncReference:
                self?.client.sendAudio(pcm, ptsNanoseconds: pts)
            case .playback:
                self?.client.sendScreenAudio(pcm, ptsNanoseconds: pts)
            }
        }
        do {
            try capture.start()
            audioReference = capture
            micCapturePurpose = purpose
            refreshMicOptions()
            // The STATE snapshot gates its mic fields on capture being
            // up; resend now that it is.
            scheduleStateSend()
        } catch {
            print("Mic capture failed: \(error.localizedDescription)")
        }
    }

    private func stopMicCapture() {
        audioReference?.stop()
        audioReference = nil
        micCapturePurpose = nil
        scope.micStopped()
        scheduleStateSend()
    }

    /// Adaptive bitrate: back off quickly when the link drops frames,
    /// recover slowly (+10%/10s of clean streaming) up to the target.
    private var adaptiveTask: Task<Void, Never>?

    /// 1.0 normally; lowered under system pressure (thermal/power) so
    /// the encoder and radio shed load before iOS shuts capture down.
    private var thermalBitrateScale = 1.0

    /// The adaptive bitrate loop. Once a second it reads the client's
    /// send counters and steers the encoder:
    ///
    /// - **Congestion** (a dropped frame, or a send that queued for more
    ///   than 200 ms) cuts the rate by a quarter at once.
    /// - **Balanced** then climbs back toward the table target, 10% per
    ///   10 clean seconds, and never above it.
    /// - **Maximum** starts at twice the table and *probes*: 15% per 3
    ///   clean seconds, up to a ceiling the transport sets (6× the table
    ///   over USB, 4× over Wi-Fi). Queueing between 60 and 200 ms is
    ///   the early warning — the loop holds rather than pushes. After a
    ///   cut it remembers the level that broke and won't cross it again
    ///   for a minute, so a link that tops out at 40 Mb/s settles just
    ///   under 40 instead of sawing across it.
    ///
    /// Thermal pressure scales the target for both (see
    /// thermalBitrateScale). The counters and the one-second cadence are
    /// the ones the health readout already uses — no new sampling.
    private func startAdaptiveBitrate(target: Int) {
        adaptiveTask?.cancel()
        adaptiveTask = Task { [weak self] in
            let maximum = self?.quality == .maximum
            var current = maximum ? target * 2 : target
            var stableSeconds = 0
            var congestedLevel: Int?
            var lastCongestionAt: DispatchTime?
            // Encoder watchdog (Maximum only): seconds in a row the send
            // rate sat under 90% of the capture rate with the network
            // clean. Five of them means the encoder is the bottleneck.
            var slowSeconds = 0
            var previousStats: StreamClient.Stats?
            var previousStatsAt = DispatchTime.now()
            var healthWasVisible = false
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, self.isStreaming else { break }

                // Health overlay sample: per-second RATES from the send
                // counters, normalized by the actual time between
                // snapshots — Task.sleep wakes tens of ms late under
                // load, and a raw per-window count shows the locked
                // 60 fps capture as 57–63 depending on window length.
                // Skipped while the overlay is off — the counters keep
                // advancing either way, so turning it on still reads
                // correctly one second later.
                let stats = self.client.statsSnapshot()
                let now = DispatchTime.now()
                let elapsed = Double(now.uptimeNanoseconds
                    - previousStatsAt.uptimeNanoseconds) / 1_000_000_000
                let healthVisible = UserDefaults.standard.bool(
                    forKey: StreamerDefaults.showHealth)
                    || UserDefaults.standard.bool(forKey: StreamerDefaults.proInterface)
                var sentPerSecond: Double?
                if let previous = previousStats, elapsed > 0.2 {
                    sentPerSecond = Double(max(0, stats.framesSent
                        - previous.framesSent)) / elapsed
                }
                if healthVisible, let previous = previousStats,
                   let sent = sentPerSecond {
                    let bits = Double(max(0, stats.bytesSent
                        - previous.bytesSent)) * 8
                    self.health = StreamHealth(
                        fps: Int(sent.rounded()),
                        megabitsPerSecond: bits / elapsed / 1_000_000,
                        droppedFrames: max(0, stats.framesDropped - self.healthDroppedBaseline))
                } else if healthWasVisible {
                    // Cleared once on hide, so re-enabling can't flash the
                    // reading from whenever it was last switched off.
                    self.health = nil
                }
                healthWasVisible = healthVisible
                previousStats = stats
                previousStatsAt = now

                let base = max(
                    1_000_000, Int(Double(target) * self.thermalBitrateScale))
                let ceiling: Int
                if maximum {
                    ceiling = base * (self.obsTransport == "usb" ? 6 : 4)
                } else {
                    ceiling = base
                }
                let dropped = self.client.takeDroppedFrameCount()
                let sendDelayMs = self.client.takeMaxSendDelayMs()

                // Frames leaving well under the capture rate while the
                // network is clean can only be the encoder falling
                // behind. Rebuild it once with speed priority; the rest
                // of Maximum (bitrate, peaks, keyframes, format) stays.
                if maximum, !self.encoderSpeedFallback, !self.isPaused,
                   dropped == 0, sendDelayMs <= 60, let sent = sentPerSecond {
                    // The camera halves its rate only at critical pressure
                    // (where the bitrate scale is a quarter); expect that.
                    let expected = Double(self.fps)
                        * (self.thermalBitrateScale <= 0.25 ? 0.5 : 1.0)
                    slowSeconds = sent < expected * 0.9 ? slowSeconds + 1 : 0
                    if slowSeconds >= 5, let encoder = self.encoder {
                        slowSeconds = 0
                        self.encoderSpeedFallback = true
                        print("Encoder watchdog: \(Int(sent)) fps of \(Int(expected)) "
                              + "with the link clean -> speed priority")
                        self.rebuildEncoder(codec: encoder.codec, color: encoder.color)
                        self.encoder?.setBitrate(current)
                        continue
                    }
                } else {
                    slowSeconds = 0
                }

                if dropped > 0 || sendDelayMs > 200 {
                    stableSeconds = 0
                    congestedLevel = current
                    lastCongestionAt = now
                    let reduced = max(1_000_000, current * 3 / 4)
                    if reduced < current {
                        current = reduced
                        self.encoder?.setBitrate(current)
                        print("Adaptive bitrate: congestion (dropped "
                              + "\(dropped), send delay \(sendDelayMs) ms) "
                              + "-> \(current / 1000) kbps")
                    }
                } else if current > ceiling {
                    current = ceiling
                    self.encoder?.setBitrate(current)
                    print("Bitrate ceiling -> \(current / 1000) kbps")
                } else if current < ceiling {
                    if maximum, sendDelayMs > 60 {
                        // Queueing without loss: the link is near full.
                        // Hold here; pushing now is what causes the drop.
                        stableSeconds = 0
                        continue
                    }
                    stableSeconds += 1
                    let interval = maximum ? 3 : 10
                    guard stableSeconds >= interval else { continue }
                    stableSeconds = 0
                    let step = maximum ? current * 115 / 100 : current * 11 / 10
                    var next = min(ceiling, step)
                    if maximum, let broke = congestedLevel,
                       let at = lastCongestionAt, next >= broke {
                        let sinceBreak = Double(now.uptimeNanoseconds
                            - at.uptimeNanoseconds) / 1_000_000_000
                        if sinceBreak < 60 {
                            // Settle just under the level that broke; a
                            // minute clean earns another try above it.
                            next = min(next, broke * 9 / 10)
                        }
                    }
                    if next > current {
                        current = next
                        self.encoder?.setBitrate(current)
                    }
                }
            }
        }
    }

    func stop() {
        remoteStartArmed = false
        endStream()
        refreshStandbyStatus()
        updateIdleTimer()
    }

    private func endStream() {
        guard isStreaming else { return }
        rememberCurrentSettings(for: selectedLens.id)
        isStreaming = false
        // A stream that ends is not a stream on hold; leaving this set
        // would swallow the first frames of the next one.
        isPaused = false
        pauseReason = nil
        pauseGate.value = false
        pausedStillTask?.cancel()
        pausedStillTask = nil
        status = .idle
        updateIdleTimer()

        adaptiveTask?.cancel()
        adaptiveTask = nil
        encoderSpeedFallback = false
        health = nil
        tally = .off
        syncState = .off
        if flashlightOn {
            flashlightOn = false
        }
        client.disconnect()
        camera.stop()
        camera.onSampleBuffer = nil
        camera.onDepthData = nil
        // The compositor holds Metal resources and a frame pool —
        // stream-lifetime state, released with the stream.
        compositor = nil
        greenScreenDepthActive = false
        blurModes = []
        blurPreviewActive = false
        encoder?.stop()
        encoder = nil
        encoderGeneration += 1
        audioReference?.stop()
        audioReference = nil
        micCapturePurpose = nil

        // Back to standby (if foreground) so OBS can start the camera
        // again without touching the phone — if it's still armed. Only a
        // remote stop_stream gets here armed: a stop on the phone disarms
        // first.
        updateStandby()
    }

    /// Last state reported by the client (client.state itself is confined
    /// to the network queue).
    private var lastClientState: StreamClient.State = .disconnected

    private func handleClientState(_ state: StreamClient.State) {
        lastClientState = state
        // Tally is only ever as true as the connection carrying it. A
        // "live" light left burning after OBS went away is worse than no
        // light at all, so any state but `connected` clears it; the plugin
        // re-announces on the next connection.
        if case .connected = state {} else {
            tally = .off
            syncState = .off
            obsHost = nil
            obsVersion = nil
            obsTransport = nil
        }
        guard isStreaming else {
            handleStandbyClientState(state)
            return
        }
        switch state {
        case .connected:
            status = .streaming
            let size = resolution.size
            // The running encoder is the ground truth for what's on the
            // wire; fall back to the settings only before it exists.
            client.sendVideoConfig(codec: encoder?.codec ?? codec,
                                   width: size.width, height: size.height,
                                   fps: Int32(fps),
                                   color: encoder?.color ?? activeColor)
            // Fresh connection: make sure OBS gets a decodable frame ASAP,
            // and seed the remote UI with the current control state.
            encoder?.requestKeyframe()
            client.sendState(controlStateSnapshot())
        case .failed(let message):
            // The client keeps its listener alive across connection drops
            // and reports .connecting; .failed means the listener itself
            // died — fatal.
            status = .error(message)
            stopKeepingError()
        case .disconnected, .connecting:
            status = .connecting
        }
    }

    /// Status while idle in standby. Only the idle-side words are
    /// managed here — an error message stays visible (the standby listener
    /// still works underneath it).
    private func handleStandbyClientState(_ state: StreamClient.State) {
        guard standbyActive else { return }
        switch state {
        case .connected:
            standbyOBSConnected = true
            refreshStandbyStatus()
        case .disconnected, .connecting:
            standbyOBSConnected = false
            refreshStandbyStatus()
        case .failed(let message):
            // The listener itself died (e.g. the port is taken); standby
            // can't work until something changes.
            standbyActive = false
            standbyOBSConnected = false
            updateIdleTimer()
            client.disconnect()
            status = .error(message)
        }
    }

    private func stopKeepingError() {
        let currentStatus = status
        endStream()
        status = currentStatus
    }
}

#if DEBUG
extension Streamer {
    fileprivate func applyScreenshotStage() {
        guard ScreenshotStage.isActive else { return }
        obsHost = ScreenshotStage.obsHost
        obsVersion = ScreenshotStage.obsVersion
        obsTransport = "lan"
        remoteStartArmed = true
        if ScreenshotStage.isLive {
            isStreaming = true
            status = .streaming
            tally = .live
            syncState = .locked
            exposureBias = 0.3
        } else {
            standbyActive = true
            standbyOBSConnected = true
            refreshStandbyStatus()
        }
    }
}
#endif
