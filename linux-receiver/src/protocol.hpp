#pragma once

#include <cstdint>
#include <cstring>

namespace lancam {

constexpr uint8_t MAGIC_0 = 0x4C; // 'L'
constexpr uint8_t MAGIC_1 = 0x43; // 'C'
constexpr uint8_t PROTO_VERSION = 0x01;
constexpr size_t HEADER_SIZE = 16;
constexpr uint32_t MAX_PAYLOAD_SIZE = 8 * 1024 * 1024; // 8 MiB safety cap

enum class PacketType : uint8_t {
    HelloConfig = 0x01,
    VideoFrame  = 0x02,
    AudioFrame  = 0x03,
    Ping        = 0x04,
    PongStats   = 0x05,
    KeyframeReq = 0x06,
};

// Video flags (high byte of flags_seq)
constexpr uint8_t VIDEO_FLAG_KEYFRAME = 1 << 0;
constexpr uint8_t VIDEO_FLAG_HEVC     = 1 << 1;

// Audio flags (high byte of flags_seq)
constexpr uint8_t AUDIO_FLAG_PCM_S16LE = 1 << 0; // 0 = AAC-LC ADTS, 1 = raw PCM S16LE
constexpr uint8_t AUDIO_FLAG_STEREO    = 1 << 1; // 0 = Mono, 1 = Stereo

struct PacketHeader {
    uint8_t magic0;
    uint8_t magic1;
    uint8_t version;
    PacketType type;
    uint8_t flags;
    uint32_t seq;         // 24-bit sequence number
    uint32_t timestamp_ms;
    uint32_t payload_len;
};

inline uint32_t read_be32(const uint8_t* p) {
    return (static_cast<uint32_t>(p[0]) << 24) |
           (static_cast<uint32_t>(p[1]) << 16) |
           (static_cast<uint32_t>(p[2]) << 8)  |
           (static_cast<uint32_t>(p[3]));
}

inline uint64_t read_be64(const uint8_t* p) {
    return (static_cast<uint64_t>(read_be32(p)) << 32) |
           static_cast<uint64_t>(read_be32(p + 4));
}

inline void write_be32(uint8_t* p, uint32_t v) {
    p[0] = static_cast<uint8_t>((v >> 24) & 0xFF);
    p[1] = static_cast<uint8_t>((v >> 16) & 0xFF);
    p[2] = static_cast<uint8_t>((v >> 8) & 0xFF);
    p[3] = static_cast<uint8_t>(v & 0xFF);
}

inline void write_be64(uint8_t* p, uint64_t v) {
    write_be32(p, static_cast<uint32_t>(v >> 32));
    write_be32(p + 4, static_cast<uint32_t>(v & 0xFFFFFFFF));
}

inline bool parse_header(const uint8_t buf[HEADER_SIZE], PacketHeader& out) {
    if (buf[0] != MAGIC_0 || buf[1] != MAGIC_1 || buf[2] != PROTO_VERSION) {
        return false;
    }
    out.magic0 = buf[0];
    out.magic1 = buf[1];
    out.version = buf[2];
    out.type = static_cast<PacketType>(buf[3]);
    uint32_t flags_seq = read_be32(buf + 4);
    out.flags = static_cast<uint8_t>((flags_seq >> 24) & 0xFF);
    out.seq = flags_seq & 0x00FFFFFF;
    out.timestamp_ms = read_be32(buf + 8);
    out.payload_len = read_be32(buf + 12);
    return out.payload_len <= MAX_PAYLOAD_SIZE;
}

inline void encode_header(uint8_t buf[HEADER_SIZE],
                          PacketType type,
                          uint8_t flags,
                          uint32_t seq,
                          uint32_t timestamp_ms,
                          uint32_t payload_len) {
    buf[0] = MAGIC_0;
    buf[1] = MAGIC_1;
    buf[2] = PROTO_VERSION;
    buf[3] = static_cast<uint8_t>(type);
    uint32_t flags_seq = (static_cast<uint32_t>(flags) << 24) | (seq & 0x00FFFFFF);
    write_be32(buf + 4, flags_seq);
    write_be32(buf + 8, timestamp_ms);
    write_be32(buf + 12, payload_len);
}

} // namespace lancam
