# Antigravity Integration Guide: Himalayan 450 OBD-II Telemetry Module

## Package Contents
Drop the `OBDTelemetry/` folder into your iOS project and add all `.swift` files to your app target:

1. `TelemetryModels.swift` — `TelemetryData`, `RPMZone`, `OBDError`, and `Himalayan450GearEstimator` (calibrated to stock Sherpa 450 ratios and 140/80 R17 tire).
2. `OBDManager.swift` — `@MainActor` `CoreBluetooth` manager with non-overlapping `async/await` ELM327 command queue, tiered PID polling (`010C1`, `010D1`, `01111`, `01051`, `ATRV`), peak RPM tracking, and 2-frame gear smoothing.
3. `OBDManager+Simulation.swift` — 20 Hz mock acceleration simulator for testing in Xcode Simulator without bike hardware.
4. `OBDManager+Logging.swift` — 10 Hz ride recording controls (`startRecording()` / `stopRecording()`).
5. `TelemetryCSVLogger.swift` — Buffered ISO-8601 CSV writer saving to the app's Documents directory.
6. `TelemetryDashboardView.swift` — Dark-mode SwiftUI tachometer dashboard with shift-light alert (8,000+ RPM), gear badge, metrics strip, `#if DEBUG` simulator toggle, and `ShareLink` CSV export.

## Required `Info.plist` Keys
Add the following keys to the iOS app target's `Info.plist`:

```xml
<key>NSBluetoothAlwaysUsageDescription</key>
<string>Connects to the BLE OBD-II adapter on your motorcycle to read live engine telemetry.</string>
<key>UIFileSharingEnabled</key>
<true/>
<key>LSSupportsOpeningDocumentsInPlace</key>
<true/>
```

## Hardware Target
- **Motorcycle:** Royal Enfield Himalayan 450 (Red 6-pin Euro 5 / BS6 diagnostic port under seat + 6-pin Euro 5 to 16-pin OBD-II female adapter).
- **Adapter:** Vgate iCar Pro 2S (BLE 5.2, advertises as `IOS-Vlink`).
- **GATT UUIDs:** Service `18F0`, Notify `2AF0`, Write `2AF1`.

## Integration Steps for Antigravity Agent
1. Copy `OBDTelemetry/` into the project's Sources directory and register all 6 `.swift` files in the `.xcodeproj` (or Swift Package target).
2. Add the 3 `Info.plist` keys listed above if not already present.
3. Instantiate `@StateObject private var obdManager = OBDManager()` at the app root (or inject it as an `@EnvironmentObject` / shared service).
4. Wire `TelemetryDashboardView(obd: obdManager)` into the main navigation / OBD telemetry tab or menu option.
5. Verify the project builds cleanly for iOS 17+ (`swift build` / `xcodebuild`) and confirm `#if DEBUG` simulator mode toggles properly.
