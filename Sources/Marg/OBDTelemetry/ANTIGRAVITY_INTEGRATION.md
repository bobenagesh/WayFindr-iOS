# Antigravity Integration Guide: Himalayan 450 Exhaustive OBD-II + Performance Module (v3)

## Package Contents
Drop `OBDTelemetry/` into your iOS project and register all 11 `.swift` files with your app target:

1. `TelemetryModels.swift` — `TelemetryData`, `PerformanceMetrics`, `AccelTimerState`, `RPMZone`, `DTCItem`, `DTCDecoder`, and `Himalayan450GearEstimator`.
2. `MotionLeanTracker.swift` — 30 Hz `CoreMotion` (`CMMotionManager`) lean-angle and lateral-G tracker with low-pass vibration filtering and upright zero calibration.
3. `AccelerationTimer.swift` — Automatic 0–60 km/h and 0–100 km/h launch/split timer driven by live OBD-II speed (`0 -> 1 km/h` auto-trigger, auto-rearm on stop, best-time tracking).
4. `OBDManager.swift` — `@MainActor` `CoreBluetooth` manager for Vgate iCar Pro 2S (`18F0` / `2AF0` / `2AF1`) with Auto-PID discovery (`0100`/`0120`/`0140`), 3-tier polling, Mode `03`/`07`/`04` DTC scanning/clearing, peak RPM tracking, gear smoothing, and integrated lean/acceleration tracking.
5. `OBDManager+Simulation.swift` — 20 Hz simulator covering all Mode 01 sensors, simulated DTCs, cornering lean angles, and full 0–100+ km/h acceleration pulls.
6. `OBDManager+Logging.swift` — 10 Hz ride recording controls.
7. `TelemetryCSVLogger.swift` — Buffered 21-column ISO-8601 CSV writer (now includes `lean_deg` and `lateral_g`).
8. `TelemetryDashboardView.swift` — `OBDTelemetryRootView` (4-tab container: Cockpit, Perf, Sensors, DTCs) + main tachometer cockpit with live lean-angle badge and CSV export.
9. `PerformanceView.swift` — Dedicated CoreMotion lean-angle horizon gauge (Max Left/Right, Lat G, Zero Upright button) and automatic 0–60 / 0–100 km/h timer cards.
10. `ExhaustiveSensorsView.swift` — Live grid for ignition, AFR/Lambda, O2 voltages, STFT/LTFT, MAP, IAT, barometric altitude, RBW grip vs. throttle body, and discovered ECU PIDs.
11. `DiagnosticsView.swift` — Mode `03` Active DTCs, Mode `07` Pending DTCs, and Mode `04` Clear MIL with confirmation alert.

## Required `Info.plist` Keys
```xml
<key>NSBluetoothAlwaysUsageDescription</key>
<string>Connects to the BLE OBD-II adapter on your motorcycle to read live engine telemetry and diagnostics.</string>
<key>NSMotionUsageDescription</key>
<string>Uses device motion sensors to measure motorcycle lean angle and cornering G-force.</string>
<key>UIFileSharingEnabled</key>
<true/>
<key>LSSupportsOpeningDocumentsInPlace</key>
<true/>
```

## Integration Steps for Antigravity Agent
1. Replace/add `OBDTelemetry/` in the project Sources directory and register all 11 `.swift` files in the iOS app target.
2. Ensure the 4 `Info.plist` keys above are present.
3. Instantiate a single shared `@StateObject private var obdManager = OBDManager()` at the app root.
4. Wire `OBDTelemetryRootView(obd: obdManager)` into the app's OBD telemetry entry point.
5. Build for iOS 17+ and verify `#if DEBUG` simulator mode populates all 4 tabs (Cockpit, Perf, Sensors, DTCs) including live lean sweeps and automatic 0–60 / 0–100 km/h splits.
