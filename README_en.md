# dcm-flutter

[中文](./README.md) | English

DMC Digital Signage Player

A cross-platform fullscreen digital signage and media playback solution built with Flutter and Dart. It is designed for multi-zone display layouts: the screen can be divided into multiple independent playback areas, each with customizable size, layout, and content source.

## What's New (v1.2.0+50)

### Screen Capture, RTMP Push, and MJPEG Preview

On Windows and Android the player can capture a selected display (or a rectangular region of it) in real time, encode it as H.264, and push it to a streaming server over RTMP. An MJPEG preview is also available on the HTTP management port for local monitoring and troubleshooting.

- Capture and encoding run natively: Windows uses GDI capture + Media Foundation H.264 encoding; Android uses `MediaProjection` (a single mirrored VirtualDisplay, capped at 960×540) + MediaCodec (AVC), converting Annex-B output to AVCC before the native `RtmpPublisher` pushes it.
- RTMP push: a built-in lightweight RTMP client (AMF0 commands, 4096-byte chunks, metadata and AVC sequence header) that publishes the video track only. After a disconnect it retries every 3 seconds and re-sends the sequence header.
- MJPEG preview: served on the existing HTTP management port with no extra listener. All viewers of one capture share the same encoding parameters (a later connection switches them), while `max_fps` is throttled per client.
- Resilience: recoverable failures (capture start failure, native capture stop, preview stream interruption) are retried automatically with exponential backoff starting at 3 seconds and capped at 48 seconds. On Android, a missing MediaProjection authorization parks the capture without automatic retries until capture is started again (for example by restarting the app) and the system consent is granted; the native side reports `authorization_required` / `restartable_failure` through the `dcm/desktop_capture/status` event channel.
- Startup: capture starts automatically from the `dcm.dat` configuration after the first frame is rendered; configuration changes take effect after an app restart.

Capture settings (`Global Setting.*` in `dcm.dat`):

| Key | Default | Description |
| --- | --- | --- |
| `CaptureEnable` | `0` | Master switch; `0` disables capture |
| `CaptureMonitor` | `0` | Display to capture: `-1` = every output (one capture per screen), `0` = displayId 0 only, `0,1` = displayIds 0 and 1 |
| `CaptureRect` | empty | Capture region as `left,top,width,height` in display coordinates; empty means the whole display |
| `CaptureRtmpEnable` | `1` | RTMP push switch |
| `CaptureRtmpUrl` | `rtmp://127.0.0.1:1935/live/{uniqueName}_0{displayId}` | Push URL template supporting `{uniqueName}` (player unique name) and `{displayId}` (zero-padded to two digits); with multiple captures and no `{displayId}` placeholder, `_0{displayId}` is appended to the stream name |
| `CaptureEncoder` | `x264` | Encoder name; the native pipeline always uses H.264 (other names log a warning and fall back) |
| `CaptureBitrate` | `4000` | Bitrate in kbps |
| `CaptureFps` | `25` | Capture frame rate |
| `CaptureGop` | `50` | GOP length |
| `CaptureWidth` / `CaptureHeight` | `0` | Encoding size; `0` uses the actual capture size |
| `CapturePreviewEnable` | `1` | MJPEG preview switch |
| `CapturePreviewWidth` / `CapturePreviewHeight` | `640` / `360` | Preview size |
| `CapturePreviewQuality` | `70` | Preview JPEG quality (10–95) |
| `CapturePreviewFps` | `15` | Preview frame-rate cap |

Preview routes (same port as the management server, **no authentication** so browsers or players can open them directly):

- `/preview`, `/preview/1`: preview page for the first capture; `/preview/<n>` for the n-th capture.
- `/preview/<n>/stream`: continuous MJPEG stream of the n-th capture; with a single capture, `/preview/stream` equals `/preview/1/stream`.
- Query parameters `width`, `height`, `quality`, and `max_fps` are supported; defaults are 640×360, quality 70, 15fps.

Files involved:

- `lib/backend/services/desktop_capture_service.dart`: config parsing, capture task dispatch, retry and status handling
- `lib/backend/services/mjpeg_preview_server.dart`: `/preview` routing and MJPEG broadcast
- `android/app/src/main/kotlin/com/platform/player/ScreenCapturePlugin.kt`, `RtmpPublisher.kt`: Android capture, encoding, and push
- `windows/runner/screen_capture_plugin.cpp`, `h264_encoder.cpp`, `rtmp_publisher.cpp`: Windows capture, encoding, and push
- `lib/backend/services/http_management_server.dart`: preview route mounting

### CMS Remote Control (Restart App / Reboot Device / Shutdown)

The CMS can control the player over WebSocket with the following commands (previously they were only logged, never acted upon):

| Command | Value | Behavior |
| --- | --- | --- |
| `CMD_RESET_DCM_PLAYER` | 17 | Restart the player application |
| `CMD_RESET_HOST` | 18 | Reboot the device |
| `CMD_SHUTDOWN` | 20 | Shut down the device |

- Restart app: on Android a `dcm/app_control` native channel relaunches the app with a new task; on Windows/Linux/macOS the app exits with code 70 to let the watchdog parent restart it immediately, or otherwise relaunches itself detached and exits the current process.
- Reboot/shutdown: Windows uses `shutdown /r` / `/s`, Linux/macOS use `reboot` / `shutdown` (with `sudo` when needed), and Android requires root (`su -c reboot` / `su -c reboot -p`); iOS only shows a system prompt. Failures are logged and do not interrupt later command handling.
- Files involved: `lib/backend/net/cms_websocket_service.dart`, `lib/backend/services/app_watchdog.dart`, `lib/backend/net/player_log_impl.dart`, `android/app/src/main/kotlin/com/platform/player/MainActivity.kt`.

### Android Multi-Screen Independent Output

The player detects additional displays on Android devices (e.g. HDMI secondary screens) and creates a dedicated Flutter engine per screen (via `Presentation`), so each screen plays its own output independently.

- Display enumeration & hot-plug: the native `dcm/multiscreen` channel (`MultiScreenPlugin`) lists all displays; engines are created/destroyed automatically as screens are attached or removed.
- Stable output mapping: `DisplayOutputRegistry` persists output indices by "display name + physical resolution" (primary screen is always output 0, secondary screens start at 1), so the same screen keeps its output after re-plugging — no content swapping.
- Usage: set `DisplayMonitor` in the skin INI to the output index (0 = primary, 1, 2… = secondary). Multi-value entries like `DisplayMonitor=0,1` are for desktop spanning only; Android screens are physically independent and render individually.

### Desktop Multi-Screen Spanning & Mixed DPI

- Fixed the desktop spanning issue where the player window did not fit the selected monitors: the window now exactly covers the union of the selected displays.
- Mixed-DPI support: the union is computed in physical pixels and converted back to canvas coordinates, so monitors with different scale factors (e.g. 100% + 150%) no longer misalign the window.
- The canvas and zone layout are recalculated automatically on display hot-plug, resolution, or DPI changes.

### Multi-Player Synchronized Playback (CMD_SYNC_PLAY)

The CMS can broadcast a "start playing at the same moment" command over WebSocket to synchronize playback across multiple players.

- Clock: `ServerClock` keeps an in-memory server-time offset (no system clock changes, no root required). It self-calibrates from WebSocket message timestamps and can be refined via an NTP time server.
- Command: the CMS sends `MessageWrapper{ command: CMD_SYNC_PLAY(27), timestamp: <server now in ms>, payload: SyncPlayCommand }`. `SyncPlayCommand` fields: `content` (DCM file name, empty = reload current schedule), `startTime` (server start timestamp in ms; recommended: now + 2–5 s), `tolerance` (expiry tolerance in ms, default 5000).
- Player behavior: at the scheduled moment all players act together — reloading the current schedule when `content` is empty, or playing the specified DCM file otherwise. Commands expired beyond the tolerance are ignored; a newer command replaces a pending one.

### Slideshow Transition Effects

When `arrTransition` is present in the program data, image slideshows play transition animations with jQuery UI-style effects: fade, slide, blind, clip, drop, fold, puff, scale, size, bounce, pulsate, shake, explode (3×3 tiles), highlight, and transfer. Names are parsed case-insensitively and accept spaces, hyphens, Chinese aliases, and numeric codes 0–15; `none` disables transitions.

### Other Improvements

- Fixed preloaded media continuing to play in the background after switching to the next media item.
- WebRTC capture and PeerConnection now run in the main isolate, with the background-isolate CMS WebSocket bridging signaling over ports; local tracks are added with per-track `addTrack` (Unified Plan) to avoid native assertion crashes.
- Fixed repeated downloads of already-existing files on Android: normalized path separators and casing, a 2-second timestamp tolerance, and lookup in both the final and temporary directories.
- The media player core (media_kit) is now lazily created on first use, reducing startup cost.
- The app build version is kept in sync with the GitHub release version (1.2.0+50).

## Real-time Monitoring via WebRTC

The player can push its live playback screen to the CMS for remote monitoring. Signaling reuses the existing CMS WebSocket channel — **no extra WebSocket connection** — while media flows over standard WebRTC (SRTP). The player acts as the SDP **answerer**.

Because `flutter_webrtc` EventChannels cannot run in a background isolate, capture and the PeerConnection run entirely in the main isolate; the CMS WebSocket in the background isolate bridges commands and SDP/ICE callbacks over ports in both directions, and local tracks are added with per-track `addTrack` (Unified Plan).

### Commands

Added to `websocket_def.protobuf`:

| Command | Value | Direction | Payload |
| --- | --- | --- | --- |
| `CMD_WEBRTC_START` | 28 | CMS → player | `StartWebRtcCommand` |
| `CMD_WEBRTC_OFFER` | 29 | CMS → player | `RtcSdpCommand` (`type="offer"`) |
| `CMD_WEBRTC_ANSWER` | 30 | player → CMS | `RtcSdpCommand` (`type="answer"`) |
| `CMD_WEBRTC_ICE` | 31 | both ways | `RtcIceCommand` |
| `CMD_WEBRTC_STOP` | 32 | CMS → player | empty |

```protobuf
message StartWebRtcCommand {
  string targetId  = 1;  // CMS session id, echoed back
  int32  displayId = 2;  // display index, -1 = primary (desktop only)
  int32  width     = 3;
  int32  height    = 4;
  int32  frameRate = 5;  // default 30
  int32  bitrate   = 6;
  bool   withAudio = 7;  // system audio (desktop)
}

message RtcSdpCommand {
  string targetId = 1;
  string sdp      = 2;
  string type     = 3;  // "offer" / "answer"
  string fromId   = 4;  // sender id; player currently sends ""
}

message RtcIceCommand {
  string targetId      = 1;
  string fromId        = 2;
  string candidate     = 3;
  string sdpMid        = 4;
  int32  sdpMLineIndex = 5;
}
```

### Sequence

```text
CMS ──CMD_WEBRTC_START(28)──▶ player    start capture, create PeerConnection
CMS ──CMD_WEBRTC_OFFER(29)──▶ player    setRemoteDescription
player ──CMD_WEBRTC_ANSWER(30)──▶ CMS   createAnswer + setLocalDescription
CMS ⇄ player  CMD_WEBRTC_ICE(31)        bidirectional ICE candidates
CMS ──CMD_WEBRTC_STOP(32)──▶ player     stop and release resources
```

If the offer arrives before the PeerConnection is ready (the Android consent dialog can take a while), it is queued and applied once ready. Remote ICE candidates are queued the same way.

### Capture

- **Desktop (Windows / macOS / Linux)**: enumerate displays with `desktopCapturer.getSources()`, pick one via `displayId`, then capture with `getDisplayMedia`. Zero configuration.
- **Android**: `getDisplayMedia` uses `MediaProjection` + `ScreenCapturerAndroid` internally and shows the system screen-capture consent dialog on first use. Android 14+ requires a foreground service with `mediaProjection` type to exist before MediaProjection is created, so the player starts `WebRtcProjectionService` (persistent notification) first and stops it when streaming ends. The first consent requires the app to be in the foreground.
- **STUN**: defaults to `stun:stun.l.google.com:19302` and `stun:stun1.l.google.com:19302`. For NAT-restricted networks, deploy your own TURN server and replace `_stunServers`.

### Files involved

- `lib/proto/websocket_def.*`, `websocket_def.protobuf`: command and message definitions
- `lib/backend/services/webrtc_publishing_service.dart`: capture + PeerConnection + signaling
- `lib/backend/net/cms_websocket_service.dart`: WebSocket dispatch and signaling bridge
- `lib/backend/net/content_sync_service.dart`: WebRTC message forwarding between the background and main isolates
- `lib/main.dart`: main-isolate WebRTC command handling and signaling registration
- `android/app/src/main/kotlin/com/platform/player/WebRtcProjectionService.kt`: mediaProjection foreground service
- `android/app/src/main/AndroidManifest.xml`: `FOREGROUND_SERVICE_MEDIA_PROJECTION` permission and service declaration

## Product Overview

This project is a professional multi-screen playback system for digital signage, smart retail displays, information walls, and media presentation environments. It enables centralized or standalone playback of diverse content across multiple regions on one screen or across a group of connected displays.

### Core Features

- Fullscreen playback for large displays, wall-mounted screens, and digital signage installations.
- Flexible multi-region layout with configurable zone count, size, and position.
- Support for multiple content formats, including video, media streams, images, text, weather, clock, PPT, PDF, HTML, scrolling text, and image slideshows.
- Program rotation and playlist scheduling across different zones.
- Playback from both local files and network-based media sources.
- Automatic startup on device boot.
- Standalone operation or synchronization with a CMS server for remote control, content updates, and centralized management.
- Support for publishing emergency messages to players through the CMS.
- Screen capture and RTMP push on Windows and Android, with MJPEG preview on the HTTP management port.
- CMS-triggered app restart, device reboot, and device shutdown.
- Cross-platform deployment on Windows, macOS, Linux, Android, iOS, and Web.

### Key Highlights

- Multi-zone, multi-content playback for digital signage and information display.
- Flexible scheduling and central management through CMS synchronization.
- Unified cross-platform delivery built on Flutter and Dart.

### Typical Use Cases

- Corporate lobby and reception displays
- Retail storefronts and smart shopping environments
- Public information walls and transit terminals
- Educational or conference presentation screens
- Remote signage management with scheduled content updates

### Platform and Technology

The application is implemented with Flutter and Dart, providing a unified codebase for cross-platform deployment while supporting both independent local playback and synchronization with the CMS demo system at http://121.40.137.228:8080/demo.

[![build](https://img.shields.io/github/actions/workflow/status/s2001wincrown/dcm-flutter/build.yml?style=for-the-badge)](https://github.com/s2001wincrown/dcm-flutter/actions)
[![release](https://img.shields.io/badge/beta-2026.10-gold?style=for-the-badge)](https://github.com/s2001wincrown/dcm-flutter/releases) ![downloads](https://img.shields.io/github/downloads/s2001wincrown/dcm-flutter/total?style=for-the-badge&color=blue) [![project](https://img.shields.io/badge/project-grey?style=for-the-badge)](https://github.com/orgs/s2001wincrown/projects/3)

![](https://m3-markdown-badges.vercel.app/stars/7/2/s2001wincrown/dcm-flutter)
![](https://m3-markdown-badges.vercel.app/issues/1/2/s2001wincrown/dcm-flutter)
![](https://ziadoua.github.io/m3-Markdown-Badges/badges/Windows/windows3.svg)
![](https://ziadoua.github.io/m3-Markdown-Badges/badges/Linux/linux3.svg)
![](https://ziadoua.github.io/m3-Markdown-Badges/badges/macOS/macos3.svg)
![](https://ziadoua.github.io/m3-Markdown-Badges/badges/Android/android3.svg)

Supported platforms: Windows, macOS, Linux, Android, iOS, and Web.

## Supported Platform Versions

- Flutter SDK: current range `>=3.1.3 <4.0.0` in `pubspec.yaml`; recommended Flutter 3.29.0 or later.
- Android: current values use `minSdkVersion flutter.minSdkVersion` and `targetSdkVersion flutter.targetSdkVersion` in `android/app/build.gradle`; recommended to use Android SDK settings compatible with the active Flutter SDK.
- macOS: current minimum macOS 10.14.6 in `macos/Podfile`; recommended macOS 10.14.6 or later.
- Windows: current support for Flutter Windows desktop; recommended to build and run on Windows 10/11.
- Linux: current support for Flutter Linux desktop; recommended to install GTK 3 and `libmpv` runtime dependencies.
- Web: current support for Flutter Web deployment; recommended to use a modern browser.

### Detailed Platform Support

| Platform | Current | Recommended |
| --- | --- | --- |
| Android | Uses Flutter-managed values in `android/app/build.gradle`: `minSdkVersion flutter.minSdkVersion` / `targetSdkVersion flutter.targetSdkVersion` | Android 5.0+ (API 21+) |
| iOS | Managed by the Flutter SDK; exact values depend on the iOS project configuration | iOS 9+ (prefer newer versions) |
| macOS | Minimum macOS 10.14.6 via `macos/Podfile` | macOS 10.14.6+ |
| Windows | Supports Flutter Windows desktop builds | Windows 10/11 |
| Linux | Supports Flutter Linux desktop builds | Modern GNU/Linux distro with GTK 3 and `libmpv` |
| Web | Supports Flutter Web deployment | Modern web browser |

## Product Screenshots

<table>
  <tr>
    <td>
      <img src='./screenshots/screenshot1.png' alt="horizontal-a2-1">
    </td>
    <td>
      <img src='./screenshots/screenshot2.png' alt="horizontal-a2-2">
    </td>
  </tr>
  <tr>
    <td>
      <img src='./screenshots/screenshot3.png' alt="horizontal-a3">
    </td>
    <td>
      <img src='./screenshots/screenshot4.png' alt="vertical-b4">
    </td>
  </tr>
</table>

## First-Launch Setup

When the application has no local configuration, it opens the player initialization page on the first launch. Complete the setup as follows:

1. If removable storage is already connected, the app automatically looks for a valid `Server.txt`. When found, it copies the file to the app data directory, reads and applies the server and player information, saves the setup, and opens the playback screen.
2. If no valid `Server.txt` is found, the existing setup form remains available and the app continues checking for removable storage while the page is open. If storage containing a valid `Server.txt` is connected later, the app imports the configuration and proceeds to playback automatically. If no valid file is found, continue with manual setup.
3. For manual setup, optionally enter the player name in **播放器名称** (Player Name).
4. Optionally enter the player location in **地点** (Location).
5. Enter the CMS address in **内容管理系统网址** (CMS URL), for example `http://121.40.137.228:8080/demo`.
6. Click **保存并继续** (Save and Continue). The application saves the configuration, loads the player settings, starts the content synchronization service, and then opens the playback screen.
7. For standalone local playback, click **Local Player**. The app generates `dcm.dat` with CMS content auto-sync disabled and opens the playback screen.
8. To leave setup without saving, click **取消并退出** (Cancel and Exit). The desktop application exits, while Android/iOS closes the current application page.

**组织代码** (Organization), **频道** (Channel), and **设置分组** (Settings Group) retain their built-in default values and are saved to the player configuration, but they are hidden from the setup page.

`Server.txt` must contain a valid HTTP or HTTPS CMS server address. After automatic import, the app follows the regular setup flow to save the player information and load CMS playback settings.

## LAN HTTP Management

Native app builds start an embedded HTTP management server on `0.0.0.0:8765` and serve a management page from the device. Flutter Web does not support a `dart:io` server. Open **Settings → HTTP Management** in the app to find the player's LAN address and Bearer token; the token can be regenerated there. The hosted page stores the token only in the current browser.

All management APIs require `Authorization: Bearer <token>` except `/`, `/health`, and `/preview*`. The API provides status/capabilities, player volume and an allowlist of `dcm.dat` settings, playlist switching/reload/insertion/restore, Catalogue/playlist/month-schedule authoring, material uploads, content validation/expired-calendar cleanup, CMS sync queueing, screenshots, app-log downloads, and device-restart requests. `GET /preview`, `/preview/<n>`, and `/preview/<n>/stream` serve desktop-capture MJPEG preview pages and streams without authentication (see "Screen Capture, RTMP Push, and MJPEG Preview").

The hosted page includes JSON editors/examples for Catalogue, playlist, schedule, and settings operations. Uploads use `POST /api/content/upload?category=...&name=...` with raw file bytes; supported categories are `images`, `video`, `web`, `text`, `catalogues`, and `playlists`. Monthly schedules use `POST /api/schedules/month` with `month` in `YYYYMM` format. Catalogue layouts specify their screen size and rectangular zones, and each product must define one content zone per layout zone.

Do not expose this server directly to the internet or an untrusted network: it uses plain HTTP, so Bearer credentials and uploads can be intercepted by other network users. Restrict access to a trusted LAN/VPN; use a trusted TLS reverse proxy for access across untrusted networks.

Thermal sensors, network-interface configuration, system clock changes, hardware brightness/orientation/output resolution, playback-event log downloads, and firmware upgrades do not currently have platform adapters. These are listed as unsupported in `/api/capabilities` and return HTTP 501. Manual CMS sync is queued through the CMS background worker and returns HTTP 503 if that worker is unavailable. Catalogue layouts can define split-screen partitions.

## Floating Menu

Quickly tap the playback screen twice to open the floating menu at the bottom. It provides these actions:

- **设置** (Settings): open the application settings page.
- **重新初始化** (Reinitialize): reopen the player initialization page. After entering the CMS URL and saving, the application fetches the playback and content type settings again, then returns to playback. Player name and location may be left blank.
- **退出** (Exit): exit the application.
- **返回** (Back): close the floating menu.

## App Startup and CMS Content Synchronization

1. Download the installer or application package for your platform from the GitHub Releases page: <https://github.com/s2001wincrown/dcm-flutter/releases>.
2. Install and launch the application. On first startup, the screen may appear black for a short time while the app automatically synchronizes content from the demo CMS system at http://121.40.137.228:8080/demo.
3. Once the synchronization is complete, the app will automatically enter playback mode and start showing the current scheduled content.
4. To change the playback content, log in to the demo CMS system first. Use username: `DEMOUser` and password: `DEMOUser`.
5. In the Calendar feature, switch to the preset Playlist provided by the system.
6. Open the Player feature, go to the Player list (`./screenshots/cms2.png`), select the Player to update, and click `Update Now` to push the latest content to the player.
7. The player will receive the update and switch to the new content immediately.

<table>
  <tr>
    <td>
      <img src='./screenshots/cms1.png' alt="cms-calendar">
    </td>
    <td>
      <img src='./screenshots/cms2.png' alt="cms-player">
    </td>
  </tr>
</table>

## For Developers

To build and run this project locally, first set up the Flutter environment according to the [official guide](https://docs.flutter.dev/get-started/install/). Please use Flutter version **3.29.0** or higher.

Once the environment is ready, install the required dependencies with:

- `flutter pub get`
- `dart run whisper4dart:setup --prebuilt`

### Windows

Before building for Windows, prepare the `libmpv` runtime dependency with:

- `dart run libmpv_dart:setup --platform windows`

Then generate the executable with:

- `flutter build windows`

### Linux

After setting up Flutter, install `libmpv-dev` through your system package manager or another supported method.

Generate the Linux build with:

- `flutter build linux`

### macOS

Generate the macOS build with:

- `flutter build macos`

### Android

> Please run on tablet devices.

Generate the APK installation file with:

- `flutter build apk`

## Release Notes

This project supports syncing the version in `pubspec.yaml` from git tags and provides a one-click script for building and publishing releases.

### Version Sync

From the project root, run:

```bash
git fetch --tags origin
python tools/sync_version_from_git_tag.py
```

The script resolves the latest tag in this order:

1. `git describe --tags --abbrev=0`
2. local newest tag
3. remote newest tag
4. if no tag exists, keep the current version unchanged

It also strips the leading `v`, for example:

- `v1.0.1` -> `1.0.1`

### Local Release Script

Run from Windows PowerShell:

```powershell
./tools/release.ps1 -Target windows
```

Optional arguments:

```powershell
./tools/release.ps1 -Target all
./tools/release.ps1 -Target linux -SkipBuild
./tools/release.ps1 -Target windows -GenerateNotes
./tools/release.ps1 -Target windows -AutoCommit -AutoTag
./tools/release.ps1 -Target windows -AutoCommit -AutoTag -AutoPush
./tools/release.ps1 -Target windows -AutoCommit -AutoTag -AutoPush -PublishGithub -GithubToken YOUR_GH_TOKEN
```

The script automatically performs:

- fetch remote tags
- sync the version to `pubspec.yaml`
- optionally commit the `pubspec.yaml` change
- optionally create and push the git tag
- generate release notes
- build the selected platform artifacts
- optionally upload to GitHub Release

### Full Release Workflow

If you want the complete flow of “sync version + commit + tag + push + release”, run:

```powershell
./tools/release.ps1 -Target windows -AutoCommit -AutoTag -AutoPush -PublishGithub -GithubToken YOUR_GH_TOKEN
```

It will:

1. fetch the newest remote tag
2. sync the version into `pubspec.yaml`
3. `git add pubspec.yaml`
4. `git commit -m "chore: sync version to X.Y.Z"`
5. create a tag such as `v1.0.1`
6. `git push origin HEAD`
7. `git push origin --tags`
8. build the package and upload to GitHub Release

### Upload to GitHub Release

If GitHub CLI is installed and `GH_TOKEN` is configured, run:

```powershell
$env:GH_TOKEN = 'YOUR_GITHUB_TOKEN'
./tools/release.ps1 -Target windows -PublishGithub
```

Or pass the token directly:

```powershell
./tools/release.ps1 -Target windows -PublishGithub -GithubToken YOUR_GITHUB_TOKEN
```

> If the network is unavailable or remote tag fetch fails, the script keeps the local tag and continues the release flow instead of aborting.

## Contributing

Contributions are welcome. If you encounter a bug, want to report an issue, or propose a feature enhancement, please [create a new issue](https://github.com/s2001wincrown/dcm-flutter/issues/new).

Pull requests are also encouraged for code improvements, platform support, and new playback capabilities.

## Star History

[![Star History Chart](https://api.star-history.com/svg?repos=s2001wincrown/dcm-flutter&type=Date)](https://star-history.com/#s2001wincrown/dcm-flutter&Date)
