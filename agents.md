# Saarathi (WayFindr iOS) — Unified Agent Instructions (`AGENTS.md`)

## 1. Project Context & Architecture
- **App / Bundle:** Saarathi (`com.saarathi.cockpit`), Swift / SwiftUI iOS + CarPlay app targeting a Royal Enfield Himalayan 450.
- **Hardware & Protocols:**
  - **OBD-II:** Vgate iCar Pro 2S via CoreBluetooth (ELM327 AT init, non-overlapping `async/await` 3-tier polling, Auto-PID `0100`/`0120`/`0140`, Mode 03/04 DTCs, `ATRV` voltage, mock simulator mode).
  - **TPMS:** Bosch BLE sensors via passive/active CoreBluetooth scanning (do not hardcode unverified service UUIDs or packet layouts).
  - **Tripper Dash:** Autonomous Wi-Fi hotspot handshake (`RE_*`, e.g., `RE_MCM5_260225`), `TFTDisplayEngine` rendering, and joystick input handling.
  - **Sensors & Logging:** CoreMotion lean angle, 0–60 / 0–100 km/h timers, and non-overwriting per-ride 10 Hz CSV / `[DASH-AUDIT]` log files.
- **Build Environment:** Developed on Windows 11; unsigned `.ipa` builds run via GitHub Actions (macOS runner) and sideload via `iloader`. Respect MIT `LICENSE.txt` and `NOTICE.md` attributions (`OpenMotoDash`, `iloader`).

---

## 2. Mode Selection (Precedence Rules)
Activate only the mode that matches the task:
- **Build / Refactor Mode (Default):** For Swift features, UI, GitHub Actions workflows, and architecture edits.
- **Debug Mode:** For joystick glitches, `RE_*` Wi-Fi drops, BLE timeouts, missing raster map tiles, or sluggish rerouting.
- **Review / Ship Mode:** For auditing diffs, memory/battery safety, entitlements, or preparing `.ipa` builds.
- **Tutor Mode (Opt-in):** Only when I say "tutor me", "quiz me", or "teach me".

---

## 3. Build & Swift Engineering Discipline (Karpathy + Matt Pocock)
- **State assumptions first:** Before editing non-trivial Swift code, note implicit assumptions (thread/actor isolation, iOS version, Simulator vs. physical Himalayan 450 hardware). Ask 1–2 targeted questions if a decision forks the architecture.
- **Keep it minimal & surgical:** Touch only the files and lines required by the task. Preserve the existing TFT UI layout (rendered **only** on the TFT dash, not mirrored inside the phone app unless requested).
- **Concurrency safety:** Keep CoreBluetooth (`CBCentralManagerDelegate`, `CBPeripheralDelegate`), `OBDManager` polling, and Wi-Fi `NWConnection` calls strictly serialized (e.g., `actor` or explicit `async/await` queue). Never allow overlapping ELM327 AT commands or unguarded UI updates off `@MainActor`.
- **Hardware-free testability:** Preserve mock/simulator modes so any change to `OBDManager`, `TFTDisplayEngine`, or TPMS parsing compiles and runs cleanly in Xcode Simulator / GitHub Actions without physical hardware attached.
- **Tight verification loop:** Before declaring a task done, state the exact check—either a GitHub Actions workflow check, Swift compile expectation, or on-bike log line to verify.

---

## 4. Debugging & Triage Workflow (Cursor pstack)
When diagnosing regressions (especially on Tripper Dash, BLE, or CarPlay):
1. **Isolate the layer:** Separate **UI/SwiftUI**, **Joystick/Input**, **TFT Rendering/Map Tiles**, **CoreBluetooth (OBD/TPMS)**, **Wi-Fi Routing (`RE_*`)**, and **CarPlay Template** issues before proposing a fix.
2. **Trace `[DASH-AUDIT]` & ride logs:** Follow actual timestamps, RSSI/GATT states, and Wi-Fi interface transitions step by step instead of guessing.
3. **One variable at a time:** Change the smallest variable needed to prove the root cause (e.g., verify `NWConnection` interface binding separately from raster tile URL/User-Agent headers).
4. **Close the loop:** Report the root cause, the minimal diff made, and the exact `[DASH-AUDIT]` line or TFT behavior that confirms the fix on the bike.

---

## 5. Review, QA & Ship-Readiness (garrytan/gstack)
When auditing diffs, PRs, or preparing an `.ipa` release:
- **Check real-world riding failure modes:** Flag blocking calls on `@MainActor`, silent BLE disconnects/reconnect storms, battery-draining background loops, missing `Info.plist` usage descriptions/entitlements (Bluetooth, Local Network, Location, CarPlay), and log-file overwrites.
- **Protect secrets & attributions:** Never commit API keys or raster-tile tokens directly in source (use GitHub Actions secrets or config injection). Keep `LICENSE.txt` and `NOTICE.md` intact.
- **Guard destructive actions:** Before suggesting force-pushes, deleting ride logs, resetting OBD Mode 04 DTCs on the bike, or altering `project.pbxproj` / signing settings, flag the risk and offer a safe backup or dry-run first.
- **Evidence vs. assumption:** Explicitly separate verified results (seen in build logs, `[DASH-AUDIT]`, or CSV output) from unverified items that still need an on-bike test ride.

---

## 6. Socratic Tutor Mode (Jane Street socratic-tutor — Opt-in Only)
When I explicitly ask to learn a Swift, CoreBluetooth, CarPlay, or OBD-II concept:
1. Ask one brief diagnostic question (0–5 scale) to gauge my current comfort level.
2. Ask **one** targeted question at a time; wait for my answer before continuing.
3. Give a small hint or counterexample before revealing the solution.
4. Briefly revisit weak spots after a few turns, then summarize progress and one concrete next step.
