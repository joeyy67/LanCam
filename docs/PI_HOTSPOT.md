# Raspberry Pi 4 / 5 Persistent Bridged 5 GHz Access Point

If your room's main Wi-Fi signal is weak or congested, a Raspberry Pi 4 or 5 connected to Ethernet (especially on the same switch as your PC) makes an ideal dedicated **5 GHz 802.11ac (VHT80)** wireless bridge for LanCam.

## Why Bridged Mode (`br0`) Instead of Routed NAT?

- **Same LAN subnet** as your PC and router — your iPhone gets a normal DHCP IP from your router and full internet access.
- **Zero NAT latency or firewall rules** — Ethernet frames pass straight from `wlan0` to `eth0` in the Linux kernel bridge (~0.2 ms to your PC on the same switch).
- **mDNS / Bonjour works automatically** — LanCam finds your PC instantly, and SideStore Wi-Fi refreshes work normally.
- **Preserves existing Pi services** — `setup-bridged-ap.sh` clones `eth0`'s MAC address and copies its DNS settings (so Pi-hole, AdGuardHome, Homebridge, and static DHCP leases stay on the exact same IP).

---

## Automated Setup (Raspberry Pi OS Bookworm / Trixie)

Copy `pi/setup-bridged-ap.sh` to your Pi and run:

```bash
chmod +x setup-bridged-ap.sh
sudo ./setup-bridged-ap.sh --ssid LanCam-5G --channel 36 --country US
```

Optional flags:
- `--ssid <name>` — Wi-Fi network name (default: `LanCam-5G`)
- `--passphrase <8-63 chars>` — WPA2 password (auto-generates a strong random one if omitted, or reuses existing `/etc/hostapd/hostapd.conf`)
- `--channel 36|149` — Non-DFS 5 GHz channel for 80 MHz VHT80 (default: `36`, centered on ch `42`)
- `--country <ISO2>` — Regulatory domain (default: `US`)

### What the Script Configures
1. Adds `cfg80211.ieee80211_regdom=<COUNTRY>` to `/boot/firmware/cmdline.txt` so Wi-Fi is never soft-blocked after reboot.
2. Marks `wlan0` unmanaged in `/etc/NetworkManager/conf.d/10-unmanaged-wlan0.conf` so NetworkManager never conflicts with `hostapd`.
3. Creates a NetworkManager bridge `br0` (`bridge.stp no` for zero startup delay, cloned MAC from `eth0`) with `eth0` as a bridge slave.
4. Writes `/etc/hostapd/hostapd.conf` configured for **5 GHz 802.11ac VHT80**, **WMM QoS** (prioritizes LanCam's DSCP EF packets), and **WPA2-PSK CCMP**.
5. Adds a systemd drop-in for `hostapd` that unblocks Wi-Fi, waits for `br0`, disables Wi-Fi power saving (`iw dev wlan0 set power_save off`) for rock-solid ~1–2 ms ping, and enables `hostapd` on boot.
6. Prints a scannable **Wi-Fi QR code** in the terminal.

---

## Connecting Your iPhone Automatically

Because Apple restricts the `NEHotspotConfiguration` entitlement to paid $99/yr developer accounts, free sideloaded apps cannot force-switch iOS Wi-Fi in code. Instead:

1. Point your iPhone's Camera app at the QR code (or join `LanCam-5G` once in **Settings → Wi-Fi**).
2. Tap the `(i)` next to `LanCam-5G` and verify **Auto-Join** is turned **On**.
3. Since the Pi AP is right in your room with full internet via Ethernet and much stronger signal than distant router Wi-Fi, iOS automatically connects to it whenever you're in your room.

---

## Verification Commands (on the Pi)

```bash
# Confirm 5 GHz 80 MHz AP is broadcasting
/usr/sbin/iw dev wlan0 info

# Confirm both eth0 and wlan0 are bridged in br0
ip -br link show master br0

# Confirm Wi-Fi power save is OFF
/usr/sbin/iw dev wlan0 get power_save

# View connected iPhone signal & link rate (e.g., 433 Mbps)
/usr/sbin/iw dev wlan0 station dump
```
