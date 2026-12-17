# LanCam Wire Protocol v1

LanCam streams low-latency video, audio, and bi-directional telemetry over a single TCP connection (default port **`5942`**) tuned for dedicated local networks:

- **`TCP_NODELAY = 1`** on both ends (disables Nagle coalescing)
- **`TCP_QUICKACK = 1`** on Linux receiver (eliminates 40 ms delayed ACK stalls)
- **DSCP EF (`IP_TOS = 0xB8` on Linux, `NWParameters.ServiceClass.interactiveVideo` on iOS)** so WMM-enabled 5 GHz APs prioritize media frames in the AC_VI / AC_VO hardware queue
- **Zero-Bufferbloat Sender Gate**: the iOS sender tracks in-flight video frames (`max = 2`). If the network stalls briefly, new camera frames are dropped *before* encoding rather than queuing in the kernel TCP send buffer, keeping glass-to-glass latency flat.

---

## Service Discovery (mDNS / Bonjour)

The Linux receiver advertises itself via Avahi:

- Service type: `_lancam._tcp`
- Default port: `5942`
- TXT records: `ver=1`, `proto=lancam-v1`

---

## Packet Framing (16-Byte Big-Endian Header)

Every message on the TCP stream begins with a fixed 16-byte header:

| Offset | Size | Field | Description |
|---:|---:|---|---|
| `0` | 2 | `magic` | ASCII `'L'` (`0x4C`), `'C'` (`0x43`) |
| `2` | 1 | `version` | `0x01` |
| `3` | 1 | `type` | Packet type ID (see table below) |
| `4` | 4 | `flags_seq` | High 8 bits: packet flags; Low 24 bits: wrapping sequence counter |
| `8` | 4 | `timestamp_ms` | Monotonic sender timestamp in milliseconds |
| `12` | 4 | `payload_len` | Payload size in bytes (`0 .. 8 MiB`) |
| `16` | `N` | `payload` | Packet body |

### Packet Types

| Type | Direction | Flags | Payload |
|---|---|---|---|
| `0x01` `HELLO_CONFIG` | iPhone → PC | `0` | UTF-8 JSON describing codec, resolution, fps, bitrate, and audio config |
| `0x02` `VIDEO_FRAME` | iPhone → PC | bit 0: IDR keyframe<br>bit 1: HEVC (`0` = H.264, `1` = HEVC) | Raw Annex-B access unit (`00 00 00 01 ...`). Keyframes prepend VPS/SPS/PPS. |
| `0x03` `AUDIO_FRAME` | iPhone → PC | bit 0: PCM S16LE (`0` = AAC-LC ADTS, `1` = raw PCM)<br>bit 1: Stereo (`0` = Mono, `1` = Stereo) | Single 7-byte ADTS + AAC-LC frame (1024 samples @ 48 kHz) or raw 48 kHz S16LE PCM chunk |
| `0x04` `PING` | iPhone → PC | `0` | 8-byte big-endian `uint64` monotonic sender timestamp in microseconds (`t_send_us`) |
| `0x05` `PONG_STATS` | PC → iPhone | `0` | UTF-8 JSON echoing `t_send_us` plus live receiver metrics (`rx_fps`, `rx_video_mbps`, `rx_audio_kbps`, `decode_ms`, `dropped_frames`, `audio_active`) |
| `0x06` `KEYFRAME_REQ` | PC → iPhone | `0` | Empty — requests an immediate IDR frame |

---

## Latency Budget Breakdown

Typical numbers over a Raspberry Pi 4 5 GHz VHT80 bridged AP + Gigabit Ethernet switch to Linux PC:

| Stage | Typical Time |
|---|---|
| iPhone Metal Transform (identity = 0 ms, flip/rotate = ~0.4 ms) | 0.0 – 0.5 ms |
| iPhone VideoToolbox Hardware Encode (1080p60, zero B-frames) | 3.0 – 6.0 ms |
| 5 GHz Wi-Fi AP + Gigabit Ethernet (one-way = RTT / 2) | 1.0 – 2.5 ms |
| Linux FFmpeg Slice-Threaded Decode + YUYV Scale | 1.5 – 3.5 ms |
| Capture/Display Frame Cadence (~0.5 frame @ 60 fps) | ~8.3 ms |
| **Total Estimated Glass-to-Glass** | **~14 – 22 ms** |
