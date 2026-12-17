#!/usr/bin/env bash
# Creates (or removes) the LanCam PipeWire/PulseAudio virtual microphone:
#   - lancam_mic        (null sink; lancam_mic.monitor is usable by OBS)
#   - lancam_mic_source (remapped real source "LanCam Microphone"; visible in Discord/Zoom/browsers)
set -euo pipefail

unload_modules() {
    local ids
    ids=$(pactl list short modules 2>/dev/null | awk -F'\t' '
        $2 == "module-null-sink"    && $3 ~ /(^| )sink_name=lancam_mic( |$)/          { print $1 }
        $2 == "module-remap-source" && $3 ~ /(^| )source_name=lancam_mic_source( |$)/ { print $1 }
    ')
    if [[ -n "$ids" ]]; then
        for id in $ids; do
            pactl unload-module "$id" 2>/dev/null || true
        done
    fi
}

case "${1:-up}" in
    up)
        # Wait briefly for PipeWire/PulseAudio socket on login
        for _ in $(seq 1 20); do
            pactl info >/dev/null 2>&1 && break
            sleep 0.5
        done

        if ! pactl list short sinks 2>/dev/null | awk '{print $2}' | grep -qx "lancam_mic"; then
            pactl load-module module-null-sink \
                sink_name=lancam_mic \
                sink_properties=device.description=LanCam_Audio_Sink \
                format=s16le rate=48000 channels=2 channel_map=front-left,front-right >/dev/null
        fi

        if ! pactl list short sources 2>/dev/null | awk '{print $2}' | grep -qx "lancam_mic_source"; then
            pactl load-module module-remap-source \
                master=lancam_mic.monitor \
                source_name=lancam_mic_source \
                source_properties=device.description=LanCam_Microphone \
                format=s16le rate=48000 channels=2 channel_map=front-left,front-right >/dev/null
        fi
        echo "[lancam-audio] Ready: sink=lancam_mic, mic=lancam_mic_source (LanCam_Microphone)"
        ;;
    down)
        unload_modules
        echo "[lancam-audio] Unloaded LanCam audio modules"
        ;;
    *)
        echo "Usage: $0 {up|down}" >&2
        exit 1
        ;;
esac
