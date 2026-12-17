# Installing LanCam on iPhone (Beginner-Friendly Free Apple ID Guide)

You do **not** need a Mac or a $99/yr Apple Developer account. GitHub Actions compiles `LanCam.ipa` for free on macOS runners, and **SideStore** signs and refreshes it on your iPhone over Wi-Fi so it never expires after 7 days.

This guide walks through **every tap and setting in exact order**—including the late-2026 App Store & Apple server workarounds—so you won't hit dead ends.

---

## Before You Start

You need:
- Your **iPhone** and a **USB cable** connected to your Linux PC (only needed once for initial setup)
- A **free Apple ID** (your normal Apple ID or a burner Apple ID; Apple only uses it to issue a 7-day personal signing certificate)
- **Wi-Fi** on your iPhone (SideStore refreshes over Wi-Fi, not cellular data)

---

## Step 1: Install `iloader` on Your Linux PC

On **CachyOS / Arch Linux**:
```bash
sudo pacman -S --needed iloader usbmuxd libimobiledevice
sudo systemctl enable --now usbmuxd
```
*(On Ubuntu/Debian/other distros, download the latest `iloader` AppImage or `.deb` from [github.com/nab138/iloader/releases](https://github.com/nab138/iloader/releases) and make sure `usbmuxd` is running.)*

---

## Step 2: Install SideStore onto Your iPhone via USB

1. Plug your iPhone into your PC with a USB cable, unlock your iPhone, and tap **Trust This Computer** (enter your passcode).
2. Open **`iloader`** on your PC (from your app launcher or by running `iloader` in a terminal).
3. Sign in with your **free Apple ID** (complete 2FA if prompted).
4. Select your iPhone and click **SideStore (Stable)**.
   - *Why Stable?* Skip **Nightly** (experimental/buggy) and **LiveContainer** (only needed if you want to bypass Apple's 3-app limit—SideStore + LanCam only uses 2 of your 3 free slots).
5. Wait for `iloader` to finish. It installs **SideStore** onto your iPhone Home Screen and automatically copies your device's pairing file onto the phone.

> **Don't look for Developer Mode before this step!** Apple completely hides the **Developer Mode** switch in iOS Settings until at least one sideloaded/development app (like SideStore) has been installed via USB.

---

## Step 3: Turn On Developer Mode & Trust Your Apple ID

If you try tapping SideStore right now, iOS will block it. Do these two Settings steps first:

### A. Enable Developer Mode
1. On your iPhone, open **Settings → Privacy & Security**.
2. Scroll all the way to the bottom and tap **Developer Mode**.
3. Toggle **Developer Mode** **ON** and tap **Restart**.
4. After your iPhone reboots, unlock it and tap **Turn On** on the confirmation popup (enter your passcode).

### B. Trust Your Developer Certificate
*(If you skip this, tapping SideStore shows: "Your device management settings do not allow using apps from developer...")*
1. Open **Settings → General → VPN & Device Management**.
2. Under **Developer App**, tap your **Apple ID email**.
3. Tap **Trust "Apple Development: ..."** → tap **Trust** again to confirm.

SideStore will now open normally!

---

## Step 4: Set Up the Local Loopback VPN (WireGuard + EMProxy)

SideStore needs a **local loopback VPN** so it can talk to iOS's built-in app installer over Wi-Fi without being plugged into a PC. Zero internet traffic leaves your phone through this tunnel.

> **Why WireGuard instead of StosVPN or LocalDevVPN?** As of **December 2026**, Apple removed both **StosVPN** and **LocalDevVPN** from the App Store. SideStore's official replacement is the free **WireGuard** app from the App Store paired with SideStore's built-in **EMProxy** server.
> *(If you downloaded `LocalDevVPN` before Apple removed it, you can still redownload it from App Store → Profile icon → Apps → Not on this iPhone and use it instead.)*

1. Open the Apple **App Store** on your iPhone and install the official free **[WireGuard](https://apps.apple.com/app/wireguard/id1441195209)** app (by *WireGuard Development Team*).
2. Open **SideStore** on your iPhone.
3. Tap the **Settings** tab (bottom right) → **User Customizations** → **Export WireGuard Config** → save the `.conf` file to the **Files** app.
4. Open the **WireGuard** app → tap **`+`** (top right) → **Create from file or archive** → select the `.conf` file you just saved → tap **Allow** when iOS asks to add VPN configurations.
5. Switch back to **SideStore → Settings → User Customizations** and turn **EMProxy (WireGuard) Server** **ON**.

---

## Step 5: Configure Anisette Before Signing In (Fixes `-45063` & `HTTP 503`)

Late-2026 Apple server changes broke SideStore's default On-Device Anisette (causing `ADI native error (-45063)` or `HTTP 503` on sign-in). Do this quick setup **before** signing into SideStore:

1. In **SideStore → Settings → User Customizations**, toggle **On-Device Anisette** **OFF**.
2. **Force-close SideStore** (swipe up from the bottom of your screen to open the app switcher, swipe SideStore away) and reopen it.
3. Go to **SideStore → Settings → Anisette Servers**:
   - Select **`https://mac-ani.jkcoxson.com`** (*JKcoxson Mac Server*).
   - Scroll to the bottom of that screen and turn **Enable Auto Rotation** **OFF**.
4. Go to **SideStore → Settings → User Customizations → Anisette Client Configuration** (keep the top tab on **Interactive**):
   - **Scroll down** to the **Remote Server Sync** section → tap **Fetch** → wait a second → tap **Save as Overrides**.
   - **Scroll back up to the top** of the same screen and tap inside the first text box, **Client Info** (`X-Mme-Client-Info`).
   - Replace its text with:
     ```text
     <MacBookPro13,3> <Mac OS X;26.6;25F84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>
     ```
     *(The key part is `Mac OS X;26.6;25F84` instead of `macOS;`.)*
   - Scroll down past the text boxes and tap **Save Overrides** (the checkmark button).
5. Go back one screen to **User Customizations**, tap **Reset `adi.pb`**, and keep **"Keep header customizations"** **checked**.
6. **Force-close SideStore** and reopen it.

---

## Step 6: Start EMProxy, Connect WireGuard, Sign In & Refresh SideStore

1. In **SideStore**, go to **Settings → Developer Options → Start EMProxy**.
2. Make sure your iPhone is connected to **Wi-Fi** (local WireGuard loopback does not work on cellular data).
3. Open the **WireGuard** app and toggle the SideStore tunnel **ON** (you'll see a small `VPN` badge in the iOS status bar).
4. Switch back to **SideStore** and **sign in** with the **same Apple ID** you used in `iloader`.
5. Go to the **My Apps** tab and tap the **7 Days** button next to **SideStore** to refresh it once.
   - If asked about app extensions, choose **Keep App Extensions (Use Main Profile)**.

---

## Step 7: Download & Install `LanCam.ipa`

1. On your iPhone, open **Safari** and go to this repository's **[Releases](https://github.com/joeyy67/LanCam/releases)** page.
2. Under the latest release's **Assets**, tap **`LanCam.ipa`** → tap **Download**.
3. Confirm **Wi-Fi** is connected, **WireGuard** is **ON**, and **EMProxy** is started in SideStore.
4. Open **SideStore → My Apps → `+`** (top left) and select **`LanCam.ipa`** from your **Downloads** folder.
5. Wait ~10–20 seconds while SideStore signs and installs **LanCam** onto your Home Screen!
6. **Turn WireGuard back OFF** in the WireGuard app once LanCam is installed.
   - *Important:* You **only** need WireGuard ON when installing or refreshing apps in SideStore—you should leave it **OFF** during normal use and while streaming video with LanCam.

> **Quick alternative for instant testing:** You can also install `LanCam.ipa` straight from your Linux PC by clicking **Import IPA** in `iloader`—though installing through SideStore above lets you refresh it over Wi-Fi without plugging in a USB cable.

---

## Step 8: Connect & Stream with LanCam

1. Connect your iPhone to your Raspberry Pi 5 GHz Wi-Fi network (e.g., `LanCam-5G`) with **Auto-Join** enabled, or your home Wi-Fi on the same LAN as your Linux PC.
2. Open **LanCam** on your iPhone and allow **Camera**, **Microphone**, and **Local Network** permissions.
3. Your Linux PC (`LanCam (...)`) appears automatically via Bonjour—tap it (or enable Auto-Connect in Settings) and tap **Start Stream**.
4. On your Linux PC:
   - **OBS Studio:** Video Capture Device → `/dev/video10`, Audio → `LanCam_Microphone` (or `LanCam_Audio_Sink` monitor).
   - **Discord / Zoom / Browsers:** Camera → `/dev/video11`, Microphone → `LanCam_Microphone`.

---

## Step 9: Set Up Automatic 7-Day Refresh (Set & Forget)

Free Apple ID signatures expire after **7 days**. To make your iPhone refresh SideStore + LanCam automatically in the background while on Wi-Fi:

1. Open Apple's built-in **Shortcuts** app on your iPhone.
2. Tap the **Automation** tab (bottom) → tap **`+`** (top right).
3. Choose **Time of Day** (e.g., `3:00 AM` Daily) **or** **Charger → Is Connected**.
4. Select **Run Immediately** (turn off *Notify When Run*) → tap **Next** → **New Blank Automation**.
5. Add these actions in order:
   - **Set VPN** → **Connect** → pick your **SideStore (WireGuard)** VPN *(or `LocalDevVPN` if you have it)*
   - **Wait** `3 seconds`
   - **SideStore → Refresh All Apps**
   - **Wait** `30 seconds`
   - **Set VPN** → **Disconnect** → pick your **SideStore (WireGuard)** VPN
6. Tap **Done**.

---

## Good-to-Know Tips

- **Disable Offload Unused Apps:** Go to iPhone **Settings → App Store → Offload Unused Apps** and turn it **OFF** so iOS never auto-removes your sideloaded apps or VPN utility.
- **Free Apple ID limits:** Up to **3 active sideloaded apps** (SideStore = 1, LanCam = 1, leaving 1 slot free) and 10 App IDs per rolling 7 days. LanCam uses only **1 App ID**.
- **If an app ever expires** (for instance, if your phone was off Wi-Fi for a full week): do **not** delete LanCam or SideStore—just plug your iPhone into your PC and reinstall SideStore over itself with `iloader` using the same Apple ID, and all your app settings stay intact.
