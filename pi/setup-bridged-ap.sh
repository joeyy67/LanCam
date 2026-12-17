#!/usr/bin/env bash
# Configure a persistent, ultra-low-latency bridged 5 GHz 802.11ac Access Point
# on Raspberry Pi OS (Bookworm/Trixie with NetworkManager + hostapd).
#
# Usage:
#   sudo ./setup-bridged-ap.sh [--ssid LanCam-5G] [--passphrase <8-63 chars>] [--channel 36] [--country US]
set -euo pipefail

SSID="LanCam-5G"
PASSPHRASE=""
CHANNEL="36"
COUNTRY="US"
ETH_IF="eth0"
WLAN_IF="wlan0"
BRIDGE_IF="br0"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --ssid) SSID="$2"; shift 2 ;;
        --passphrase) PASSPHRASE="$2"; shift 2 ;;
        --channel) CHANNEL="$2"; shift 2 ;;
        --country) COUNTRY="$2"; shift 2 ;;
        --eth) ETH_IF="$2"; shift 2 ;;
        --wlan) WLAN_IF="$2"; shift 2 ;;
        -h|--help)
            echo "Usage: sudo $0 [--ssid NAME] [--passphrase PASS] [--channel 36|149] [--country US]"
            exit 0
            ;;
        *) echo "Unknown arg: $1" >&2; exit 1 ;;
    esac
done

if [[ $EUID -ne 0 ]]; then
    echo "Please run as root (sudo)." >&2
    exit 1
fi

# Determine VHT80 center channel for common non-DFS 5 GHz channels
case "$CHANNEL" in
    36|40|44|48)      VHT_SEG0=42 ;;
    149|153|157|161)  VHT_SEG0=155 ;;
    *)
        echo "Channel $CHANNEL is not in standard non-DFS 80 MHz groups (36-48 or 149-161). Using 20 MHz fallback."
        VHT_SEG0=0
        ;;
esac

# Generate a clean, easy-to-type WPA2 passphrase if not provided (or reuse existing)
if [[ -z "$PASSPHRASE" ]]; then
    if [[ -f /etc/hostapd/hostapd.conf ]] && grep -q '^wpa_passphrase=' /etc/hostapd/hostapd.conf; then
        PASSPHRASE=$(grep '^wpa_passphrase=' /etc/hostapd/hostapd.conf | head -n1 | cut -d= -f2-)
        echo "[ap] Reusing existing passphrase from /etc/hostapd/hostapd.conf"
    else
        PASSPHRASE=$(tr -dc 'A-HJ-NP-Za-km-z2-9' </dev/urandom | head -c 14 || true)
    fi
fi

if [[ ${#PASSPHRASE} -lt 8 || ${#PASSPHRASE} -gt 63 ]]; then
    echo "Passphrase must be 8..63 characters." >&2
    exit 1
fi

echo "[ap] Ensuring hostapd and qrencode are installed..."
if ! command -v hostapd >/dev/null 2>&1 || ! command -v qrencode >/dev/null 2>&1; then
    apt-get -o DPkg::Lock::Timeout=120 update -qq
    apt-get -o DPkg::Lock::Timeout=120 install -y -qq hostapd qrencode
fi

# 1. Persist regulatory domain in kernel cmdline (if present)
CMDLINE=""
for f in /boot/firmware/cmdline.txt /boot/cmdline.txt; do
    if [[ -f "$f" ]]; then CMDLINE="$f"; break; fi
done
if [[ -n "$CMDLINE" ]] && ! grep -q "cfg80211.ieee80211_regdom=" "$CMDLINE"; then
    echo "[ap] Adding cfg80211.ieee80211_regdom=${COUNTRY} to ${CMDLINE}"
    sed -i "s/\$/ cfg80211.ieee80211_regdom=${COUNTRY}/" "$CMDLINE"
fi

# 2. Unblock Wi-Fi and set country immediately
/usr/sbin/rfkill unblock wifi || true
/usr/sbin/iw reg set "$COUNTRY" || true

# 3. Tell NetworkManager to leave wlan0 unmanaged so hostapd owns it exclusively
echo "[ap] Marking ${WLAN_IF} unmanaged in NetworkManager..."
mkdir -p /etc/NetworkManager/conf.d
cat >/etc/NetworkManager/conf.d/10-unmanaged-wlan0.conf <<EOF
[keyfile]
unmanaged-devices=interface-name:${WLAN_IF}
EOF
nmcli general reload conf || systemctl reload NetworkManager || true

# 4. Read current Ethernet connection properties (MAC, DNS, ignore-auto-dns) so we preserve them on br0
ETH_MAC=$(cat "/sys/class/net/${ETH_IF}/address")
ACTIVE_ETH_CON=$(nmcli -t -f NAME,DEVICE con show --active | awk -F: -v d="$ETH_IF" '$2 == d {print $1; exit}')
DNS_SERVERS=""
IGNORE_AUTO_DNS="no"
if [[ -n "$ACTIVE_ETH_CON" && "$ACTIVE_ETH_CON" != "${BRIDGE_IF}-eth0" ]]; then
    DNS_SERVERS=$(nmcli -g ipv4.dns con show "$ACTIVE_ETH_CON" 2>/dev/null || true)
    IGNORE_AUTO_DNS=$(nmcli -g ipv4.ignore-auto-dns con show "$ACTIVE_ETH_CON" 2>/dev/null || echo "no")
fi
echo "[ap] Preserving ${ETH_IF} MAC=${ETH_MAC} DNS='${DNS_SERVERS}' ignore-auto-dns=${IGNORE_AUTO_DNS}"

# 5. Create or update br0 + br0-eth0 in NetworkManager
if ! nmcli -t -f NAME con show | grep -qx "$BRIDGE_IF"; then
    nmcli con add type bridge ifname "$BRIDGE_IF" con-name "$BRIDGE_IF" \
        bridge.stp no \
        ethernet.cloned-mac-address "$ETH_MAC" \
        connection.autoconnect yes \
        connection.autoconnect-priority 100
else
    nmcli con mod "$BRIDGE_IF" \
        bridge.stp no \
        ethernet.cloned-mac-address "$ETH_MAC" \
        connection.autoconnect yes \
        connection.autoconnect-priority 100
fi

if [[ -n "$DNS_SERVERS" ]]; then
    nmcli con mod "$BRIDGE_IF" ipv4.dns "$DNS_SERVERS" ipv4.ignore-auto-dns "$IGNORE_AUTO_DNS"
fi

if ! nmcli -t -f NAME con show | grep -qx "${BRIDGE_IF}-eth0"; then
    nmcli con add type bridge-slave ifname "$ETH_IF" master "$BRIDGE_IF" con-name "${BRIDGE_IF}-eth0" \
        connection.autoconnect yes
fi

# Disable autoconnect on old standalone eth0 connection so br0 always wins at boot
if [[ -n "$ACTIVE_ETH_CON" && "$ACTIVE_ETH_CON" != "${BRIDGE_IF}-eth0" ]]; then
    nmcli con mod "$ACTIVE_ETH_CON" connection.autoconnect no || true
fi

# 6. Write /etc/hostapd/hostapd.conf
echo "[ap] Writing /etc/hostapd/hostapd.conf (SSID=${SSID}, 5GHz ch=${CHANNEL}, VHT80=${VHT_SEG0})..."
cat >/etc/hostapd/hostapd.conf <<EOF
interface=${WLAN_IF}
bridge=${BRIDGE_IF}
driver=nl80211

country_code=${COUNTRY}
ieee80211d=1
hw_mode=a
channel=${CHANNEL}

# 802.11n + 802.11ac (5 GHz high-throughput)
ieee80211n=1
ht_capab=[HT40+][SHORT-GI-20][SHORT-GI-40]
ieee80211ac=1
vht_capab=[SHORT-GI-80]
EOF

if [[ "$VHT_SEG0" -gt 0 ]]; then
cat >>/etc/hostapd/hostapd.conf <<EOF
vht_oper_chwidth=1
vht_oper_centr_freq_seg0_idx=${VHT_SEG0}
EOF
else
cat >>/etc/hostapd/hostapd.conf <<EOF
vht_oper_chwidth=0
EOF
fi

cat >>/etc/hostapd/hostapd.conf <<EOF

# WMM QoS (prioritizes low-latency DSCP EF video/voice packets)
wmm_enabled=1

# Security: WPA2-PSK (AES/CCMP)
ssid=${SSID}
auth_algs=1
wpa=2
wpa_passphrase=${PASSPHRASE}
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
ignore_broadcast_ssid=0
EOF
chmod 600 /etc/hostapd/hostapd.conf

# Point Debian /etc/default/hostapd to our config
if [[ -f /etc/default/hostapd ]]; then
    sed -i 's|^#*DAEMON_CONF=.*|DAEMON_CONF="/etc/hostapd/hostapd.conf"|' /etc/default/hostapd
fi

# 7. Systemd override so hostapd waits for br0, unblocks wifi, disables power_save, and auto-restarts
mkdir -p /etc/systemd/system/hostapd.service.d
cat >/etc/systemd/system/hostapd.service.d/override.conf <<EOF
[Unit]
After=network-online.target NetworkManager.service
Wants=network-online.target

[Service]
ExecStartPre=/usr/sbin/rfkill unblock wifi
ExecStartPre=/usr/sbin/iw reg set ${COUNTRY}
ExecStartPre=/bin/sh -c 'for i in \$(seq 1 20); do ip link show ${BRIDGE_IF} >/dev/null 2>&1 && exit 0; sleep 0.5; done; exit 0'
ExecStartPost=/bin/sh -c 'sleep 1; /usr/sbin/iw dev ${WLAN_IF} set power_save off || true'
Restart=on-failure
RestartSec=3
EOF

systemctl daemon-reload
systemctl unmask hostapd || true
systemctl enable hostapd

# 8. Switch eth0 -> br0 cleanly (SSH-safe detached transition if running over SSH)
if ! ip link show "$BRIDGE_IF" >/dev/null 2>&1 || [[ "$(nmcli -t -f DEVICE,CONNECTION dev status | awk -F: -v d="$ETH_IF" '$1==d{print $2}')" != "${BRIDGE_IF}-eth0" ]]; then
    echo "[ap] Activating bridge ${BRIDGE_IF} (brief 1-2s network transition)..."
    SWITCH_CMD="set -e; "
    if [[ -n "$ACTIVE_ETH_CON" && "$ACTIVE_ETH_CON" != "${BRIDGE_IF}-eth0" ]]; then
        SWITCH_CMD+="nmcli con down '${ACTIVE_ETH_CON}' || true; "
    fi
    SWITCH_CMD+="nmcli con up '${BRIDGE_IF}'; nmcli con up '${BRIDGE_IF}-eth0'; sleep 1; systemctl restart hostapd"
    nohup bash -c "$SWITCH_CMD" >/tmp/lancam-bridge-switch.log 2>&1 </dev/null &
    sleep 4
fi

echo "[ap] Starting hostapd..."
systemctl is-active --quiet hostapd || systemctl restart hostapd
sleep 2

echo "=== AP STATUS ==="
systemctl is-active hostapd
/usr/sbin/iw dev "$WLAN_IF" info || true
ip -br link show master "$BRIDGE_IF" || true
ip -br addr show "$BRIDGE_IF" || true
echo "SSID=${SSID}"
echo "PASSPHRASE=${PASSPHRASE}"
echo "=== WI-FI QR CODE (scan with iPhone Camera app) ==="
qrencode -t ANSIUTF8 "WIFI:T:WPA;S:${SSID};P:${PASSPHRASE};;"
