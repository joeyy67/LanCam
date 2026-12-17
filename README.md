# LanCam

**Ultra-low-latency iPhone webcam + high-bitrate (128–320 kbps AAC / 768 kbps Lossless PCM) microphone for Linux — paired with a dedicated Raspberry Pi 5 GHz Wi-Fi Access Point.**

No paid apps, no Apple Developer Program ($99/yr) required, no Mac required (compiled automatically via GitHub Actions), and native support for **OBS Studio**, **Discord**, **Zoom**, and browsers simultaneously via `v4l2loopback` + PipeWire.

---

## Why LanCam?

Browser/WebRTC webcam hacks work in a pinch, but they suffer from browser sleep/throttling, limited camera controls (no smooth 0.5×–5× lens switching, no vertical mirror, no focus/exposure lock, no OLED blackout), and extra WebRTC jitter-buffer latency.

**LanCam** is a purpose-built native pipeline from end to end:

```
┌─────────────────────────┐   5 GHz 802.11ac (VHT80, WMM)   ┌─────────────────────────┐
│  iPhone (LanCam iOS)    │ ──────────────────────────────► │  Raspberry Pi 4 / 5     │
│  • Metal GPU Transforms │        ~1–3 ms Wi-Fi hop        │  Bridged 5 GHz AP (br0) │
│  • VideoToolbox H.264/5 │                                 │  (eth0 + wlan0 L2 bridge│
│  • AudioToolbox AAC/PCM │                                 │   zero NAT, full LAN)   │
└─────────────────────────┘                                 └───────────┬─────────────┘
                                                                        │ Gigabit Ethernet (~0.2 ms)
                                                                        ▼
                                                            ┌─────────────────────────┐
                                                            │  Linux PC (C++20)       │
                                                            │  • Zero-delay FFmpeg    │
                                                            │    slice decode (~1.5ms)│
                                                            │  • /dev/video10 (OBS)   │
                                                            │  • /dev/video11 (Discord│
                                                            │  • PipeWire Virtual Mic │
                                                            │  • Avahi mDNS discovery │
                                                            └─────────────────────────┘
```

---

## Features

### iPhone App (`ios-app/`)
- **Hardware Video Encoding (`VideoToolbox`)**: Real-time, zero-B-frame (`AllowFrameReordering=false`, `MaxFrameDelayCount=1`) **H.264** and **HEVC (H.265)** up to **4K / 1080p @ 60 fps**, configurable **4–30 Mbps**.
- **High-Bitrate Studio Audio (`AudioToolbox`, 48 kHz)**:
  - **AAC-LC**: **128 kbps**, **192 kbps** (default), **256 kbps**, or **320 kbps**
  - **Lossless PCM S16LE**: **768 kbps** in 10 ms chunks (zero codec framing latency!)
  - Uses iOS `.measurement` audio session mode to bypass voice-call narrowband compression, plus live mic gain (`0.5×–3.0×`) and animated **VU meter**.
- **Zero-Glitch Live GPU Transforms (`Metal` / `CoreImage`)**:
  - **Mirror Vertically (Flip V)** & **Mirror Horizontally (Flip H)**
  - **Rotate 0° / 90° / 180° / 270°** — toggles in 1 frame without restarting the stream or breaking OBS/Discord
  - **WYSIWYG Metal Preview** — what you see on your iPhone matches OBS & Discord 1:1
- **Pro Camera Optics**:
  - Seamless **Dual-Wide (`0.5×` Ultra-Wide to `5×`)**, Back Wide (`1×`), Back Ultra-Wide (`0.5×`), and Front Camera
  - Pinch-to-zoom, quick zoom pills (`0.5×`, `1×`, `2×`, `3×`, `5×`), and precision zoom slider
  - Tap-to-focus & expose with reticle, **AF/AE Lock**, **White Balance Lock**, **Exposure Bias (`-2.0` to `+2.0 EV`)**, **Torch brightness slider**, and **Stabilization** (`Off` for lowest latency / `Standard` / `Cinematic`)
- **Live Telemetry HUD**:
  - Real-time **Video Mbps**, **Audio kbps**, **FPS** (TX & PC RX), **Network RTT (ms)**, **iPhone Encode (ms)**, **PC Decode (ms)**, **Estimated End-to-End Latency (ms)**, dropped frames, battery %, and thermal state.
- **OLED Screen Saver Mode**: One tap turns the screen pure `#000000` black with a faint status line to keep your iPhone cool and save battery during long streams/calls.
- **Zero-Config LAN Discovery**: Automatically finds your Linux PC over **Bonjour / Avahi (`_lancam._tcp`)** with optional Auto-Connect on launch.

### Linux Receiver (`linux-receiver/`)
- **Native C++20 daemon** (~13 MB RAM, ~1.5 ms 1080p60 decode via `libavcodec` slice threading + `AV_CODEC_FLAG_LOW_DELAY`).
- **Simultaneous Multi-App Output**: Writes every decoded frame to multiple `v4l2loopback` devices at once (e.g., `/dev/video10` for OBS and `/dev/video11` for Discord/Zoom/browsers) with fixed 1080p YUYV canvas & automatic aspect-ratio letterboxing so rotating your phone mid-call never breaks OBS or Discord.
- **PipeWire Virtual Microphone**: Publishes both `lancam_mic.monitor` (for OBS) and a real remapped source **`LanCam_Microphone`** (so Discord, Zoom, and browsers see it as a native mic!) with true dual-mono stereo upmixing (no dead right channel).
- **Local Status API**: `curl http://127.0.0.1:5943/status` returns live JSON telemetry.
- **User Systemd Service**: Auto-starts cleanly on desktop login.

### Raspberry Pi 5 GHz Access Point (`pi/`)
- One-command setup script (`pi/setup-bridged-ap.sh`) creating a **persistent Layer-2 bridged 5 GHz 802.11ac (80 MHz VHT80) Access Point** (`br0` bridging `eth0` + `wlan0`) with **WMM QoS** enabled, **Wi-Fi power save disabled**, and automatic startup on boot.
- Zero double-NAT, full internet access via Ethernet, same LAN subnet as your PC so Bonjour/mDNS and SideStore Wi-Fi refresh work seamlessly.

---

## Quick Start

### 1. Set Up the Linux PC Receiver (Arch / CachyOS / Debian / Ubuntu)

#### Install Dependencies
**Arch / CachyOS:**
```bash
sudo pacman -S --needed cmake gcc pkgconf ffmpeg libpulse avahi nss-mdns v4l2loopback-dkms v4l2loopback-utils
sudo systemctl enable --now avahi-daemon
```

**Ubuntu / Debian:**
```bash
sudo apt install cmake g++ pkg-config libavcodec-dev libavutil-dev libswscale-dev \
  libswresample-dev libpulse-dev avahi-daemon avahi-utils v4l2loopback-dkms v4l2loopback-utils
```

#### Configure Two Persistent Virtual Webcams (OBS + Discord)
Create `/etc/modprobe.d/v4l2loopback.conf`:
```ini
options v4l2loopback devices=2 video_nr=10,11 exclusive_caps=1,1 card_label="OBS Virtual Camera,LanCam (Discord)"
```
Load the module:
```bash
echo "v4l2loopback" | sudo tee /etc/modules-load.d/v4l2loopback.conf
sudo modprobe v4l2loopback
```

#### Build & Install the Auto-Starting Receiver Service
```bash
git clone https://github.com/joeyy67/LanCam.git
cd LanCam
./linux-receiver/scripts/install-service.sh
```
*(Automatically uses NVIDIA CUDA NVDEC hardware decoding when available, with fast SIMD CPU fallback.)*

#### Allow LanCam Through Your Firewall (if using UFW)
```bash
sudo ufw allow from 192.168.0.0/24 to any port 5942 proto tcp comment "LanCam"
```
*(Adjust `192.168.0.0/24` to match your LAN subnet, or use `sudo ufw allow 5942/tcp`.)*

#### Verify Without an iPhone (Synthetic 1080p60 + 192 kbps AAC Test)
```bash
python3 linux-receiver/scripts/test-pipeline.py --seconds 4 --fps 60
```
You should see `decode=~1.5ms`, `fps=60.0`, `audio_ok=True`, and `PASS`.

#### Selecting Devices in OBS & Discord
| App | Camera | Microphone |
|---|---|---|
| **OBS Studio** | `/dev/video10` (`OBS Virtual Camera`) | `LanCam_Audio_Sink` monitor or `LanCam_Microphone` |
| **Discord / Zoom / Browsers** | `/dev/video11` (second loopback device) | `LanCam_Microphone` (`lancam_mic_source`) |

---

### 2. Set Up the Raspberry Pi 5 GHz Bridged Hotspot (Optional, Recommended)

See **[docs/PI_HOTSPOT.md](docs/PI_HOTSPOT.md)** for full details, or run directly on your Raspberry Pi 4/5:

```bash
sudo ./pi/setup-bridged-ap.sh --ssid LanCam-5G --channel 36 --country US
```

Scan the printed QR code with your iPhone's built-in Camera app to join once with **Auto-Join** enabled. Your iPhone will automatically stay on the fast 5 GHz room AP whenever you're in range.

---

### 3. Install the iPhone App (No Mac, No Paid Apple Developer Account)

1. Download the pre-compiled unsigned **`LanCam.ipa`** from this repository's **[Releases](../../releases)** page (or **Actions → Build iOS IPA → Artifacts**).
2. Follow **[docs/SIDELOAD_SIDESTORE.md](docs/SIDELOAD_SIDESTORE.md)** to install **SideStore** (using `iloader` on Linux) + `LanCam.ipa` and set up automatic 7-day Wi-Fi refresh via iOS Shortcuts so the app never expires.

---

## Documentation

- **[docs/PI_HOTSPOT.md](docs/PI_HOTSPOT.md)** — Persistent Raspberry Pi 4/5 bridged 5 GHz 802.11ac AP architecture & troubleshooting
- **[docs/SIDELOAD_SIDESTORE.md](docs/SIDELOAD_SIDESTORE.md)** — Free Apple ID sideloading on Linux (`iloader` + SideStore) & automated 7-day refresh
- **[docs/PROTOCOL.md](docs/PROTOCOL.md)** — LanCam Wire Protocol v1 binary framing & latency design

---

## License

[MIT](LICENSE)
