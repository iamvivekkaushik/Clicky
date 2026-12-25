<h1 align="center">
  <img src="assets/logo.png" alt="Clicky logo" width="200">
  <br>
  Clicky
</h1>

<p align="center">
  <strong>You click and the TV obeys.</strong>
</p>

<p align="center">
  <a href="https://github.com/iamvivekkaushik/Clicky/stargazers"><img src="https://img.shields.io/github/stars/iamvivekkaushik/Clicky?style=flat-square" alt="GitHub stars"></a>
  <a href="https://github.com/iamvivekkaushik/Clicky/releases/latest"><img src="https://img.shields.io/github/v/release/iamvivekkaushik/Clicky?style=flat-square" alt="Release"></a>
  <img src="https://img.shields.io/badge/macOS-13%2B-black?style=flat-square&logo=apple" alt="macOS 13+">
  <img src="https://img.shields.io/badge/Apple%20silicon%20%2B%20Intel-universal-black?style=flat-square" alt="Universal: Apple silicon and Intel">
</p>

<p align="center">
  A macOS menu bar remote for Samsung <strong>The Frame</strong> and other Samsung TVs,<br>
  <strong>Android TV</strong> and <strong>Google TV</strong>. It works over your local network:<br>
  no cloud, no Samsung account.
</p>

<p align="center">
  <a href="#install">Install</a> &middot;
  <a href="#tabs">Features</a> &middot;
  <a href="#android-tv-and-google-tv">Android TV</a> &middot;
  <a href="#build-and-run">Build from Source</a>
</p>

---

<p align="center">
  <img src="assets/screenshot.png" alt="Clicky controlling The Frame in Art Mode, its remote, and the apps on an Android TV" width="900">
</p>

## Install

**[Download the DMG](https://github.com/iamvivekkaushik/Clicky/releases/latest)**, open it and drag Clicky to Applications.

Clicky isn't notarized, so macOS blocks the first launch. On macOS 15+, allow it under System Settings › Privacy & Security › Open Anyway; on 13–14, Control-click the app › Open.

Clicky checks GitHub for a newer release at launch and once a day. It downloads and installs one only when you click **Update**, then reopens. **Check for Updates…**, in the menu bar icon's right-click menu and the popover's bottom menu, does it right away.

## Tabs

Clicky started as a Samsung port of an LG webOS menu bar remote. LG's picture sliders became Art Mode controls, since that's what The Frame does that other TVs don't.

| Tab | What it does | How it talks to the TV |
|---|---|---|
| **Now Playing** | TV mockup showing what's on screen (an app, an input or Art Mode with the current artwork), Art Mode switch, volume, favorite apps, named HDMI inputs | REST `:8001` app status, UPnP RenderingControl `:9197`, remote WebSocket `:8002` |
| **Remote** | D‑pad, Home/Back/Settings/Exit, media keys, pointer pad, channel ±, keyboard input, Source/Info/Guide. Arrow keys, Return and Delete work while this tab is open | `samsung.remote.control` WebSocket |
| **Apps** | Installed apps and named HDMI inputs; click to open, right‑click to quit, hide or add to favorites. The Now tab has Close for the app on screen | `ed.installedApp.get`, falling back to REST status probes on Tizen 6.5+ |
| **Art Mode** | Art Mode on/off, current artwork, matte style and color, your collection with thumbnails, drag‑and‑drop photo upload, delete, slideshow, art brightness, color tone, motion sensor and auto brightness | `com.samsung.art-app` WebSocket, plus a TLS socket for image transfers |
| **Cast** | AirPlay mirroring shortcut (Chrome's Cast on Android TV); plays a local video, song or photo on the TV | This Mac serves the file over HTTP; DLNA AVTransport on Samsung, or Google Cast's Default Media Receiver on Android TV, pulls it |
| **Activity** | Screen time for today, 7 days or 30 days: per app, per input and Art Mode | Counted locally while the Mac is awake; stored in `~/Library/Application Support/Clicky/activity.json` |

The power button wakes the TV with Wake‑on‑LAN and turns it fully off with a long‑press `KEY_POWER`. A short press on The Frame only toggles Art Mode.

**Several TVs.** The arrows next to the TV name switch between saved TVs or add another, Samsung and Android alike. Each TV keeps its own pairing token, inputs, favorites, hidden apps and app list; Clicky controls one at a time. Screen time is shared across them.

## Build and run

Requires macOS 13+ and Xcode 15 (Swift 5.9).

```bash
scripts/build-app.sh --install
open /Applications/Clicky.app
```

Clicky was called FrameTV; on its first launch it picks up FrameTV's TVs, pairing, settings and screen time. The first launch finds Samsung TVs with SSDP and Android TVs with Bonjour. Pick yours, then choose **Allow** on a Samsung TV, or type the code an Android TV shows. The pairing token and the Android client certificate are stored in the `com.vivekkaushik.clicky.settings` defaults domain.

To turn the TV on from the Mac, enable **Settings › General › Network › Expert Settings › Power On with Mobile** on the TV.

## Android TV and Google TV

Clicky speaks the Android TV Remote Service (protocol v2), the one Google's TV remote app uses. Google TV devices and most Android TVs (Sony, TCL, Hisense, Xiaomi, Philips, Chromecast with Google TV) run it, with no developer mode or ADB.

- **Pairing.** Clicky makes a self-signed RSA client certificate once and keeps it with its settings. Connecting on TLS port 6467 makes the TV show a six-character code; a SHA-256 of both certificates' public keys and the code proves the certificate, and the TV then accepts it on port 6466. The first byte of the hash must equal the first byte of the code, so a mistyped code is caught before anything is sent.
- **What works.** Now Playing (the TV pushes the app in front, its power state and volume), the remote keys, text into the open field, opening apps by deep link or `market://launch?id=<package>`, Home for Close, HDMI 1–4 (`KEYCODE_TV_INPUT_HDMI_n`), Cast and Activity. Power off is `KEYCODE_POWER`; power on is `KEYCODE_POWER` while the remote connection survives standby, otherwise Wake-on-LAN to the MAC address from this Mac's ARP cache.
- **Cast.** Files play through Google Cast on port 8009 (TLS, `CastMessage` protobufs with JSON payloads, 4-byte length prefix): Clicky launches the Default Media Receiver (`CC1AD845`), sends `LOAD` with this Mac's file URL and polls `GET_STATUS`. When a video ends Clicky closes the receiver, so the TV goes back to what it showed before. The receiver reports a photo as `PAUSED` with no length and answers `PLAY` with `NOT_SUPPORTED`, so photos show as "Showing on the TV" without a pause button.
- **Screen preview.** Off by default; Settings › ADB debugging › Show what's on the TV turns it on per TV. Clicky has its own ADB client (TCP 5555, RSA key made once, so the TV asks to allow this Mac one time) and runs `exec:screencap -p` every 0.5–5 seconds (3 by default, set under the switch), and right after a key press, while the Now or Remote tab is open in the popover. The frame replaces the mockup on Now and sits above the D-pad on Remote. It needs Developer options › USB debugging on the TV. Apps with secure windows (Netflix and other protected video) block grabs entirely while in front: `screencap` exits 1 with no output, so Clicky shows the app's tile and picks up again when the app closes.
- **ADB debugging** (Settings, per TV, off by default) makes the Apps tab list exactly the apps on the TV's home screen, with the TV's own names and icons, and allows the screen preview. ADB only knows package names, so Clicky pushes a 4 KB helper to `/data/local/tmp` and runs it with `app_process`; it asks the TV's package manager for `LEANBACK_LAUNCHER` activities and prints package, name and a base64 PNG icon per line. The helper's source is `scripts/android-helper/ClickyApps.java`; `scripts/build-android-helper.sh` compiles it with the Android SDK and embeds the dex in `Sources/Clicky/Net/AndroidHelper.swift`, so ordinary builds don't need the SDK.
- **What doesn't.** Art Mode is The Frame's own service, so that tab is hidden. The protocol has no pointer, so the cursor pad is too. The volume slider presses volume keys until the level matches, since the TV reports its volume but takes no level. Without ADB, Android TVs don't list their apps: the Apps tab shows popular apps and adds any others once they're on screen.

Notes from testing on a Xiaomi Mi TV (MiTV-AXSO2, remote service 7.00):
- A certificate the TV doesn't know fails the TLS handshake (`errSSLPeerBadCert`, -9825), which Clicky reads as "not paired".
- The TV pings every 5 seconds and drops clients that don't answer; Clicky treats 20 seconds of silence as a lost connection.
- The app in front arrives as `RemoteImeKeyInject.app_info.app_package` about a second after it changes, including the launcher (`com.google.android.tvlauncher`) after Home.
- Over ADB the TV lists 15 home-screen apps in about 2 seconds, matching its own Apps row, including ones whose names can't be guessed from the package (`com.mitv.dream` is "Mi Wallpaper", `com.xiaomi.mitv.smartshare` is "Miracast").
- A screen grab is a 1920×1080 PNG of about 180 KB and takes 1.5–1.7 s over Wi-Fi. Clicky's ADB public key encoding matches `adb keygen` byte for byte.
- Turning it off with the remote is a full shutdown, not standby (`sys.boot.reason` is `shutdown,userrequested` and uptime restarts). Its only network link is Wi-Fi and it has no network standby setting, so nothing over the network turns it on; Wake-on-LAN goes unanswered and the TV's address stops answering ARP.

## Sharing

```bash
scripts/package.sh
```

This writes `dist/Clicky-<version>.dmg`: a universal (Apple silicon + Intel) app, an Applications shortcut and `Read Me First.txt` with setup steps. The app is ad-hoc signed, not notarized, since that needs an Apple Developer ID. Gatekeeper therefore blocks the first launch: on macOS 15+ people allow it under System Settings › Privacy & Security › Open Anyway, on 13–14 with Control-click › Open. With a Developer ID certificate, sign with it and the hardened runtime instead of `-`, then notarize with `xcrun notarytool` and staple the DMG.

Bump `CFBundleShortVersionString` in `Resources/Info.plist` before sharing a new build.

To publish a release, commit the bump and push a matching tag. `.github/workflows/release.yml` builds the DMG and attaches it to a GitHub release:

```bash
git tag v1.1
git push origin master v1.1
```

## Probe mode

The same binary has a command-line mode for checking the protocols against a real TV:

```bash
swift build
.build/debug/Clicky --probe discover
.build/debug/Clicky --probe use 192.168.0.205
.build/debug/Clicky --probe use 192.168.0.226 android
.build/debug/Clicky --probe tvs
.build/debug/Clicky --probe add 192.168.0.206
.build/debug/Clicky --probe switch 1
.build/debug/Clicky --probe forget
.build/debug/Clicky --probe pair
.build/debug/Clicky --probe status
.build/debug/Clicky --probe wake
.build/debug/Clicky --probe launch AprZAARz4r.Jellyfin
.build/debug/Clicky --probe close AprZAARz4r.Jellyfin
.build/debug/Clicky --probe art-raw get_artmode_settings
.build/debug/Clicky --probe upload-test
.build/debug/Clicky --probe snapshot ./snapshots
.build/debug/Clicky --probe key 3
.build/debug/Clicky --probe cast ~/Movies/clip.mp4 20
.build/debug/Clicky --probe screen ./screen.png
```

`upload-test` uploads a generated image to My Photos, reads it back and deletes it. `snapshot` renders every tab to PNG with live data. `pair` on an Android TV asks for the code the TV shows; `key` presses one Android KeyEvent code; `cast <file> [seconds]` plays a file the way the Cast tab does and prints its progress; `screen [file.png]` grabs an Android TV's screen over ADB. Set `CLICKY_DEBUG=1` to print raw WebSocket and Android TV traffic, and `CLICKY_SETTINGS=<domain>` to use another defaults domain so probes don't touch the app's saved TVs.

## What Samsung doesn't expose locally

- **Current input.** The TV doesn't report the active source, so Clicky shows the input you last picked in the app until an app becomes visible.
- **Choosing an HDMI port.** `KEY_HDMI1`…`KEY_HDMI4` are ignored on Tizen 6.5. Plain `KEY_HDMI` switches to the last-used HDMI input, so every input button lands there. Fine with one HDMI device; with more, use the TV's Source menu.
- **Picture settings** (backlight, contrast and so on for TV mode). Only Art Mode display settings are available locally. SmartThings can switch picture modes, but its personal tokens now expire after 24 hours.
- **Volume** works through UPnP only on the TV speakers. With a soundbar on ARC, the ± buttons fall back to remote keys.

## Code map

```
Sources/Clicky/
  Net/        REST + SSDP + Wake-on-LAN, WebSocket channels, Art API + image transfer, UPnP, DLNA file server,
              Android TV remote (TLS + protobuf, pairing, client certificate, Bonjour discovery), Google Cast, ADB screen capture
  Model/      TVController (polling, state, actions), preferences, activity store, cast session, catalogs
  Views/      Menu bar popover and one view per tab
  Probe.swift Command-line diagnostics
```

Notes from testing on a 2022 Frame (QA50LS03B, Tizen 6.5, Art API 4.3.4.0):
- Art replies carry our `request_id` and are named after the request (`get_current_artwork`, not `current_artwork`). Transfer replies hold `conn_info` directly, with no `ready_to_use` event, and the image socket is TLS.
- The TV serves one image socket at a time; a second transfer while one is open fails with error `-1`. Transfers are queued.
- `get_content_list` lists a piece once per category: `MY-C0002` My Photos, `MY-C0004` Favorites, `MY-C0008` recently shown. User photos (`MY_F…`) appear in several categories, so lists are de-duplicated.
- A newly uploaded image has no thumbnail for a few seconds; the app shows a local preview instead.
- `ed.installedApp.get` and `ed.apps.icon` get no reply, and no REST or DIAL endpoint lists apps. Apps are found by probing about 220 known store ids over REST (`AppCatalog` plus community lists in `KnownApps.swift`), 8 at a time, and the list is cached. An app whose id isn't in those lists can't be found; add its id to `KnownApps.swift`. System apps answer 401 and are skipped. Apps open over REST; `ed.apps.launch` on the remote channel goes unanswered when the TV-side host is missing, and is only a fallback. `sdb shell 0 applist` would list everything, but only from the Developer Mode host IP.

## App icons

TVs that list their apps can supply icons themselves. When they don't, Clicky looks up the same app on Apple's public App Store API (`itunes.apple.com/lookup`) by a hard-coded App Store id. For apps outside the catalog it searches by name and accepts only an exact title match. Icons are cached in `~/Library/Caches/com.vivekkaushik.clicky/Images/`, so each one is fetched once. Only App Store ids or app names are sent. Apps with no iOS version (Samsung TV Plus, the Samsung browser) keep a branded tile.
- Power-on depends on how deeply the TV sleeps. For about 20 s after power-off it stays in network standby: REST reports `PowerState: standby` and the remote channel accepts connections, but Wake-on-LAN is ignored; a short `KEY_POWER` wakes it in about half a second. It then leaves the network, and for a few more seconds magic packets are lost. After that, Wake-on-LAN (broadcast or unicast) wakes it in about 2 seconds. The power button keeps sending whichever signal fits until REST reports `on`.
- After a power cut the art channel can be up with no TV-side host (`isHost: true` client) on it, and requests go unanswered. Clicky checks for the host and retries instead of waiting.
- App status over REST can time out while the TV is busy. Only a 404 means "not installed"; timeouts keep the cached entry.
