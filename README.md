# WayFindr iOS

Native iOS motorcycle navigation & telemetry cockpit inspired by [`1857rebels/WayFindr`](https://github.com/1857rebels/WayFindr), tailored for the **Royal Enfield Himalayan 450** (4-inch round TFT cockpit viewport at `526×300`), **iOS 26/27 Liquid Glass** (with iOS 18+ `.ultraThinMaterial` fallback), and **Apple CarPlay**.

## Architecture (`Sources/`)

| Module | Scope |
| :--- | :--- |
| `Sources/WayFindrStep1Core.swift` | Liquid Glass + iOS 18+ fallback, `MotionLockPolicy` (> 5 km/h), `TPMSSensorRegistry` Learn Mode, read-only `OBDCommandFirewall`, Keychain secret store, thermal monitor. |
| `Sources/WayFindrStep2Mapping.swift` | `MapCoordinator`, `MapLibreOSMAdapter` (offline mountain corridor packs), `GoogleMapsAdapter`, `MapplsAdapter` (2-Wheeler default + eLoc validation), 8s offline failover / 30s recovery hysteresis, thermal FPS governor. |
| `Sources/WayFindrStep3Hardware.swift` | Passive CoreBluetooth Bosch TPMS `0xFF` BLE scanner + Learn Mode valve-tap detection, read-only BLE GATT (`FFF0`/`FFE0`/`18F0`) & Wi-Fi TCP ELM327 OBD-II streamer via `OBDCommandFirewall`, Sherpa 450 offline simulator. |
| `Sources/WayFindrStep4CockpitUI.swift` | `526×300` Round TFT & full-screen iPhone Liquid Glass HUD, Sherpa 450 tachometer (4,700–5,700 RPM amber buzz band, 8,000+ RPM redline), TPMS PSI/kPa cards, OBD strip, GPX route importer, SwiftData garage/expenses. |
| `Sources/WayFindrStep5CarPlay.swift` | `CPTemplateApplicationSceneDelegate`, `CPMapTemplate` turn-by-turn navigation, proactive TPMS puncture alerts, read-only telemetry screen, and `CPInstrumentClusterController`. |
| `Sources/WayFindrOpenStreetMap.swift` | Zero-API-key MapLibre OSM style presets, Nominatim geocoder, OSRM routing, Overpass motorcycle POIs, offline mountain corridor packs. |
| `Sources/WayFindrStep7DashServices.swift` & `WayFindrStep7DashUI.swift` | Turn-by-turn dash cards, Music & Calls, 3-profile Handlebar Joystick + Siri/Gemini bridge, Open-Meteo Info Ring, Round-Glass Photo & Road/Weather Wallpaper editor, Pocket Lock, Help, 10-language localization. |
| `Sources/WayFindrStep8TripperDash.swift` | Royal Enfield `K1G` Tripper Dash Wi-Fi protocol (POSIX BSD unicast UDP `:2002 ↔ 192.168.1.1:2000`, 9-packet greeting burst, RSA-1024 + AES-256 handshake, `09 00` switchgear routing, 7-bit ICU ASCII transliteration) and `526×300` VideoToolbox H.264 + RFC 6184 RTP (`:5000`) projection engine + indoor demo loopback. |
| `Sources/WayFindrApp.swift` | SwiftUI `@main` app entry point wiring shared iPhone + CarPlay coordinators and SwiftData container. |

## Building & Sideloading from Windows (No Mac Required)

1. **Trigger or check the cloud macOS build:**
   - Every push to `main` automatically runs **Build WayFindr iOS (.ipa)** on GitHub's `macos-latest` (Xcode 26 / Swift 6.2 Liquid Glass) runner.
   - You can also run it manually under the repository's **Actions → Build WayFindr iOS (.ipa) → Run workflow**.
   - Leave `include_carplay_entitlement` **unchecked** for standard `iloader` sideloading (only enable it when signing with an Apple Developer account approved for `com.apple.developer.carplay-maps`).
2. **Download the right artifact for your target:**
   - **Real iPhone (`iloader` sideloading):** Download **`WayFindr-unsigned-ipa`**, unzip it to get `WayFindr-unsigned.ipa`, and install via `iloader`.
   - **Browser iOS Simulator (Appetize.io — Automatic or Manual):**
     - **Automatic:** Add your Appetize API token as a GitHub Repository Secret named **`APPETIZE_API_TOKEN`** under **Settings → Secrets and variables → Actions** (and optionally **`APPETIZE_PUBLIC_KEY`** to reuse one fixed emulator link). Every push will auto-upload `WayFindr-simulator.app.zip` and post a clickable **Launch Cockpit (Landscape iPhone)** link right in the GitHub Actions run summary!
     - **Manual:** Download **`WayFindr-simulator-app`** (`WayFindr-simulator-app.zip`) and drag-and-drop it directly onto https://appetize.io.
3. **Sideload to your iPhone with `iloader`:**
   - Connect your iPhone to your Windows PC via USB, open **`iloader`**, select `WayFindr-unsigned.ipa`, and sign/install with your Apple ID.
   - On iPhone, trust your developer profile under **Settings → General → VPN & Device Management**.
4. **Test Indoors & Connect to Tripper Dash:**
   - Tap **Sherpa Sim** in the cockpit action bar to preview live RPM (4,700–5,700 amber buzz band & 8,000+ redline), speed, coolant, voltage, and simulated Front/Rear TPMS readings.
   - Tap **Tripper TFT → Test 526×300 H.264 RTP Loopback** to verify the hardware VideoToolbox H.264 + RFC 6184 RTP encoder indoors or on Appetize.io; on the motorcycle, join your bike's `RE_*` Wi-Fi (`12345678`) in iOS Settings and tap **Connect Tripper Dash**.
   - Tap **Hardware → Learn Front / Learn Rear** while stationary (`<= 5 km/h`) to pair physical Bosch BLE TPMS sensors.

## Protocol & Research Attributions (Personal / Noncommercial Use)
- [`1857rebels/WayFindr`](https://github.com/1857rebels/WayFindr) — MIT License.
- [`kolaCZek/better-dash`](https://github.com/kolaCZek/better-dash) — Apache License 2.0.
- [`kolaCZek/TripperDashPlusPlus`](https://github.com/kolaCZek/TripperDashPlusPlus) — PolyForm Noncommercial License 1.0.0 (`Required Notice: Copyright 2026 Martin Kolaci (@kolaCZek)`, https://polyformproject.org/licenses/noncommercial/1.0.0).
