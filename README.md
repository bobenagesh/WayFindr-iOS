# Marg (`Saarathi`) — Royal Enfield Tripper Dash, OBD-II v3 & Apple CarPlay Companion

Native Swift 6 / SwiftUI iOS companion app for the **Royal Enfield Himalayan 450 Tripper Dash** (`RE_MCM5_*` Wi-Fi, `526×300` upper-dome H.264 RTP projection), **Vgate iCar Pro 2S BLE OBD-II Telemetry**, and **Apple CarPlay**, styled with **Poppins** typography and **iOS 26/27 Liquid Glass** (with iOS 18+ `.ultraThinMaterial` fallback and Dark/Light/System + Glass Transparency controls).

## Modular Architecture (`Sources/Marg/` — 41 Swift Files + `Tests/MargKitTests/`)

| Module | Scope |
| :--- | :--- |
| `Sources/Marg/App/` | `MargApp.swift`, `AppContainer.swift` (singleton shared across Phone, TFT & CarPlay with post-splash hardware startup), `DashAuditLogger.swift` (thread-safe `[DASH-AUDIT]` console + `Documents/DashAudit.log` file logger with full non-truncated uppercase hex & background flush), `MargTheme.swift` (cached Poppins typography, Liquid Glass Dark/Light + transparency slider, TFT/Map Dark/Light/Auto theme, routing engine & **TFT Dash Basemap** selector, Himalayan 450 vs Arrow rider marker), `MargModels.swift`. |
| `Sources/Marg/PhoneUI/` | 1.5s `Saarathi` `SplashView`, card-based `HomeView` (strictly zero in-app TFT preview, 1-tap connect to active vehicle, quick **OBD-II Telemetry** launcher), `DestinationsView` (**Home / Work / Favourite** quick cards, **In-App Map Search & Pin Picker**, Google Maps share-link parser), `RidesView` (totals + **GPX / CSV Export & Delete**), `IdleWallpaperSheet` (upper-dome + OEM Golden Line framing editor with **Zoom / X-Y Pan / Dim**), `SettingsView` (Add/Remove vehicles, **TFT Dash Basemap** picker, **nRF-style BLE TPMS Scanner** with 1-tap `+ Front` / `+ Rear` pairing & raw `0xFF`/`0x16` Hex Inspector), and `DiagnosticsView`. |
| `Sources/Marg/OBDTelemetry/` | **v3 Exhaustive Himalayan 450 OBD-II + Performance Suite (11 files):** `OBDManager.swift` (Vgate iCar Pro 2S `18F0` BLE GATT, serialized FIFO async command queue, Auto-PID discovery `0100`/`0120`/`0140`, 3-tier polling, stationary Mode `03`/`07` DTC scan), `MotionLeanTracker.swift` (30 Hz CoreMotion lean angle + lateral G + upright zero calibration), `AccelerationTimer.swift` (auto-armed `0–60` & `0–100 km/h` splits), `TelemetryCSVLogger.swift` (10 Hz 21-column CSV writer with leak-safe `deinit`), `OBDTelemetryRootView` (**Cockpit**, **Perf**, **Sensors**, **DTCs**), and 20 Hz `#if DEBUG` simulator. |
| `Sources/Marg/TripperLink/` | `K1GProtocolCodec.swift`, `K1GUDPSocket.swift` (`en0`-pinned `IP_BOUND_IF` + `SO_BROADCAST` auto-healing POSIX BSD UDP `0.0.0.0:2002 ↔ 192.168.1.1:2000`), `DashTelemetryStore.swift` (two-way inbound telemetry, `03 08`/`03 03` cluster 12h/24h & metric/imperial preference parser, cross-axis debounced `09 00` 5-way joystick + LHS Home parser), `TripperConnectionManager.swift` (`RE_*` join with `joinOnce = false`, RSA-1024 + AES-256 handshake, `05 17 AA` OEM media-bar release during Navigation, 1 Hz main-queue keep-alive & auto-reconnect). |
| `Sources/Marg/Sensors/` | `JoystickRouter.swift` (context-aware per-function switchgear remapping, inactivity Idle Clock timer with wake-press absorption, 3×2 Menu Drawer with `Home: Close`), `PhoneMediaBridge.swift` (`MediaPlayer` + album art + `CallKit` with Incoming / Recent / Missed call tracking), `OBDCommandFirewall.swift` (strict read-only CAN bus firewall hard-blocking Mode `04` & raw CAN writes), `TPMSDataProvider.swift` (native main-queue nRF-style BLE scanner + Bluetooth SIG vendor registry `0x02A6` Bosch / `0xFDE9` / `0x0059` SensAiry + 4 s / 22 s 2.4 GHz Wi-Fi coexistence duty-cycle), `WeatherAndOSMTelemetry.swift`. |
| `Sources/Marg/TFTPipeline/` | `TFTLayoutView.swift`, `TFTDisplayEngine.swift` (off-main `526×300` upper-dome `CVPixelBufferPool` CoreGraphics renderer at 10 FPS with heading-up basemap tiles/snapshots, live projected route polyline, daylight-polished turn card + topmost road hazard alerts, 32 PSI TPMS flash overlay, 3-tab Phone screen, iOS-style Weather effects, 2×3 icon Grid Menu, 12h/24h Idle Clock with dark scrim pill, and Himalayan 450 marker), `H264RTPStreamer.swift` (`VideoToolbox` Baseline @ `384 kbps` + zero-allocation `en0`-pinned `:5000` RTP streamer with 1 Hz `[DASH-AUDIT] [RTP]` telemetry). |
| `Sources/Marg/Navigation/` & `Sources/Marg/CarPlay/` | `BasemapConfig.swift`, `CellularHTTPClient.swift` (TLS over `NWConnection` pinned to `.cellular`), `CellularTileFetcher.swift` (CARTO `dark_all`/`voyager`/`light_all` + policy-compliant `tile.openstreetmap.org` with disk cache, `304 Not Modified` revalidation, and CARTO-only prefetch), `MapKitDashSnapshotProvider.swift` (RAM-only `660×660` `MKMapSnapshotter` with Schedule 6 legal notice), `MapProviderProtocol.swift` (**Motorcycle-first** Valhalla OSM `costing: "motorcycle"` + OSRM `exclude=motorway` + Apple Maps toll/highway avoidance), `NavigationCoordinator.swift` (live ETA with active-step progress, `speed >= 2.0 m/s` course gate & `359°↔0°` shortest-arc heading smoothing, silent `AVAudioPlayer` screen-off keep-alive), `CarPlayMapViewController.swift`, and `CarPlaySceneDelegate.swift`. |

## Building & Sideloading from Windows (No Mac Required)

- **Automatic Builds on `main`:** Built on **Codemagic M2 Mac mini** (`codemagic.yaml`, 500 free min/month) producing `Marg-unsigned.ipa` and `Marg-simulator.app.zip`.
- **Pull Request Security Gate & Tag Releases:** Hardened GitHub Actions (`.github/workflows/ios-sideload-ci.yml`, `.github/workflows/build-wayfindr.yml`, & `.github/workflows/sideload-release.yml`) inject `CARTO_API_KEY` into `Info.plist` (`MAP_TILE_API_KEY`) via `plistlib` + `plutil -lint`, run `scripts/verify-ipa-integrity.py`, generate SLSA provenance attestations, and publish verified releases.
  - **Repository Secret:** Set `CARTO_API_KEY` in **GitHub Repo → Settings → Secrets and variables → Actions** to enable CARTO basemap tiles (`OpenStreetMap Standard` and `Apple MapKit` work keyless).

### Sideload to Your iPhone
- **SideStore (On-Device 7-Day Refresh & Updates):**
  - Tap on iPhone: [`sidestore://source?url=https://raw.githubusercontent.com/bobenagesh/WayFindr-iOS/main/apps.json`](sidestore://source?url=https://raw.githubusercontent.com/bobenagesh/WayFindr-iOS/main/apps.json)
- **AltStore Classic (Automatic 7-Day Refresh & Updates):**
  - Tap on iPhone: [`altstore-classic://source?url=https://raw.githubusercontent.com/bobenagesh/WayFindr-iOS/main/apps.json`](altstore-classic://source?url=https://raw.githubusercontent.com/bobenagesh/WayFindr-iOS/main/apps.json) *(uses `altstore-classic://` instead of `altstore://` so iOS never misroutes you to EU-only AltStore PAL)*.
- **Sideloadly (Direct Verified `.ipa` from Windows):**
  - Download Sideloadly **exclusively** from the official site: https://sideloadly.io *(never use third-party Sideloadly mirrors)*.
  - Download `Marg-unsigned.ipa` and `Marg-unsigned.ipa.sha256` exclusively from this repository's [GitHub Releases](https://github.com/bobenagesh/WayFindr-iOS/releases).
  - Verify the SHA-256 checksum in Windows PowerShell before installing:
    ```powershell
    (Get-FileHash .\Marg-unsigned.ipa -Algorithm SHA256).Hash.ToLower()
    Get-Content .\Marg-unsigned.ipa.sha256
    ```

## Protocol & Research Attributions (Personal / Noncommercial Use)
- [`1857rebels/WayFindr`](https://github.com/1857rebels/WayFindr) — MIT License.
- [`kolaCZek/better-dash`](https://github.com/kolaCZek/better-dash) — Apache License 2.0.
- [`kolaCZek/TripperDashPlusPlus`](https://github.com/kolaCZek/TripperDashPlusPlus) — PolyForm Noncommercial License 1.0.0 (`Required Notice: Copyright 2026 Martin Kolaci (@kolaCZek)`, https://polyformproject.org/licenses/noncommercial/1.0.0).
