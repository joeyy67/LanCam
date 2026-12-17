#!/usr/bin/env bash
# Build and install lancam-receiver as an auto-starting user systemd service.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

echo "[install] Building lancam-receiver..."
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build -j"$(nproc)"

mkdir -p "$HOME/.local/bin" "$HOME/.config/systemd/user"
install -m 755 build/lancam-receiver "$HOME/.local/bin/lancam-receiver"
install -m 755 scripts/setup-audio.sh "$HOME/.local/bin/lancam-setup-audio"
install -m 644 systemd/lancam-receiver.service "$HOME/.config/systemd/user/lancam-receiver.service"

systemctl --user daemon-reload
systemctl --user enable lancam-receiver.service
systemctl --user restart lancam-receiver.service
sleep 1
systemctl --user status lancam-receiver.service --no-pager || true
echo "[install] Done! Status endpoint: http://127.0.0.1:5943/status"
