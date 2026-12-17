import AVFoundation
import CoreImage
import CoreMedia
import Foundation
import Network
import UIKit

/// Central controller orchestrating camera/mic capture, Metal transforms,
/// hardware H.264/HEVC & AAC/PCM encoding, Bonjour discovery, and streaming.
final class CameraEngine: NSObject, ObservableObject {
    let settings: AppSettings
    let telemetry: TelemetryModel
    let bonjour: BonjourBrowser
    let processor: VideoProcessor
    let previewRenderer: MetalPreviewRenderer

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "io.lancam.capture.session", qos: .userInteractive)
    private let videoOutputQueue = DispatchQueue(label: "io.lancam.capture.video", qos: .userInteractive)
    private let audioOutputQueue = DispatchQueue(label: "io.lancam.capture.audio", qos: .userInteractive)

    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private var activeVideoDevice: AVCaptureDevice?

    private let videoEncoder = VideoEncoder()
    private let audioEncoder = AudioEncoder()
    private let streamClient = StreamClient()

    private var displayZoomDivisor: CGFloat = 1.0
    private var activeVideoOrientation: AVCaptureVideoOrientation = .portrait
    private var healthTimer: Timer?
    private var hasStarted = false
    private var hasAttemptedAutoConnect = false

    // Thread-safe snapshot of hot-path transform/audio/metrics state
    private let configLock = NSLock()
    private var hotFlipV = false
    private var hotFlipH = false
    private var hotRotTurns = 0
    private var hotAudioEnabled = true
    private var emaEncodeMs: Double = 0.0
    private var lastSentWidth = 0
    private var lastSentHeight = 0

    @Published var permissionsGranted = false
    @Published var permissionError: String?

    init(settings: AppSettings, telemetry: TelemetryModel, bonjour: BonjourBrowser = BonjourBrowser()) {
        self.settings = settings
        self.telemetry = telemetry
        self.bonjour = bonjour
        self.processor = VideoProcessor()
        self.previewRenderer = MetalPreviewRenderer(device: processor.mtlDevice, ciContext: processor.ciContext)
        super.init()

        // CRITICAL: Prevent AVCaptureSession from overwriting our AVAudioSession
        // (by default iOS resets category/mode and drops sample rate from 48 kHz to 44.1 kHz).
        session.automaticallyConfiguresApplicationAudioSession = false

        syncHotConfig()
        wireCallbacks()
    }

    // MARK: - Lifecycle

    @MainActor
    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        UIApplication.shared.isIdleTimerDisabled = true
        processor.setActive(true)
        previewRenderer.setActive(true)
        bonjour.start()
        telemetry.refreshDeviceHealth()

        healthTimer?.invalidate()
        healthTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.telemetry.refreshDeviceHealth()
                // Re-assert idle timer disable while foreground active so system popups /
                // Control Center swipes / OLED Dim mode can never let iOS auto-lock the screen.
                if UIApplication.shared.applicationState == .active {
                    UIApplication.shared.isIdleTimerDisabled = true
                }
            }
        }

        Task {
            let camOK = await requestPermission(for: .video)
            let micOK = await requestPermission(for: .audio)
            await MainActor.run {
                self.permissionsGranted = camOK
                if !camOK {
                    self.permissionError = "Camera permission is required. Enable it in Settings → LanCam."
                } else if !micOK {
                    self.permissionError = nil
                }
            }
            if camOK {
                self.configureSession()
            }
        }
    }

    @MainActor
    func stop() {
        hasStarted = false
        UIApplication.shared.isIdleTimerDisabled = false
        processor.setActive(false)
        previewRenderer.setActive(false)
        healthTimer?.invalidate()
        healthTimer = nil
        bonjour.stop()
        streamClient.disconnect()
        sessionQueue.async { [weak self] in
            if self?.session.isRunning == true {
                self?.session.stopRunning()
            }
            self?.videoEncoder.invalidate()
            self?.audioEncoder.invalidate()
        }
    }

    @MainActor
    func handleSceneInactive(isBackground: Bool) {
        // Immediately prevent any Metal GPU submissions while inactive/backgrounded
        processor.setActive(false)
        previewRenderer.setActive(false)
        if isBackground {
            UIApplication.shared.isIdleTimerDisabled = false
            sessionQueue.async { [weak self] in
                if self?.session.isRunning == true {
                    self?.session.stopRunning()
                }
            }
        }
    }

    @MainActor
    func handleSceneActive() {
        UIApplication.shared.isIdleTimerDisabled = true
        processor.setActive(true)
        previewRenderer.setActive(true)
        telemetry.refreshDeviceHealth()

        if hasStarted && permissionsGranted {
            let lens = settings.cameraLens
            let profile = settings.audioInputProfile
            let capsule = settings.micCapsule
            sessionQueue.async { [weak self] in
                guard let self else { return }
                self.session.automaticallyConfiguresApplicationAudioSession = false
                self.configureAudioSession(lens: lens, profile: profile, capsule: capsule)
                if !self.session.isRunning && self.videoInput != nil {
                    self.session.startRunning()
                }
            }
        }
    }

    @MainActor
    func setPreviewEnabled(_ enabled: Bool) {
        previewRenderer.setPreviewEnabled(enabled)
        if UIApplication.shared.applicationState == .active {
            UIApplication.shared.isIdleTimerDisabled = true
        }
    }

    @MainActor
    func updateVideoOrientation() {
        let target = currentVideoOrientation()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard let conn = self.videoOutput.connection(with: .video),
                  conn.isVideoOrientationSupported else {
                self.activeVideoOrientation = target
                return
            }
            var changed = false
            if conn.videoOrientation != target {
                conn.videoOrientation = target
                changed = true
            }
            self.activeVideoOrientation = target
            let isFront = (self.activeVideoDevice?.position == .front)
            self.previewRenderer.setPreviewMirrored(isFront)
            if conn.isVideoMirroringSupported {
                if conn.automaticallyAdjustsVideoMirroring {
                    conn.automaticallyAdjustsVideoMirroring = false
                }
                // Always stream unmirrored real-world video to PC/OBS/Discord
                // (Discord mirrors your own self-preview automatically, and viewers see readable text).
                if conn.isVideoMirrored != false {
                    conn.isVideoMirrored = false
                    changed = true
                }
            }
            if changed {
                self.videoEncoder.requestKeyframe()
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.streamClient.updateHello(self.buildHelloPayload())
                }
            }
        }
    }

    @MainActor
    private func currentVideoOrientation() -> AVCaptureVideoOrientation {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        switch scene?.interfaceOrientation {
        case .portrait:
            return .portrait
        case .portraitUpsideDown:
            return .portraitUpsideDown
        case .landscapeLeft:
            return .landscapeLeft
        case .landscapeRight:
            return .landscapeRight
        default:
            return .portrait
        }
    }

    // MARK: - Streaming Connection

    @MainActor
    func connectToServer(_ server: DiscoveredServer) {
        hasAttemptedAutoConnect = true
        streamClient.connect(
            target: .endpoint(server.endpoint, label: server.name),
            hello: buildHelloPayload()
        )
    }

    @MainActor
    func connectManual() {
        let host = settings.hostIP.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            if let first = bonjour.servers.first {
                connectToServer(first)
            } else {
                telemetry.connectionState = .error("No PC found yet")
            }
            return
        }
        hasAttemptedAutoConnect = true
        let port = UInt16(max(1, min(65535, settings.port)))
        streamClient.connect(target: .hostPort(host: host, port: port), hello: buildHelloPayload())
    }

    @MainActor
    func toggleStream() {
        if telemetry.connectionState.isActive {
            streamClient.disconnect()
        } else {
            if let first = bonjour.servers.first, settings.hostIP.trimmingCharacters(in: .whitespaces).isEmpty {
                connectToServer(first)
            } else {
                connectManual()
            }
        }
    }

    @MainActor
    func tryAutoConnectIfNeeded(discovered: [DiscoveredServer]) {
        guard settings.autoConnect, !hasAttemptedAutoConnect, !telemetry.connectionState.isActive else { return }
        if let first = discovered.first {
            connectToServer(first)
        } else if !settings.hostIP.trimmingCharacters(in: .whitespaces).isEmpty {
            connectManual()
        }
    }

    // MARK: - Live Controls

    @MainActor
    func applyTransformSettings() {
        syncHotConfig()
        videoEncoder.requestKeyframe()
        streamClient.updateHello(buildHelloPayload())
    }

    @MainActor
    func applyEncoderSettings() {
        syncHotConfig()
        videoEncoder.configure(
            fps: settings.fps,
            bitrateMbps: settings.videoBitrateMbps,
            isHEVC: settings.videoCodec.isHEVC
        )
        audioEncoder.configure(
            isPCM: settings.audioCodecMode.isPCM,
            bitrateKbps: settings.effectiveAudioBitrateKbps,
            gain: settings.micGain
        )
        streamClient.updateHello(buildHelloPayload())
    }

    @MainActor
    func applyAudioHardwareSettings() {
        let lens = settings.cameraLens
        let profile = settings.audioInputProfile
        let capsule = settings.micCapsule
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureAudioSession(lens: lens, profile: profile, capsule: capsule)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.streamClient.updateHello(self.buildHelloPayload())
            }
        }
    }

    @MainActor
    func reconfigureCamera() {
        syncHotConfig()
        configureSession()
    }

    @MainActor
    func cycleCamera() {
        switch settings.cameraLens {
        case .backDualWide, .backWide, .backUltraWide:
            settings.cameraLens = .front
        case .front:
            settings.cameraLens = .backDualWide
        }
        reconfigureCamera()
    }

    @MainActor
    func setDisplayZoom(_ displayZoom: CGFloat) {
        sessionQueue.async { [weak self] in
            guard let self, let dev = self.activeVideoDevice else { return }
            let rawTarget = displayZoom * self.displayZoomDivisor
            let minZ = dev.minAvailableVideoZoomFactor
            let maxZ = max(minZ, min(min(dev.maxAvailableVideoZoomFactor, dev.activeFormat.videoMaxZoomFactor), 12.0))
            let clamped = max(minZ, min(maxZ, rawTarget))
            do {
                try dev.lockForConfiguration()
                dev.videoZoomFactor = clamped
                dev.unlockForConfiguration()
                let shown = clamped / self.displayZoomDivisor
                Task { @MainActor [weak self] in
                    self?.telemetry.currentZoom = shown
                }
            } catch {}
        }
    }

    @MainActor
    func setTorchLevel(_ level: Float) {
        let clamped = max(0.0, min(1.0, level))
        telemetry.torchLevel = clamped
        sessionQueue.async { [weak self] in
            guard let dev = self?.activeVideoDevice, dev.hasTorch else { return }
            do {
                try dev.lockForConfiguration()
                if clamped <= 0.01 {
                    dev.torchMode = .off
                } else {
                    try dev.setTorchModeOn(level: clamped)
                }
                dev.unlockForConfiguration()
            } catch {}
        }
    }

    @MainActor
    func toggleTorch() {
        setTorchLevel(telemetry.torchLevel > 0.05 ? 0.0 : 0.5)
    }

    @MainActor
    func focusAndExpose(at normalizedPoint: CGPoint) {
        sessionQueue.async { [weak self] in
            guard let dev = self?.activeVideoDevice else { return }
            do {
                try dev.lockForConfiguration()
                if dev.isFocusPointOfInterestSupported, dev.isFocusModeSupported(.autoFocus) {
                    dev.focusPointOfInterest = normalizedPoint
                    dev.focusMode = .autoFocus
                }
                if dev.isExposurePointOfInterestSupported, dev.isExposureModeSupported(.autoExpose) {
                    dev.exposurePointOfInterest = normalizedPoint
                    dev.exposureMode = .autoExpose
                }
                dev.unlockForConfiguration()
                Task { @MainActor [weak self] in
                    self?.telemetry.focusExposureLocked = false
                }
            } catch {}
        }
    }

    @MainActor
    func setFocusExposureLock(_ locked: Bool) {
        telemetry.focusExposureLocked = locked
        sessionQueue.async { [weak self] in
            guard let dev = self?.activeVideoDevice else { return }
            do {
                try dev.lockForConfiguration()
                if locked {
                    if dev.isFocusModeSupported(.locked) { dev.focusMode = .locked }
                    if dev.isExposureModeSupported(.locked) { dev.exposureMode = .locked }
                } else {
                    if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
                    if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
                }
                dev.unlockForConfiguration()
            } catch {}
        }
    }

    @MainActor
    func setWhiteBalanceLock(_ locked: Bool) {
        telemetry.whiteBalanceLocked = locked
        sessionQueue.async { [weak self] in
            guard let dev = self?.activeVideoDevice else { return }
            do {
                try dev.lockForConfiguration()
                if locked, dev.isWhiteBalanceModeSupported(.locked) {
                    dev.whiteBalanceMode = .locked
                } else if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    dev.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                dev.unlockForConfiguration()
            } catch {}
        }
    }

    @MainActor
    func setExposureBias(_ bias: Float) {
        telemetry.exposureBias = bias
        sessionQueue.async { [weak self] in
            guard let dev = self?.activeVideoDevice else { return }
            let clamped = max(dev.minExposureTargetBias, min(dev.maxExposureTargetBias, bias))
            do {
                try dev.lockForConfiguration()
                dev.setExposureTargetBias(clamped, completionHandler: nil)
                dev.unlockForConfiguration()
            } catch {}
        }
    }

    // MARK: - Private Setup

    private func syncHotConfig() {
        configLock.lock()
        hotFlipV = settings.flipVertical
        hotFlipH = settings.flipHorizontal
        hotRotTurns = settings.rotationQuarterTurns
        hotAudioEnabled = settings.audioEnabled
        configLock.unlock()
    }

    private func wireCallbacks() {
        videoEncoder.onEncodedFrame = { [weak self] data, isKeyframe, isHEVC, encodeMs in
            guard let self else { return }
            self.configLock.lock()
            self.emaEncodeMs = self.emaEncodeMs <= 0.001 ? encodeMs : (self.emaEncodeMs * 0.85 + encodeMs * 0.15)
            self.configLock.unlock()
            self.streamClient.sendVideoFrame(data, isKeyframe: isKeyframe, isHEVC: isHEVC)
        }

        audioEncoder.onEncodedAudio = { [weak self] data, isPCM, isStereo in
            self?.streamClient.sendAudioFrame(data, isPCM: isPCM, isStereo: isStereo)
        }

        audioEncoder.onAudioLevel = { [weak self] db in
            Task { @MainActor [weak self] in
                self?.telemetry.audioLevelDb = db
            }
        }

        streamClient.onStateChanged = { [weak self] state in
            Task { @MainActor [weak self] in
                self?.telemetry.connectionState = state
                if !state.isConnected {
                    self?.telemetry.txVideoMbps = 0
                    self?.telemetry.txAudioKbps = 0
                    self?.telemetry.txFps = 0
                    self?.telemetry.rttMs = 0
                    self?.telemetry.decodeMs = 0
                }
            }
        }

        streamClient.onTxMetrics = { [weak self] vMbps, aKbps, fps in
            guard let self else { return }
            self.configLock.lock()
            let enc = self.emaEncodeMs
            self.configLock.unlock()
            Task { @MainActor [weak self] in
                self?.telemetry.txVideoMbps = vMbps
                self?.telemetry.txAudioKbps = aKbps
                self?.telemetry.txFps = fps
                self?.telemetry.encodeMs = enc
            }
        }

        streamClient.onPongReceived = { [weak self] pong, rttMs in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.telemetry.rttMs = rttMs
                self.telemetry.rxFps = pong.rx_fps
                self.telemetry.rxVideoMbps = pong.rx_video_mbps
                self.telemetry.rxAudioKbps = pong.rx_audio_kbps
                self.telemetry.decodeMs = pong.decode_ms
                self.telemetry.droppedFrames = pong.dropped_frames
                self.telemetry.audioActiveOnPC = pong.audio_active
            }
        }

        streamClient.onKeyframeRequested = { [weak self] in
            self?.videoEncoder.requestKeyframe()
        }
    }

    @MainActor
    private func buildHelloPayload() -> HelloConfigPayload {
        let orientation = currentVideoOrientation()
        let baseIsPortrait = (orientation == .portrait || orientation == .portraitUpsideDown)
        let turns = ((settings.rotationQuarterTurns % 4) + 4) % 4
        let swapped = (turns % 2 == 1) != baseIsPortrait
        let w = swapped ? settings.resolution.height : settings.resolution.width
        let h = swapped ? settings.resolution.width : settings.resolution.height
        let actualHz = Int(AVAudioSession.sharedInstance().sampleRate.rounded())
        return HelloConfigPayload(
            device: UIDevice.current.name,
            video_codec: settings.videoCodec.wireName,
            width: w,
            height: h,
            fps: settings.fps,
            video_bitrate_kbps: Int(settings.videoBitrateMbps * 1000),
            audio_enabled: settings.audioEnabled,
            audio_codec: settings.audioCodecMode.wireCodec,
            audio_sample_rate: 48000,
            audio_capture_hz: actualHz > 0 ? actualHz : audioEncoder.actualInputSampleRate,
            audio_channels: 1,
            audio_bitrate_kbps: settings.effectiveAudioBitrateKbps
        )
    }

    private func requestPermission(for mediaType: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: mediaType) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: mediaType)
        default:
            return false
        }
    }

    private func selectCamera(for choice: CameraLensChoice) -> AVCaptureDevice? {
        switch choice {
        case .backDualWide:
            return AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        case .backWide:
            return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        case .backUltraWide:
            return AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        case .front:
            return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        }
    }

    private func configureAudioSession(lens: CameraLensChoice,
                                       profile: AudioInputProfile,
                                       capsule: MicCapsuleChoice) {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        let audioSession = AVAudioSession.sharedInstance()
        do {
            // Dedicated .record category (no playback/AEC interference, no .mixWithOthers 44.1 kHz lock,
            // no Bluetooth HFP 8 kHz downgrade).
            // .measurement = Studio Raw (linear preamp, zero iOS AGC/compression/beamforming artifacts).
            // .videoRecording = Apple's camera-matched tuning with mild ambient wind/noise reduction.
            let mode: AVAudioSession.Mode = profile.isStudioRaw ? .measurement : .videoRecording
            try audioSession.setCategory(.record, mode: mode, options: [])
            try audioSession.setPreferredSampleRate(48_000.0)
            try audioSession.setPreferredIOBufferDuration(0.005) // 5 ms hardware buffer
            try audioSession.setActive(true)

            // Select exact built-in microphone capsule & polar pattern (iPhone 12 has Front/Back/Bottom mics)
            if let builtInMic = audioSession.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                try? audioSession.setPreferredInput(builtInMic)
                if let sources = builtInMic.dataSources, !sources.isEmpty {
                    let desiredOrientation: AVAudioSession.Orientation
                    switch capsule {
                    case .auto:
                        desiredOrientation = (lens == .front) ? .front : .back
                    case .bottom:
                        desiredOrientation = .bottom
                    case .front:
                        desiredOrientation = .front
                    case .back:
                        desiredOrientation = .back
                    }

                    let chosenSource = sources.first(where: { $0.orientation == desiredOrientation })
                        ?? sources.first(where: { $0.orientation == .bottom })
                        ?? sources.first

                    if let ds = chosenSource {
                        if let supported = ds.supportedPolarPatterns, !supported.isEmpty {
                            if profile.isStudioRaw {
                                if supported.contains(.omnidirectional) {
                                    try? ds.setPreferredPolarPattern(.omnidirectional)
                                }
                            } else {
                                if supported.contains(.subcardioid) {
                                    try? ds.setPreferredPolarPattern(.subcardioid)
                                } else if supported.contains(.cardioid) {
                                    try? ds.setPreferredPolarPattern(.cardioid)
                                } else if supported.contains(.omnidirectional) {
                                    try? ds.setPreferredPolarPattern(.omnidirectional)
                                }
                            }
                        }
                        try? builtInMic.setPreferredDataSource(ds)
                    }
                }
            }
        } catch {}
    }

    @MainActor
    private func configureSession() {
        let lens = settings.cameraLens
        let res = settings.resolution
        let targetFps = settings.fps
        let bitrate = settings.videoBitrateMbps
        let isHEVC = settings.videoCodec.isHEVC
        let stabChoice = settings.stabilization
        let audioIsPCM = settings.audioCodecMode.isPCM
        let audioProfile = settings.audioInputProfile
        let micCapsule = settings.micCapsule
        let audioBitrateKbps = settings.effectiveAudioBitrateKbps
        let micGain = settings.micGain
        let desiredOrientation = currentVideoOrientation()

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.session.automaticallyConfiguresApplicationAudioSession = false
            self.configureAudioSession(lens: lens, profile: audioProfile, capsule: micCapsule)

            self.session.beginConfiguration()
            self.session.sessionPreset = .inputPriority

            // Remove previous inputs
            if let oldV = self.videoInput { self.session.removeInput(oldV) }
            if let oldA = self.audioInput { self.session.removeInput(oldA) }
            self.videoInput = nil
            self.audioInput = nil

            guard let cam = self.selectCamera(for: lens),
                  let vIn = try? AVCaptureDeviceInput(device: cam),
                  self.session.canAddInput(vIn) else {
                self.session.commitConfiguration()
                return
            }
            self.session.addInput(vIn)
            self.videoInput = vIn
            self.activeVideoDevice = cam

            // Pick best matching resolution + FPS format on camera
            self.applyCameraFormat(device: cam, targetW: res.width, targetH: res.height, targetFps: targetFps)

            // Virtual Dual-Wide starts at 0.5x (zoomFactor 1.0); default to 1.0x Wide (zoomFactor 2.0)
            let isDualWide = (cam.deviceType == .builtInDualWideCamera || cam.deviceType == .builtInTripleCamera)
            self.displayZoomDivisor = isDualWide ? 2.0 : (cam.deviceType == .builtInUltraWideCamera ? 2.0 : 1.0)
            let minZ = cam.minAvailableVideoZoomFactor
            let maxZ = max(minZ, min(cam.maxAvailableVideoZoomFactor, cam.activeFormat.videoMaxZoomFactor))
            let initialRawZoom = isDualWide ? min(maxZ, 2.0) : minZ
            do {
                try cam.lockForConfiguration()
                cam.videoZoomFactor = max(minZ, min(maxZ, initialRawZoom))
                cam.unlockForConfiguration()
            } catch {}

            let minDisp = minZ / self.displayZoomDivisor
            let maxDisp = min(maxZ, 10.0) / self.displayZoomDivisor
            let curDisp = cam.videoZoomFactor / self.displayZoomDivisor

            // Add microphone input only if authorized
            if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
               let mic = AVCaptureDevice.default(for: .audio),
               let aIn = try? AVCaptureDeviceInput(device: mic),
               self.session.canAddInput(aIn) {
                self.session.addInput(aIn)
                self.audioInput = aIn
            }

            // Configure video output
            if !self.session.outputs.contains(self.videoOutput) {
                self.videoOutput.alwaysDiscardsLateVideoFrames = true
                self.videoOutput.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                ]
                self.videoOutput.setSampleBufferDelegate(self, queue: self.videoOutputQueue)
                if self.session.canAddOutput(self.videoOutput) {
                    self.session.addOutput(self.videoOutput)
                }
            }

            if let conn = self.videoOutput.connection(with: .video) {
                if conn.isVideoOrientationSupported {
                    conn.videoOrientation = desiredOrientation
                    self.activeVideoOrientation = desiredOrientation
                }
                if conn.isVideoMirroringSupported {
                    // Must disable automatic mirroring before setting isVideoMirrored (otherwise AVFoundation throws NSException).
                    // Stream unmirrored real-world video to PC/OBS/Discord; mirror ONLY the on-phone selfie preview for Front camera.
                    conn.automaticallyAdjustsVideoMirroring = false
                    conn.isVideoMirrored = false
                }
                self.previewRenderer.setPreviewMirrored(cam.position == .front)
                if conn.isVideoStabilizationSupported {
                    switch stabChoice {
                    case .off: conn.preferredVideoStabilizationMode = .off
                    case .standard: conn.preferredVideoStabilizationMode = .standard
                    case .cinematic: conn.preferredVideoStabilizationMode = .cinematic
                    }
                }
            }

            // Configure audio output
            if self.audioInput != nil, !self.session.outputs.contains(self.audioOutput) {
                self.audioOutput.setSampleBufferDelegate(self, queue: self.audioOutputQueue)
                if self.session.canAddOutput(self.audioOutput) {
                    self.session.addOutput(self.audioOutput)
                }
            }

            self.session.commitConfiguration()

            // Re-lock camera frame duration after commitConfiguration so 60 fps sticks reliably
            self.lockFrameRate(device: cam, targetFps: targetFps)

            self.videoEncoder.configure(fps: targetFps, bitrateMbps: bitrate, isHEVC: isHEVC)
            self.audioEncoder.configure(isPCM: audioIsPCM, bitrateKbps: audioBitrateKbps, gain: micGain)

            if !self.session.isRunning {
                self.session.startRunning()
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.telemetry.minZoom = minDisp
                self.telemetry.maxZoom = max(minDisp, maxDisp)
                self.telemetry.currentZoom = curDisp
                self.telemetry.torchLevel = 0
                self.telemetry.focusExposureLocked = false
                self.telemetry.whiteBalanceLocked = false
                self.telemetry.exposureBias = 0
                self.streamClient.updateHello(self.buildHelloPayload())
            }
        }
    }

    private func applyCameraFormat(device: AVCaptureDevice, targetW: Int, targetH: Int, targetFps: Int) {
        func findBestFormat(requireFps: Bool) -> AVCaptureDevice.Format? {
            var bestFormat: AVCaptureDevice.Format?
            var bestScore = Int.max

            for fmt in device.formats {
                let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
                let w = Int(dims.width)
                let h = Int(dims.height)
                let maxRate = fmt.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
                if requireFps && maxRate < Double(targetFps) - 0.5 {
                    continue
                }

                // Prefer exact resolution match, NV12 (420v/420f), and standard video (avoid 240fps narrow-FOV slo-mo)
                let subType = CMFormatDescriptionGetMediaSubType(fmt.formatDescription)
                let isNV12 = (subType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                              subType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
                let dimPenalty = abs(w - targetW) + abs(h - targetH)
                let sloMoPenalty = maxRate > 65.0 ? 200 : 0
                let score = dimPenalty * 10 + (isNV12 ? 0 : 500) + sloMoPenalty
                if score < bestScore {
                    bestScore = score
                    bestFormat = fmt
                }
            }
            return bestFormat
        }

        guard let chosen = findBestFormat(requireFps: true) ?? findBestFormat(requireFps: false) else {
            return
        }

        // Find the AVFrameRateRange that best covers targetFps and clamp CMTime strictly inside it
        // (setting a duration outside the supported range throws an Objective-C NSInvalidArgumentException).
        let targetRate = Double(targetFps)
        let matchingRange = chosen.videoSupportedFrameRateRanges.first {
            $0.minFrameRate <= targetRate + 0.5 && $0.maxFrameRate >= targetRate - 0.5
        } ?? chosen.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate })

        do {
            try device.lockForConfiguration()
            device.activeFormat = chosen
            if let range = matchingRange {
                let desired = CMTime(value: 1, timescale: CMTimeScale(max(1, targetFps)))
                let clamped = CMTimeMaximum(range.minFrameDuration, CMTimeMinimum(range.maxFrameDuration, desired))
                device.activeVideoMinFrameDuration = clamped
                device.activeVideoMaxFrameDuration = clamped
            }
            device.unlockForConfiguration()
        } catch {}
    }

    private func lockFrameRate(device: AVCaptureDevice, targetFps: Int) {
        let targetRate = Double(targetFps)
        let ranges = device.activeFormat.videoSupportedFrameRateRanges
        guard let range = ranges.first(where: { $0.minFrameRate <= targetRate + 0.5 && $0.maxFrameRate >= targetRate - 0.5 })
            ?? ranges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) else {
            return
        }
        do {
            try device.lockForConfiguration()
            let desired = CMTime(value: 1, timescale: CMTimeScale(max(1, targetFps)))
            let clamped = CMTimeMaximum(range.minFrameDuration, CMTimeMinimum(range.maxFrameDuration, desired))
            device.activeVideoMinFrameDuration = clamped
            device.activeVideoMaxFrameDuration = clamped
            device.unlockForConfiguration()
        } catch {}
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate & Audio

extension CameraEngine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        if output === videoOutput {
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

            configLock.lock()
            let flipV = hotFlipV
            let flipH = hotFlipH
            let rotTurns = hotRotTurns
            configLock.unlock()

            let processed = processor.process(
                pixelBuffer: pixelBuffer,
                flipVertical: flipV,
                flipHorizontal: flipH,
                rotationQuarterTurns: rotTurns
            )

            // Always update live WYSIWYG Metal preview (coalesced onto main thread)
            previewRenderer.update(image: processed.image)

            let w = CVPixelBufferGetWidth(processed.buffer)
            let h = CVPixelBufferGetHeight(processed.buffer)
            if w != lastSentWidth || h != lastSentHeight {
                lastSentWidth = w
                lastSentHeight = h
                Task { @MainActor [weak self] in
                    self?.telemetry.activeResolutionText = "\(w)×\(h)"
                }
            }

            // Encode and stream only if connection has headroom (zero TCP bufferbloat)
            if streamClient.canAcceptVideoFrame() {
                let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                videoEncoder.encode(pixelBuffer: processed.buffer, pts: pts)
            }
        } else if output === audioOutput {
            configLock.lock()
            let enabled = hotAudioEnabled
            configLock.unlock()
            guard enabled else { return }
            audioEncoder.process(sampleBuffer: sampleBuffer)
        }
    }
}
