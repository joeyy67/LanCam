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

### 2. Install SideStore & Pairing File via `iloader`
1. Plug your iPhone into your PC via USB, unlock it, and tap **Trust This Computer**.
2. Launch **`iloader`** from your application menu or terminal (`iloader`).
3. Sign in with your **free Apple ID** (use a burner Apple ID if you prefer; Apple only uses it to issue a 7-day personal signing certificate).
4. Select your iPhone and choose **SideStore (Stable)** — `iloader` installs SideStore onto your Home Screen and automatically places your device's pairing file on the iPhone.

> **Why not enable Developer Mode first?** On modern iOS, Apple hides the **Developer Mode** switch until at least one development/sideloaded app (like SideStore) has been installed via USB.

### 3. Enable Developer Mode & Trust Your Developer Certificate
1. **Enable Developer Mode:** Open iPhone **Settings → Privacy & Security → Developer Mode** (near the bottom), toggle it **On**, and tap **Restart**. After your iPhone reboots, unlock it and confirm **Turn On** when prompted.
2. **Trust your Apple ID certificate:** Open iPhone **Settings → General → VPN & Device Management** → under **Developer App**, tap your Apple ID email → tap **Trust "Apple Development: ..."** → tap **Trust** again to confirm.

### 4. Set Up the Local Loopback VPN (Official WireGuard + EMProxy)
SideStore needs a **local loopback-only VPN** so it can talk to iOS's local app installer over Wi-Fi without a computer (zero internet traffic leaves your phone through this tunnel).

> **Note (December 2026):** Both **StosVPN** and **LocalDevVPN** have been removed from the Apple App Store. SideStore's official replacement is the **WireGuard** app paired with SideStore's built-in **EMProxy (WireGuard) Server**. *(If you previously downloaded `LocalDevVPN` before it was removed, you can still redownload it from App Store → your Profile icon → Apps → Not on this iPhone and use it instead — be sure to disable **Offload Unused Apps** in iOS Settings.)*

1. Install the official free **[WireGuard](https://apps.apple.com/app/wireguard/id1441195209)** app from the Apple App Store.
2. Open **SideStore** on your iPhone.
3. Go to **Settings → User Customizations → Export WireGuard Config** and save the `.conf` file to the **Files** app.
4. Open the **WireGuard** app → tap **`+`** (top right) → **Create from file or archive** → pick the `.conf` file you just exported → tap **Allow** when iOS asks to add VPN configurations.
5. Switch back to **SideStore → Settings → User Customizations** and turn **EMProxy (WireGuard) Server** **ON**.
6. **Force-close SideStore** (swipe it away in the iOS app switcher) and reopen it.
7. Go to **SideStore → Settings → Developer Options → Start EMProxy**.
8. Make sure your iPhone is connected to **Wi-Fi** (local WireGuard loopback does not work over cellular data), open **WireGuard**, and toggle the SideStore tunnel **ON**.
9. Return to **SideStore**, sign in with the **same Apple ID** you used in `iloader`, go to **My Apps**, and tap the **7 Days** button next to **SideStore** to refresh it once.

### 5. Install `LanCam.ipa`
1. On your iPhone (in Safari), open this GitHub repository's **Releases** page (or transfer `LanCam.ipa` from your PC) and download **`LanCam.ipa`**.
2. Make sure **Wi-Fi** is connected, **WireGuard** is **ON**, and **EMProxy** is started in SideStore.
3. Open **SideStore → My Apps → `+`** (top-left) and select **`LanCam.ipa`**.
4. SideStore signs and installs **LanCam** right onto your Home Screen!

---

## Part 2: Automatic 7-Day Refresh (Set & Forget)

Free Apple ID certificates last **7 days**. To make your iPhone refresh SideStore + LanCam **automatically over Wi-Fi** without you ever remembering:

1. Open the built-in Apple **Shortcuts** app on your iPhone.
2. Go to the **Automation** tab → tap **`+`** → choose **Time of Day** (e.g., `3:00 AM` Daily) **or** **Charger → Is Connected**.
3. Set it to **Run Immediately** (disable "Notify When Run").
4. Tap **New Blank Automation** and add these actions in order:
   - **Set VPN** → **Connect** your **SideStore (WireGuard)** VPN *(or `LocalDevVPN` if you have it)*
   - **Wait** `3 seconds`
   - **SideStore → Refresh All Apps**
   - **Wait** `30 seconds`
   - **Set VPN** → **Disconnect** your **SideStore (WireGuard)** VPN
5. Done! Whenever your iPhone is on Wi-Fi (including your Raspberry Pi `LanCam-5G` AP!), SideStore automatically refreshes both itself and LanCam in the background well before the 7-day timer ever runs out.

> **Tips:**
> - Free Apple IDs allow up to **3 active sideloaded apps** (SideStore counts as 1, LanCam counts as 1, leaving 1 slot free) and up to 10 App IDs per rolling week. LanCam uses only **1 App ID** (no extensions or restricted entitlements).
> - Turn **Off** *Settings → App Store → Offload Unused Apps* so iOS never offloads your sideloaded apps or VPN utility.
> - If a refresh ever fails after 7 days (for example, if your phone was off Wi-Fi for a whole week), just plug your iPhone into your PC and reinstall SideStore via `iloader` (your LanCam settings are preserved as long as you don't delete the app).

---

## Troubleshooting

### Sign-in fails with `ADI native error (-45063)` or `HTTP 503`
Apple server changes in late 2026 broke SideStore's default On-Device Anisette. Fix it in SideStore:

1. **Settings → User Customizations → On-Device Anisette:** turn **OFF**, then force-close and reopen SideStore.
2. **Settings → Anisette Servers:** select **`https://mac-ani.jkcoxson.com`** (*JKcoxson Mac Server*) and turn **Enable Auto Rotation** **OFF**.
3. **Settings → User Customizations → Anisette Client Configuration** *(Interactive tab)*:
   - Scroll to **Remote Server Sync** → tap **Fetch** → tap **Save as Overrides**.
   - Scroll back to the top, tap **Client Info** (`X-Mme-Client-Info`), and set it to:
     ```text
     <MacBookPro13,3> <Mac OS X;26.6;25F84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>
     ```
   - Scroll down past the text fields and tap **Save Overrides**.
4. Back in **User Customizations**, tap **Reset `adi.pb`** (keep **"Keep header customizations"** checked), force-close and reopen SideStore, run **Developer Options → Start EMProxy**, and sign in again.
