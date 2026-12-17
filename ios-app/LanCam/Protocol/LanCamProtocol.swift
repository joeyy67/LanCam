import Darwin
import Foundation

enum LanCamPacketType: UInt8 {
    case helloConfig = 0x01
    case videoFrame  = 0x02
    case audioFrame  = 0x03
    case ping        = 0x04
    case pongStats   = 0x05
    case keyframeReq = 0x06
}

struct LanCamFlags {
    static let videoKeyframe: UInt8 = 1 << 0
    static let videoHEVC: UInt8     = 1 << 1

    static let audioPCMS16LE: UInt8 = 1 << 0
    static let audioStereo: UInt8   = 1 << 1
}

struct LanCamProtocol {
    static let magic0: UInt8 = 0x4C // 'L'
    static let magic1: UInt8 = 0x43 // 'C'
    static let version: UInt8 = 0x01
    static let headerSize = 16

    static func buildPacket(type: LanCamPacketType,
                            flags: UInt8,
                            seq: UInt32,
                            timestampMs: UInt32,
                            payload: Data) -> Data {
        var packet = Data(capacity: headerSize + payload.count)
        let flagsSeq: UInt32 = (UInt32(flags) << 24) | (seq & 0x00FF_FFFF)
        var beFlagsSeq = flagsSeq.bigEndian
        var beTimestamp = timestampMs.bigEndian
        var beLength = UInt32(payload.count).bigEndian

        packet.append(magic0)
        packet.append(magic1)
        packet.append(version)
        packet.append(type.rawValue)
        withUnsafeBytes(of: &beFlagsSeq) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &beTimestamp) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &beLength) { packet.append(contentsOf: $0) }
        packet.append(payload)
        return packet
    }

    static func parseHeader(_ data: Data) -> (type: LanCamPacketType, flags: UInt8, seq: UInt32, timestampMs: UInt32, payloadLen: UInt32)? {
        guard data.count >= headerSize else { return nil }
        let base = data.startIndex
        guard data[base] == magic0, data[base + 1] == magic1, data[base + 2] == version else { return nil }
        guard let type = LanCamPacketType(rawValue: data[base + 3]) else { return nil }

        let flagsSeq = data.readUInt32BE(at: 4)
        let flags = UInt8((flagsSeq >> 24) & 0xFF)
        let seq = flagsSeq & 0x00FF_FFFF
        let ts = data.readUInt32BE(at: 8)
        let len = data.readUInt32BE(at: 12)
        return (type, flags, seq, ts, len)
    }

    static func monotonicMicros() -> UInt64 {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        let ticks = mach_continuous_time()
        let nanos = (ticks / UInt64(info.denom)) * UInt64(info.numer) +
                    ((ticks % UInt64(info.denom)) * UInt64(info.numer)) / UInt64(info.denom)
        return nanos / 1_000
    }
}

private extension Data {
    func readUInt32BE(at offset: Int) -> UInt32 {
        let base = startIndex + offset
        let b0 = UInt32(self[base]) << 24
        let b1 = UInt32(self[base + 1]) << 16
        let b2 = UInt32(self[base + 2]) << 8
        let b3 = UInt32(self[base + 3])
        return b0 | b1 | b2 | b3
    }
}

struct HelloConfigPayload: Codable {
    let device: String
    let video_codec: String
    let width: Int
    let height: Int
    let fps: Int
    let video_bitrate_kbps: Int
    let audio_enabled: Bool
    let audio_codec: String
    let audio_sample_rate: Int
    let audio_capture_hz: Int
    let audio_channels: Int
    let audio_bitrate_kbps: Int
}

struct PongStatsPayload: Codable {
    let t_send_us: UInt64
    let rx_fps: Double
    let rx_video_mbps: Double
    let rx_audio_kbps: Double
    let decode_ms: Double
    let dropped_frames: UInt64
    let audio_active: Bool
    let mic_name: String?
    let v4l2_devices: [String]?
}
