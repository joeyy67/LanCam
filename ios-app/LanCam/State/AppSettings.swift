import Foundation
import SwiftUI
import UIKit

enum VideoResolutionPreset: String, CaseIterable, Identifiable {
    case hd720 = "720p"
    case fhd1080 = "1080p"
    case uhd4k = "4K"

    var id: String { rawValue }
    var width: Int {
        switch self {
        case .hd720: return 1280
        case .fhd1080: return 1920
        case .uhd4k: return 3840
        }
    }
    var height: Int {
        switch self {
        case .hd720: return 720
        case .fhd1080: return 1080
        case .uhd4k: return 2160
        }
    }
}

enum VideoCodecChoice: String, CaseIterable, Identifiable {
    case h264 = "H.264"
    case hevc = "HEVC"

    var id: String { rawValue }
    var wireName: String { self == .hevc ? "hevc" : "h264" }
    var isHEVC: Bool { self == .hevc }
}

enum AudioCodecMode: String, CaseIterable, Identifiable {
    case aac = "AAC-LC"
    case pcm = "Lossless PCM"

    var id: String { rawValue }
    var isPCM: Bool { self == .pcm }
    var wireCodec: String { isPCM ? "pcm_s16le" : "aac" }
}

enum AudioInputProfile: String, CaseIterable, Identifiable {
    case studioRaw = "Studio Raw (No DSP)"
    case videoMic = "Video Mic (iOS DSP)"

    var id: String { rawValue }
    var isStudioRaw: Bool { self == .studioRaw }
}

enum MicCapsuleChoice: String, CaseIterable, Identifiable {
    case auto = "Auto (Match Camera)"
    case bottom = "Bottom (Main Voice)"
    case front = "Front (Screen Side)"
    case back = "Back (Camera Side)"

    var id: String { rawValue }
}

enum AudioQualityPreset: String, CaseIterable, Identifiable {
    case aac128 = "AAC 128k"
    case aac192 = "AAC 192k"
    case aac256 = "AAC 256k"
    case aac320 = "AAC 320k"
    case pcmLossless = "PCM Lossless"

    var id: String { rawValue }

    var isPCM: Bool { self == .pcmLossless }

    var bitrateKbps: Int {
        switch self {
        case .aac128: return 128
        case .aac192: return 192
        case .aac256: return 256
        case .aac320: return 320
        case .pcmLossless: return 768
        }
    }

    var bitrateBps: UInt32 {
        UInt32(bitrateKbps * 1000)
    }

    var wireCodec: String {
        isPCM ? "pcm_s16le" : "aac"
    }
}

enum CameraLensChoice: String, CaseIterable, Identifiable {
    case backDualWide = "Back Dual (0.5x–5x)"
    case backWide = "Back Wide (1x)"
    case backUltraWide = "Back Ultra-Wide (0.5x)"
    case front = "Front Camera"

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .backDualWide: return "Back Camera (0.5x–5x)"
        case .backWide: return "Back Wide Only (1x)"
        case .backUltraWide: return "Back Ultra-Wide Only (0.5x)"
        case .front: return "Front Camera"
        }
    }
    var shortLabel: String {
        switch self {
        case .backDualWide: return "Back"
        case .backWide: return "Back 1x"
        case .backUltraWide: return "Back .5x"
        case .front: return "Front"
        }
    }
}

enum StabilizationChoice: String, CaseIterable, Identifiable {
    case off = "Off (Lowest Latency)"
    case standard = "Standard"
    case cinematic = "Cinematic"

    var id: String { rawValue }
}

enum ConnectionState: Equatable {
    case disconnected
    case connecting(String)
    case connected(String)
    case error(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var isActive: Bool {
        switch self {
        case .connecting, .connected: return true
        default: return false
        }
    }

    var label: String {
        switch self {
        case .disconnected: return "STANDBY"
        case .connecting(let h): return "CONNECTING \(h)"
        case .connected(let h): return "LIVE • \(h)"
        case .error(let msg): return "ERR: \(msg)"
        }
    }
}

final class AppSettings: ObservableObject {
    @AppStorage("hostIP") var hostIP: String = ""
    @AppStorage("port") var port: Int = 5942
    @AppStorage("autoConnect") var autoConnect: Bool = true

    @AppStorage("resolution") var resolutionRaw: String = VideoResolutionPreset.fhd1080.rawValue
    @AppStorage("fps") var fps: Int = 60
    @AppStorage("videoCodec") var videoCodecRaw: String = VideoCodecChoice.h264.rawValue
    @AppStorage("videoBitrateMbps") var videoBitrateMbps: Double = 12.0
    @AppStorage("stabilization") var stabilizationRaw: String = StabilizationChoice.off.rawValue

    @AppStorage("audioEnabled") var audioEnabled: Bool = true
    @AppStorage("audioQuality") var audioQualityRaw: String = AudioQualityPreset.aac192.rawValue
    @AppStorage("audioCodecMode") var audioCodecModeRaw: String = AudioCodecMode.pcm.rawValue
    @AppStorage("audioInputProfile") var audioInputProfileRaw: String = AudioInputProfile.studioRaw.rawValue
    @AppStorage("micCapsule") var micCapsuleRaw: String = MicCapsuleChoice.auto.rawValue
    @AppStorage("audioBitrateKbps") var audioBitrateKbps: Double = 256.0
    @AppStorage("micGain") var micGain: Double = 1.0

    @AppStorage("cameraLens") var cameraLensRaw: String = CameraLensChoice.backDualWide.rawValue
    @AppStorage("flipVertical") var flipVertical: Bool = false
    @AppStorage("flipHorizontal") var flipHorizontal: Bool = false
    @AppStorage("rotationQuarterTurns") var rotationQuarterTurns: Int = 0

    @AppStorage("showDetailedHUD") var showDetailedHUD: Bool = false
    @AppStorage("settingsSchemaVersion") var settingsSchemaVersion: Int = 0

    init() {
        // v1.0.4 streams true unmirrored webcam video (Discord mirrors self-preview automatically)
        // and mirrors only the on-phone Front camera preview. Reset legacy Flip H workaround once.
        if settingsSchemaVersion < 3 {
            flipVertical = false
            flipHorizontal = false
            rotationQuarterTurns = 0
            settingsSchemaVersion = 3
        }
    }

    var resolution: VideoResolutionPreset {
        get { VideoResolutionPreset(rawValue: resolutionRaw) ?? .fhd1080 }
        set { resolutionRaw = newValue.rawValue; objectWillChange.send() }
    }

    var videoCodec: VideoCodecChoice {
        get { VideoCodecChoice(rawValue: videoCodecRaw) ?? .h264 }
        set { videoCodecRaw = newValue.rawValue; objectWillChange.send() }
    }

    var audioQuality: AudioQualityPreset {
        get { AudioQualityPreset(rawValue: audioQualityRaw) ?? .aac192 }
        set { audioQualityRaw = newValue.rawValue; objectWillChange.send() }
    }

    var audioCodecMode: AudioCodecMode {
        get { AudioCodecMode(rawValue: audioCodecModeRaw) ?? .pcm }
        set { audioCodecModeRaw = newValue.rawValue; objectWillChange.send() }
    }

    var audioInputProfile: AudioInputProfile {
        get { AudioInputProfile(rawValue: audioInputProfileRaw) ?? .studioRaw }
        set { audioInputProfileRaw = newValue.rawValue; objectWillChange.send() }
    }

    var micCapsule: MicCapsuleChoice {
        get { MicCapsuleChoice(rawValue: micCapsuleRaw) ?? .auto }
        set { micCapsuleRaw = newValue.rawValue; objectWillChange.send() }
    }

    var effectiveAudioBitrateKbps: Int {
        audioCodecMode.isPCM ? 768 : max(128, min(320, Int(audioBitrateKbps.rounded())))
    }

    var cameraLens: CameraLensChoice {
        get { CameraLensChoice(rawValue: cameraLensRaw) ?? .backDualWide }
        set { cameraLensRaw = newValue.rawValue; objectWillChange.send() }
    }

    var stabilization: StabilizationChoice {
        get { StabilizationChoice(rawValue: stabilizationRaw) ?? .off }
        set { stabilizationRaw = newValue.rawValue; objectWillChange.send() }
    }

    var rotationDegrees: Int {
        ((rotationQuarterTurns % 4) + 4) % 4 * 90
    }
}

@MainActor
final class TelemetryModel: ObservableObject {
    nonisolated init() {}
    @Published var connectionState: ConnectionState = .disconnected
    @Published var txVideoMbps: Double = 0.0
    @Published var txAudioKbps: Double = 0.0
    @Published var txFps: Double = 0.0

    @Published var rxFps: Double = 0.0
    @Published var rxVideoMbps: Double = 0.0
    @Published var rxAudioKbps: Double = 0.0
    @Published var rttMs: Double = 0.0
    @Published var encodeMs: Double = 0.0
    @Published var decodeMs: Double = 0.0
    @Published var droppedFrames: UInt64 = 0
    @Published var audioActiveOnPC: Bool = false

    @Published var audioLevelDb: Float = -60.0
    @Published var currentZoom: CGFloat = 1.0
    @Published var minZoom: CGFloat = 0.5
    @Published var maxZoom: CGFloat = 5.0
    @Published var torchLevel: Float = 0.0
    @Published var exposureBias: Float = 0.0
    @Published var focusExposureLocked: Bool = false
    @Published var whiteBalanceLocked: Bool = false

    @Published var batteryLevel: Float = 1.0
    @Published var thermalState: ProcessInfo.ThermalState = .nominal
    @Published var activeResolutionText: String = "1920×1080"

    var estimatedTotalLatencyMs: Double {
        let frameBudget = txFps > 1 ? (1000.0 / txFps) * 0.5 : 16.0
        return encodeMs + (rttMs * 0.5) + decodeMs + frameBudget
    }

    var thermalLabel: String {
        switch thermalState {
        case .nominal: return "Cool"
        case .fair: return "Warm"
        case .serious: return "Hot"
        case .critical: return "Critical"
        @unknown default: return "OK"
        }
    }

    func refreshDeviceHealth() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let lvl = UIDevice.current.batteryLevel
        batteryLevel = lvl >= 0 ? lvl : 1.0
        thermalState = ProcessInfo.processInfo.thermalState
    }
}
