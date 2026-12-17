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
    private var emaEncodeMs: Double = 0.0
    private var healthTimer: Timer?
    private var hasAttemptedAutoConnect = false

    // Thread-safe snapshot of hot-path transform/audio settings
    private let configLock = NSLock()
    private var hotFlipV = false
    private var hotFlipH = false
    private var hotRotTurns = 0
    private var hotAudioEnabled = true
    private var lastSentWidth = 0
    private var lastSentHeight = 0

    @Published var permissionsGranted = false
    @Published var permissionError: String?

    init(settings: AppSettings, telemetry: TelemetryModel) {
        self.settings = settings
        self.telemetry = telemetry
        self.bonjour = BonjourBrowser()
        self.processor = VideoProcessor()
        self.previewRenderer = MetalPreviewRenderer(device: processor.mtlDevice, ciContext: processor.ciContext)
        super.init()

        syncHotConfig()
        wireCallbacks()
    }

    // MARK: - Lifecycle

    @MainActor
    func start() {
        UIApplication.shared.isIdleTimerDisabled = true
        bonjour.start()
        telemetry.refreshDeviceHealth()

        healthTimer?.invalidate()
        healthTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.telemetry.refreshDeviceHealth()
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
        UIApplication.shared.isIdleTimerDisabled = false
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
    }

    @MainActor
    func applyEncoderSettings() {
        syncHotConfig()
        videoEncoder.configure(
            fps: settings.fps,
            bitrateMbps: settings.videoBitrateMbps,
            isHEVC: settings.videoCodec.isHEVC
        )
        audioEncoder.configure(quality: settings.audioQuality, gain: settings.micGain)
        streamClient.updateHello(buildHelloPayload())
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
            let clamped = max(dev.minAvailableVideoZoomFactor,
                              min(min(dev.maxAvailableVideoZoomFactor, 12.0), rawTarget))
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
                if dev.isFocusPointOfInterestSupported {
                    dev.focusPointOfInterest = normalizedPoint
                    dev.focusMode = .autoFocus
                }
                if dev.isExposurePointOfInterestSupported {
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
            self.emaEncodeMs = self.emaEncodeMs <= 0.001 ? encodeMs : (self.emaEncodeMs * 0.85 + encodeMs * 0.15)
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
            let enc = self.emaEncodeMs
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

    private func buildHelloPayload() -> HelloConfigPayload {
        let turns = ((settings.rotationQuarterTurns % 4) + 4) % 4
        let swapped = (turns % 2 == 1)
        let w = swapped ? settings.resolution.height : settings.resolution.width
        let h = swapped ? settings.resolution.width : settings.resolution.height
        return HelloConfigPayload(
            device: UIDevice.current.name,
            video_codec: settings.videoCodec.wireName,
            width: w,
            height: h,
            fps: settings.fps,
            video_bitrate_kbps: Int(settings.videoBitrateMbps * 1000),
            audio_enabled: settings.audioEnabled,
            audio_codec: settings.audioQuality.wireCodec,
            audio_sample_rate: 48000,
            audio_channels: 1,
            audio_bitrate_kbps: settings.audioQuality.bitrateKbps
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

    private func configureAudioSession() {
        let audioSession = AVAudioSession.sharedInstance()
        do {
            // .measurement mode keeps flat 48 kHz studio response without voice-call bandwidth squeezing
            try audioSession.setCategory(.playAndRecord, mode: .measurement, options: [.mixWithOthers, .defaultToSpeaker])
            try audioSession.setPreferredSampleRate(48_000.0)
            try audioSession.setPreferredIOBufferDuration(0.005) // 5 ms hardware buffer for minimal latency
            try audioSession.setActive(true)
        } catch {}
    }

    private func configureSession() {
        let lens = settings.cameraLens
        let res = settings.resolution
        let targetFps = settings.fps
        let bitrate = settings.videoBitrateMbps
        let isHEVC = settings.videoCodec.isHEVC
        let stabChoice = settings.stabilization
        let audioQual = settings.audioQuality
        let micGain = settings.micGain

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureAudioSession()

            self.session.beginConfiguration()
            self.session.sessionPreset = .inputPriority

            // Remove previous inputs
            if let oldV = self.videoInput { self.session.removeInput(oldV) }
            if let oldA = self.audioInput { self.session.removeInput(oldA) }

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
            let initialRawZoom = isDualWide ? min(cam.maxAvailableVideoZoomFactor, 2.0) : 1.0
            do {
                try cam.lockForConfiguration()
                cam.videoZoomFactor = max(cam.minAvailableVideoZoomFactor, initialRawZoom)
                cam.unlockForConfiguration()
            } catch {}

            let minDisp = cam.minAvailableVideoZoomFactor / self.displayZoomDivisor
            let maxDisp = min(cam.maxAvailableVideoZoomFactor, 10.0) / self.displayZoomDivisor
            let curDisp = cam.videoZoomFactor / self.displayZoomDivisor

            // Add microphone input if authorized
            if let mic = AVCaptureDevice.default(for: .audio),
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
                    conn.videoOrientation = .landscapeRight
                }
                if conn.isVideoStabilizationSupported {
                    switch stabChoice {
                    case .off: conn.preferredVideoStabilizationMode = .off
                    case .standard: conn.preferredVideoStabilizationMode = .standard
                    case .cinematic: conn.preferredVideoStabilizationMode = .cinematic
                    }
                }
            }

            // Configure audio output
            if !self.session.outputs.contains(self.audioOutput) {
                self.audioOutput.setSampleBufferDelegate(self, queue: self.audioOutputQueue)
                if self.session.canAddOutput(self.audioOutput) {
                    self.session.addOutput(self.audioOutput)
                }
            }

            self.session.commitConfiguration()

            self.videoEncoder.configure(fps: targetFps, bitrateMbps: bitrate, isHEVC: isHEVC)
            self.audioEncoder.configure(quality: audioQual, gain: micGain)

            if !self.session.isRunning {
                self.session.startRunning()
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.telemetry.minZoom = minDisp
                self.telemetry.maxZoom = max(minDisp + 0.5, maxDisp)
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
        var bestFormat: AVCaptureDevice.Format?
        var bestScore = Int.max

        for fmt in device.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
            let w = Int(dims.width)
            let h = Int(dims.height)
            let supportsFps = fmt.videoSupportedFrameRateRanges.contains {
                $0.maxFrameRate >= Double(targetFps) - 0.5
            }
            guard supportsFps else { continue }

            // Prefer exact resolution match and NV12 (420v / 420f)
            let subType = CMFormatDescriptionGetMediaSubType(fmt.formatDescription)
            let isNV12 = (subType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                          subType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
            let dimPenalty = abs(w - targetW) + abs(h - targetH)
            let score = dimPenalty * 10 + (isNV12 ? 0 : 500)
            if score < bestScore {
                bestScore = score
                bestFormat = fmt
            }
        }

        guard let chosen = bestFormat else { return }
        let clampedFps = min(
            Double(targetFps),
            chosen.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 30.0
        )
        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(clampedFps.rounded()))

        do {
            try device.lockForConfiguration()
            device.activeFormat = chosen
            device.activeVideoMinFrameDuration = frameDuration
            device.activeVideoMaxFrameDuration = frameDuration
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

            // Always update live WYSIWYG Metal preview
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
