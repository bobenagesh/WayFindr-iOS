# Marg (`Saarathi`) — Royal Enfield Tripper Dash & Apple CarPlay Companion

Native Swift 6 / SwiftUI iOS companion app for the **Royal Enfield Tripper Dash** (`RE_MCM5_*` Wi-Fi, `526×300` full-bleed H.264 RTP projection) and **Apple CarPlay**, styled with **Poppins** typography and **iOS 26/27 Liquid Glass** (with iOS 18+ `.ultraThinMaterial` fallback and Dark/Light/System + Glass Transparency controls).

## Modular Architecture (`Sources/Marg/`)

| Module | Scope |
| :--- | :--- |
| `Sources/Marg/App/` | `MargApp.swift`, `AppContainer.swift` (singleton shared across Phone, TFT & CarPlay), `MargTheme.swift` (Poppins typography, Liquid Glass Dark/Light + transparency slider, TFT/Map Dark/Light/Auto theme, Himalayan 450 vs Arrow rider marker), `MargModels.swift` (Vehicles, 32 PSI symmetric TPMS rules, Destinations, Rides). |
| `Sources/Marg/PhoneUI/` | 1.5s `Saarathi` `SplashView`, card-based `HomeView` (strictly zero in-app TFT preview, 1-tap direct connect to active vehicle), `DestinationsView` (saved + Google Maps share-link parser), `RidesView` (totals + 3 latest rides with route tracks), `IdleWallpapersView`, `SettingsView` (Add/Manage vehicles, Voice Guidance, Glass Transparency), and `DiagnosticsView`. |
| `Sources/Marg/TripperLink/` | `K1GProtocolCodec.swift`, `K1GUDPSocket.swift` (POSIX BSD unicast UDP `0.0.0.0:2002 ↔ 192.168.1.1:2000`), `DashTelemetryStore.swift` (two-way inbound telemetry + `09 00` 5-way joystick parser), `TripperConnectionManager.swift` (autonomous `RE_MCM5_*` join, explicit SSID confirmation, RSA-1024 + AES-256 handshake, keep-alives & auto-reconnect). |
| `Sources/Marg/Sensors/` | `JoystickRouter.swift` (5-way switchgear router), `PhoneMediaBridge.swift` (`MediaPlayer` + album art + `CallKit`), `OBDManager.swift` (zero-regex read-only `OBDCommandFirewall`), `TPMSDataProvider.swift` (passive BLE `0xFF` Bosch scanner), `WeatherAndOSMTelemetry.swift` (Open-Meteo + Overpass OSM `maxspeed`, surface, elevation, fuel POIs, speed cameras & speed bumps). |
| `Sources/Marg/TFTPipeline/` | `TFTLayoutView.swift`, `TFTDisplayEngine.swift` (off-main `526×300` full-bleed `CVPixelBufferPool` CoreGraphics renderer with `r = 142 px` safe circle, fluid Green→Orange→Red RPM edge ring, 6 clean screens, iOS-style Weather effects, Himalayan 450 marker, and 32 PSI TPMS flash alerts), `H264RTPStreamer.swift` (`VideoToolbox` Baseline + screen-off `EncoderRecovery` + RFC 6184 RTP `:5000`). |
| `Sources/Marg/Navigation/` & `Sources/Marg/CarPlay/` | Shared `NavigationCoordinator.swift` (OSRM routing, automatic off-route recalculation, screen-off background keep-alive, Voice Guidance `Off`/`Chime`/`Full TTS`, live ride recording), `CarPlayMapViewController.swift`, and `CarPlaySceneDelegate.swift` (`CPMapTemplate`, `CPSearchTemplate`, `CPListTemplate`, `CPAlertTemplate`). |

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
