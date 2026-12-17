# Installing LanCam on iPhone (Free Apple ID + 7-Day Auto-Refresh)

You do **not** need a Mac or a $99/yr Apple Developer account. GitHub Actions compiles `LanCam.ipa` for free on macOS runners, and **SideStore** signs and automatically refreshes it directly on your iPhone over Wi-Fi every few days so it never expires.

---

## Part 1: One-Time Installation from Linux (CachyOS / Arch)

### 1. Install `iloader` and start `usbmuxd`
On **CachyOS / Arch Linux**:
```bash
sudo pacman -S --needed iloader usbmuxd libimobiledevice
sudo systemctl enable --now usbmuxd
```
*(On other Linux distros, download the latest `iloader` AppImage/deb from [github.com/nab138/iloader/releases](https://github.com/nab138/iloader/releases).)*

### 2. Enable Developer Mode on Your iPhone (if not already enabled)
1. Plug your iPhone into your PC via USB and tap **Trust This Computer**.
2. Open **iPhone Settings → Privacy & Security → Developer Mode** and toggle it **On** (your iPhone will reboot once).

### 3. Install SideStore & Pairing File via `iloader`
1. Launch **`iloader`** from your application menu or terminal (`iloader`).
2. Sign in with your **free Apple ID** (use a burner Apple ID if you prefer; Apple only uses it to issue a 7-day personal signing certificate).
3. Click **Install SideStore** — `iloader` installs SideStore and automatically copies your device's pairing file onto the iPhone!
4. On your iPhone, go to **Settings → General → VPN & Device Management**, tap your Apple ID, and tap **Trust**.

### 4. Finish SideStore Setup on Your iPhone
1. Install the free **StosVPN** (or **WireGuard** with the SideStore loopback config, following SideStore's on-screen prompt) from the App Store — this is a **local loopback-only VPN** that routes zero traffic off your phone; it only lets SideStore talk to iOS's local `installd` daemon without a computer.
2. Turn the local loopback VPN **On**, open **SideStore**, sign in with the same Apple ID, and tap **Refresh** on SideStore once so it signs itself with its own pairing file.

### 5. Install `LanCam.ipa`
1. On your iPhone (in Safari), open this GitHub repository's **Releases** page (or transfer `LanCam.ipa` from your PC) and download **`LanCam.ipa`**.
2. Open **SideStore → My Apps → `+`** (top-left) and select **`LanCam.ipa`**.
3. SideStore signs and installs **LanCam** right onto your Home Screen!

---

## Part 2: Automatic 7-Day Refresh (Set & Forget)

Free Apple ID certificates last **7 days**. To make your iPhone refresh SideStore + LanCam **automatically without you ever remembering**:

1. Open the built-in Apple **Shortcuts** app on your iPhone.
2. Go to the **Automation** tab → tap **`+`** → choose **Time of Day** (e.g., `3:00 AM` Daily) **or** **Charger → Is Connected**.
3. Set it to **Run Immediately** (disable "Notify When Run").
4. Add these 3 actions to the automation:
   - **Connect VPN** (select **StosVPN** / SideStore loopback VPN)
   - **Wait** `2 seconds`
   - **SideStore → Refresh All Apps**
   - *(Optional)* **Disconnect VPN**
5. Done! Whenever your iPhone is on Wi-Fi (including your Raspberry Pi `LanCam-5G` AP!), SideStore automatically refreshes both itself and LanCam in the background well before the 7-day timer ever runs out.

> **Tip:** Free Apple IDs allow up to **3 active sideloaded apps** (SideStore counts as 1, LanCam counts as 1, leaving 1 slot free) and up to 10 App IDs per rolling week. LanCam uses only **1 App ID** (no extensions or restricted entitlements).
