# WayFindr iOS — Antigravity Agent Instructions

## 1. Project Mission & Baseline
Build a native iOS replica of the open-source Android motorcycle navigation and telemetry app [`1857rebels/WayFindr`](https://github.com/1857rebels/WayFindr) (`OpenMotoDash` ecosystem), tailored for the Royal Enfield Himalayan 450 (4-inch round TFT cockpit viewport at 526×300) and Apple CarPlay.

- **Target Platform:** iOS 26/27 native **Liquid Glass** (`.glassEffect(_:in:)`, `GlassEffectContainer`) with compile-safe `#if compiler(>=6.2)` + `@available(iOS 26.0, *)` fallback to `.ultraThinMaterial` for iOS 18+.
- **Language & Concurrency:** Swift 6 strict concurrency (`@MainActor` for UI/map coordinators, `actor` isolation for hardware BLE/OBD-II I/O, `Sendable` data models).
- **Developer Environment:** Windows PC (no local Mac). All Swift edits happen locally in Antigravity on Windows; `.ipa` compilation runs on macOS GitHub Actions runners (`unsigned .ipa` sideloaded via `iloader`).

## 2. Strict Interaction & Approval-Gate Rules
You **MUST** follow iterative pacing on every task:
1. **Never write multiple modules at once.** Complete one roadmap step at a time.
2. **Approval Gate before code:** Before creating or modifying Swift files for any new step, present a concise **Implementation Plan** covering:
   - Architecture and public types/actors to add
   - Suggested build improvements
   - Rider safety and privacy guardrails
   - Explicit request for user approval to proceed
3. **Preserve completed modules:** Do not rewrite `WayFindrStep1Core.swift` or `WayFindrStep2Mapping.swift` unless the user explicitly asks for a bug fix or refactor.
4. **Windows-friendly instructions:** Whenever explaining Git, Xcode project generation (`project.yml` / SPM), GitHub Actions, or sideloading steps, give clear, beginner-friendly Windows instructions (PowerShell / GUI).

## 3. Current Repository State
| File | Status | Scope |
| :--- | :--- | :--- |
| `Sources/WayFindrStep1Core.swift` | Completed | Liquid Glass + iOS 18+ `.ultraThinMaterial` fallback, `MapProviderProtocol`, deferred Bosch TPMS BLE `TPMSSensorRegistry` (Learn Mode), read-only `OBDCommandFirewall` actor, `WayFindrKeychainStore`, `MotionLockPolicy` (> 5 km/h), `WayFindrThermalMonitor`. |
| `Sources/WayFindrStep2Mapping.swift` | Completed | `MapCoordinator` (`@MainActor`), `#if canImport(...)` adapters (`GoogleMapsAdapter`, `MapLibreOSMAdapter`, `MapplsAdapter` defaulting to `biking` 2-wheeler profile + eLoc validation), `CameraProjectionNormalizer` (526×300 Round TFT insets + zoom delta), 8s offline failover / 30s recovery hysteresis via `NWPathMonitor`, thermal FPS governor (60/30/15 FPS), 10s glove-safe auto-recenter (> 5 km/h), `SanitizedMapLogger`. |

## 4. Non-Negotiable Safety, Privacy & Hardware Guardrails
- **Bosch TPMS (Passive BLE Only):** Do not use App Groups or URL schemes to talk to the Bosch app. Use `CoreBluetooth` passive advertisement scanning (`CBCentralManagerScanOptionAllowDuplicatesKey: true`) on Manufacturer Specific Data (`0xFF`). Sensor hex IDs are **not** hardcoded—use the interactive `TPMSSensorRegistry` Learn Sensor mode. Calibrate and display pressures in **PSI** (with kPa conversion helper).
- **OBD-II Read-Only CAN Firewall:** Prefer BLE 4.0/5.0 GATT ELM327/STN2120 scanners (leaving Wi-Fi free for Wireless CarPlay); support Wi-Fi TCP (`NWConnection`) only as a fallback. Every outbound command must pass through `OBDCommandFirewall`: allow `AT` init + Mode `01` live PIDs (`01 0C` RPM, `01 0D` speed, `01 05` coolant, `01 11` throttle, `01 42` voltage, `01 46` ambient) and Mode `03` DTC read **only when speed ≤ 0.5 km/h**. Hard-block Mode `04` (ECU fault clear) and raw CAN writes.
- **No Hardcoded Secrets:** API keys (Google Maps, Mappls SDK/REST/Atlas) must only be fetched from Keychain (`WayFindrKeychainStore` / `DefaultMapKeychainProvider`). Never commit keys or `.env` secrets.
- **Sanitized Diagnostics:** Truncate logged GPS coordinates to 2 decimal places (`~1.1 km`) and strip MAC addresses or tokens from local logs.
- **Thermal & Motion Safety:** Lock complex text input above 5 km/h (`MotionLockPolicy`), throttle map FPS and flatten 3D pitch under `.serious` / `.critical` thermal states, and dim Liquid Glass blur shaders when `shouldReduceGlassShaders` is true.

## 5. Remaining Build Roadmap (Start Here: Step 3)
1. **Step 3 — `Sources/WayFindrStep3Hardware.swift` (NEXT):**
   - `CoreBluetooth` passive Bosch TPMS advertisement scanner & `0xFF` Manufacturer Data frame decoder integrated with `TPMSSensorRegistry` Learn Mode.
   - Async BLE GATT (`FFF0`/`FFE0`) + fallback Wi-Fi TCP (`NWConnection`) ELM327 OBD-II streamer routed strictly through `OBDCommandFirewall`, plus a Sherpa 450 telemetry simulator mode for offline UI testing.
2. **Step 4 — `Sources/WayFindrStep4CockpitUI.swift`:**
   - Landscape-first 526×300 Round TFT Cockpit HUD + full-screen iPhone Liquid Glass dashboard, tachometer (amber highlight 4,700–5,700 RPM vibration band, 8,000+ RPM redline), live TPMS PSI cards, OBD-II gauges, GPX route importer, and `SwiftData` garage/expense persistence.
3. **Step 5 — `Sources/WayFindrStep5CarPlay.swift`:**
   - `CPTemplateApplicationSceneDelegate`, `CPMapTemplate` turn-by-turn navigation hosting the secondary `MapEngineAdapterProtocol.makeCarPlayMapView()` surface, and `CPInstrumentClusterController` with `com.apple.developer.carplay-maps` entitlements.
4. **Step 6 — Project Packaging & Windows CI/CD:**
   - `Package.swift`, `project.yml` (XcodeGen), `Info.plist` / CarPlay entitlements, and `.github/workflows/build-wayfindr.yml` for macOS cloud builds of `WayFindr-unsigned.ipa`.

## 6. First Action When Opening This Workspace
Inspect `Sources/WayFindrStep1Core.swift` and `Sources/WayFindrStep2Mapping.swift` to verify existing type names, then present the **Step 3 Implementation Plan & Approval Gate** for `WayFindrStep3Hardware.swift` and wait for user confirmation before writing code.
