# Marg (`Saarathi`) — Royal Enfield Tripper Dash, OBD-II v3 & Apple CarPlay Companion

Native Swift 6 / SwiftUI iOS companion app for the **Royal Enfield Himalayan 450 Tripper Dash** (`RE_MCM5_*` Wi-Fi, `526×300` upper-dome H.264 RTP projection), **Vgate iCar Pro 2S BLE OBD-II Telemetry**, and **Apple CarPlay**, styled with **Poppins** typography and **iOS 26/27 Liquid Glass** (with iOS 18+ `.ultraThinMaterial` fallback and Dark/Light/System + Glass Transparency controls).

## Modular Architecture (`Sources/Marg/` — 36 Swift Files)

| Module | Scope |
| :--- | :--- |
| `Sources/Marg/App/` | `MargApp.swift`, `AppContainer.swift` (singleton shared across Phone, TFT & CarPlay with post-splash hardware startup), `MargTheme.swift` (Poppins typography, Liquid Glass Dark/Light + transparency slider, TFT/Map Dark/Light/Auto theme, **OSM / Google Maps / Apple Maps** provider toggle, Himalayan 450 vs Arrow rider marker), `MargModels.swift` (Multi-vehicle store, 32 PSI symmetric TPMS rules, Quick Location presets, Rides). |
| `Sources/Marg/PhoneUI/` | 1.5s `Saarathi` `SplashView`, card-based `HomeView` (strictly zero in-app TFT preview, 1-tap connect to active vehicle, quick **OBD-II Telemetry** launcher), `DestinationsView` (**Home / Work / Favourite** quick cards, **In-App Map Search & Pin Picker**, Google Maps share-link parser), `RidesView` (totals + **GPX / CSV Export & Delete**), `IdleWallpaperSheet` (upper-dome + OEM Golden Line framing editor with **Zoom / X-Y Pan / Dim** & bottom-aligned clock), `SettingsView` (Add/Remove vehicles, Manual BLE TPMS Tag ID pairing + **Raw `0xFF`/`0x16` BLE Hex Inspector**), and `DiagnosticsView`. |
| `Sources/Marg/OBDTelemetry/` | **v3 Exhaustive Himalayan 450 OBD-II + Performance Suite (11 files):** `OBDManager.swift` (Vgate iCar Pro 2S `18F0` BLE GATT, Auto-PID discovery `0100`/`0120`/`0140`, 3-tier polling, stationary Mode `03`/`07` DTC scan), `MotionLeanTracker.swift` (30 Hz CoreMotion lean angle + lateral G + upright zero calibration), `AccelerationTimer.swift` (auto-armed `0–60` & `0–100 km/h` splits), `TelemetryCSVLogger.swift` (10 Hz 21-column CSV writer), `OBDTelemetryRootView` (**Cockpit**, **Perf**, **Sensors**, **DTCs**), and 20 Hz `#if DEBUG` simulator. |
| `Sources/Marg/TripperLink/` | `K1GProtocolCodec.swift`, `K1GUDPSocket.swift` (auto-healing POSIX BSD unicast UDP `0.0.0.0:2002 ↔ 192.168.1.1:2000`), `DashTelemetryStore.swift` (two-way inbound telemetry + `09 00` 5-way joystick + LHS Home button parser), `TripperConnectionManager.swift` (`RE_MCM5_*` join with `joinOnce = false`, explicit SSID confirmation, RSA-1024 + AES-256 handshake, 1 Hz main-queue keep-alive & auto-reconnect). |
| `Sources/Marg/Sensors/` | `JoystickRouter.swift` (context-aware per-function switchgear remapping + 3×2 Menu Drawer), `PhoneMediaBridge.swift` (`MediaPlayer` + album art + `CallKit` with Incoming / Recent / Missed call tracking), `OBDCommandFirewall.swift` (strict read-only CAN bus firewall hard-blocking Mode `04` & raw CAN writes), `TPMSDataProvider.swift` (throttled multi-format passive BLE `0xFF` scanner + raw hex inspector), `WeatherAndOSMTelemetry.swift` (Open-Meteo + Overpass OSM `maxspeed`, surface, elevation, fuel POIs, speed cameras & speed bumps). |
| `Sources/Marg/TFTPipeline/` | `TFTLayoutView.swift`, `TFTDisplayEngine.swift` (off-main `526×300` upper-dome `CVPixelBufferPool` CoreGraphics renderer with **Navigation-only** fluid Green→Orange→Red RPM bezel arch, aligned turn card + topmost road hazard alerts, translucent bezel-hugging 32 PSI TPMS flash overlay, 3-tab Phone screen, iOS-style Weather effects, bottom-aligned Idle Clock above OEM Golden Line, and Himalayan 450 marker), `H264RTPStreamer.swift` (`VideoToolbox` Baseline + auto-healing `:5000` RTP streamer). |
| `Sources/Marg/Navigation/` & `Sources/Marg/CarPlay/` | Shared `NavigationCoordinator.swift` (`OSRMAndOpenFreeMapProvider` + native `AppleMapsProvider` `MKDirections`/`MKLocalSearch`, automatic off-route recalculation, Bluetooth-safe silent `AVAudioPlayer` + continuous `CoreLocation` screen-off keep-alive, Voice Guidance `Off`/`Chime`/`Full TTS`, live ride recording), `CarPlayMapViewController.swift`, and `CarPlaySceneDelegate.swift` (`CPMapTemplate`, `CPSearchTemplate`, `CPListTemplate`, `CPAlertTemplate`). |

## Building & Sideloading from Windows (No Mac Required)

- **Automatic Builds on `main`:** Built on **Codemagic M2 Mac mini** (`codemagic.yaml`, 500 free min/month) producing `Marg-unsigned.ipa` and `Marg-simulator.app.zip`.
- **Pull Request Security Gate & Tag Releases:** Hardened GitHub Actions (`.github/workflows/ios-sideload-ci.yml` & `.github/workflows/sideload-release.yml`) run `scripts/verify-ipa-integrity.py`, generate SLSA provenance attestations, and publish verified releases.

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
