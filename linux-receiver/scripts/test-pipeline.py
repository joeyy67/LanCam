#!/usr/bin/env python3
"""Synthetic end-to-end test client for LanCam Linux Receiver.

Streams synthetic 1080p60 Annex-B H.264 video + 192 kbps AAC-LC ADTS audio
over LanCam Wire Protocol v1, measures live PING/PONG RTT and receiver decode
latency, and confirms V4L2 + PipeWire audio delivery without needing an iPhone.
"""
import argparse
import json
import socket
import struct
import subprocess
import sys
import threading
import time

MAGIC = b"LC"
VERSION = 1
PKT_HELLO = 0x01
PKT_VIDEO = 0x02
PKT_AUDIO = 0x03
PKT_PING = 0x04
PKT_PONG = 0x05


def pack_packet(pkt_type: int, flags: int, seq: int, ts_ms: int, payload: bytes) -> bytes:
    flags_seq = ((flags & 0xFF) << 24) | (seq & 0x00FFFFFF)
    hdr = struct.pack(">2sBBIII", MAGIC, VERSION, pkt_type, flags_seq, ts_ms & 0xFFFFFFFF, len(payload))
    return hdr + payload


def recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError("socket closed")
        buf.extend(chunk)
    return bytes(buf)


def iter_annexb_access_units(stream):
    """Splits a raw Annex-B H.264 bytestream into access units (one frame per yield)."""
    buf = bytearray()
    au = bytearray()
    has_vcl = False
    while True:
        chunk = stream.read(16384)
        if not chunk:
            if au:
                yield bytes(au)
            break
        buf.extend(chunk)
        # Find 4-byte start codes 00 00 00 01
        positions = []
        i = 0
        while True:
            idx = buf.find(b"\x00\x00\x00\x01", i)
            if idx == -1:
                break
            positions.append(idx)
            i = idx + 4
        if len(positions) < 2:
            continue
        for p_idx in range(len(positions) - 1):
            start = positions[p_idx]
            end = positions[p_idx + 1]
            nal = buf[start:end]
            nal_type = nal[4] & 0x1F
            is_vcl = nal_type in (1, 5)
            if has_vcl and nal_type in (1, 5, 7, 8, 9):
                yield bytes(au)
                au.clear()
                has_vcl = False
            au.extend(nal)
            if is_vcl:
                has_vcl = True
        del buf[: positions[-1]]


def iter_adts_frames(stream):
    """Splits a raw ADTS AAC stream into individual ADTS frames."""
    buf = bytearray()
    while True:
        chunk = stream.read(4096)
        if not chunk:
            break
        buf.extend(chunk)
        while len(buf) >= 7:
            if buf[0] != 0xFF or (buf[1] & 0xF0) != 0xF0:
                del buf[0]
                continue
            frame_len = ((buf[3] & 0x03) << 11) | (buf[4] << 3) | ((buf[5] & 0xE0) >> 5)
            if frame_len < 7:
                del buf[0]
                continue
            if len(buf) < frame_len:
                break
            yield bytes(buf[:frame_len])
            del buf[:frame_len]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=5942)
    ap.add_argument("--seconds", type=int, default=4)
    ap.add_argument("--fps", type=int, default=60)
    args = ap.parse_args()

    sock = socket.create_connection((args.host, args.port), timeout=5)
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    send_lock = threading.Lock()
    stop = threading.Event()
    pong_results = []

    def reader():
        try:
            while not stop.is_set():
                hdr = recv_exact(sock, 16)
                _, _, ptype, _, _, plen = struct.unpack(">2sBBIII", hdr)
                payload = recv_exact(sock, plen) if plen else b""
                if ptype == PKT_PONG:
                    data = json.loads(payload.decode("utf-8"))
                    now_us = time.monotonic_ns() // 1000
                    rtt_ms = (now_us - data["t_send_us"]) / 1000.0
                    data["rtt_ms"] = round(rtt_ms, 2)
                    pong_results.append(data)
                    print(
                        f"[pong] rtt={rtt_ms:.2f}ms decode={data['decode_ms']:.2f}ms "
                        f"fps={data['rx_fps']:.1f} video={data['rx_video_mbps']:.2f}Mbps "
                        f"audio={data['rx_audio_kbps']:.1f}kbps audio_ok={data['audio_active']}"
                    )
        except Exception:
            pass

    t_reader = threading.Thread(target=reader, daemon=True)
    t_reader.start()

    hello = json.dumps({
        "device": "LanCam Synthetic Test",
        "video_codec": "h264",
        "width": 1920,
        "height": 1080,
        "fps": args.fps,
        "video_bitrate_kbps": 10000,
        "audio_enabled": True,
        "audio_codec": "aac",
        "audio_sample_rate": 48000,
        "audio_channels": 1,
        "audio_bitrate_kbps": 192,
    }).encode("utf-8")
    sock.sendall(pack_packet(PKT_HELLO, 0, 0, 0, hello))

    # Start synthetic H.264 1080p60 generator
    v_proc = subprocess.Popen(
        [
            "ffmpeg", "-hide_banner", "-loglevel", "error", "-re",
            "-f", "lavfi", "-i", f"testsrc2=size=1920x1080:rate={args.fps}:duration={args.seconds}",
            "-c:v", "libx264", "-preset", "ultrafast", "-tune", "zerolatency",
            "-b:v", "8M", "-g", str(args.fps), "-bf", "0",
            "-f", "h264", "pipe:1",
        ],
        stdout=subprocess.PIPE,
    )

    # Start synthetic 192 kbps AAC-LC 48 kHz mono tone generator
    a_proc = subprocess.Popen(
        [
            "ffmpeg", "-hide_banner", "-loglevel", "error", "-re",
            "-f", "lavfi", "-i", f"sine=frequency=440:sample_rate=48000:duration={args.seconds}",
            "-c:a", "aac", "-b:a", "192k", "-ac", "1", "-ar", "48000",
            "-f", "adts", "pipe:1",
        ],
        stdout=subprocess.PIPE,
    )

    t0 = time.monotonic()

    def send_audio():
        seq = 0
        for frame in iter_adts_frames(a_proc.stdout):
            if stop.is_set():
                break
            ts = int((time.monotonic() - t0) * 1000)
            with send_lock:
                sock.sendall(pack_packet(PKT_AUDIO, 0x00, seq, ts, frame))
            seq += 1

    def send_pings():
        seq = 0
        while not stop.is_set():
            time.sleep(0.5)
            now_us = time.monotonic_ns() // 1000
            ts = int((time.monotonic() - t0) * 1000)
            try:
                with send_lock:
                    sock.sendall(pack_packet(PKT_PING, 0, seq, ts, struct.pack(">Q", now_us)))
            except OSError:
                break
            seq += 1

    ta = threading.Thread(target=send_audio, daemon=True)
    tp = threading.Thread(target=send_pings, daemon=True)
    ta.start()
    tp.start()

    v_seq = 0
    for au in iter_annexb_access_units(v_proc.stdout):
        ts = int((time.monotonic() - t0) * 1000)
        with send_lock:
            sock.sendall(pack_packet(PKT_VIDEO, 0x00, v_seq, ts, au))
        v_seq += 1

    time.sleep(0.3)
    stop.set()
    v_proc.wait()
    a_proc.wait()
    sock.close()

    if not pong_results or pong_results[-1]["total_video_frames"] < 30 or not pong_results[-1]["audio_active"]:
        print("FAIL: insufficient frames or audio inactive", file=sys.stderr)
        sys.exit(1)

    last = pong_results[-1]
    print(
        f"PASS: video_frames={last['total_video_frames']} audio_frames={last['total_audio_frames']} "
        f"decode_ms={last['decode_ms']} rtt_ms={last['rtt_ms']} devices={last['v4l2_devices']}"
    )


if __name__ == "__main__":
    main()
