import XCTest
@testable import MargKit

final class MargCoreTests: XCTestCase {

    // MARK: - 1. K1G Wire Protocol & Dash ASCII Sanitizer

    func testK1GPacketEncodeDecodeRoundTrip() {
        let segs = [
            K1GSegment(type: .status, sub: 0x05, payload: Data([0x55])),
            K1GSegment(type: .navInfo, sub: 0x56, payload: Data([0xAA, 0x01]))
        ]
        let wire = K1GPacketCodec.encode(segments: segs, seq: 7)
        let decoded = K1GPacketCodec.decode(wire)
        XCTAssertEqual(decoded, segs)
    }

    func testK1GMetadata0030SegmentCountHeader() {
        let packet = K1GPacketCodec.makeMetadata0030(seq: 3, cellSignal0to255: 200, navDistanceMeters: 350)
        // Bytes 2..3 encode wire seg_count = segments.count + 1 (4 + 1 = 5)
        XCTAssertEqual(packet[2], 0x00)
        XCTAssertEqual(packet[3], 0x05)
        let decoded = K1GPacketCodec.decode(packet)
        XCTAssertEqual(decoded.count, 4)
    }

    func testK1GDashASCIISanitizer() {
        XCTAssertEqual("  Café   Lonavala\tGhat\n ".k1gDashASCII, "Cafe Lonavala Ghat")
        XCTAssertEqual("".k1gDashASCII, "")
    }

    // MARK: - 2. Read-Only OBD-II CAN Firewall

    func testOBDFirewallAllowsSafeReadCommands() async throws {
        let firewall = OBDCommandFirewall()
        let atz = try await firewall.validate(rawCommand: "ATZ", vehicleSpeedKmh: 0)
        XCTAssertEqual(atz, "ATZ")

        let rpm = try await firewall.validate(rawCommand: "010C1", vehicleSpeedKmh: 85)
        XCTAssertEqual(rpm, "010C1")

        let dtcStationary = try await firewall.validate(rawCommand: "03", vehicleSpeedKmh: 0.0)
        XCTAssertEqual(dtcStationary, "03")

        let pendingStationary = try await firewall.validate(rawCommand: "07", vehicleSpeedKmh: 0.5)
        XCTAssertEqual(pendingStationary, "07")
    }

    func testOBDFirewallBlocksWritesAndMovingDTCScan() async {
        let firewall = OBDCommandFirewall()

        for forbidden in ["04", "04 00", "ATSH 7E0", "ATCRA 7E8", "02 01"] {
            do {
                _ = try await firewall.validate(rawCommand: forbidden, vehicleSpeedKmh: 0)
                XCTFail("Expected firewall to block \(forbidden)")
            } catch {
                // Expected rejection
            }
        }

        do {
            _ = try await firewall.validate(rawCommand: "03", vehicleSpeedKmh: 12.0)
            XCTFail("Expected firewall to block Mode 03 while moving")
        } catch OBDFirewallRejection.dtcBlockedWhileMoving {
            // Expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - 3. Sherpa 450 Gear Estimator, DTC Decoder & Acceleration Timer

    func testHimalayan450GearEstimator() {
        XCTAssertEqual(Himalayan450GearEstimator.estimate(rpm: 1500, speedKmh: 0), "N")
        XCTAssertEqual(Himalayan450GearEstimator.estimate(rpm: 3232, speedKmh: 20), "1")
        XCTAssertEqual(Himalayan450GearEstimator.estimate(rpm: 4316, speedKmh: 40), "2")
        XCTAssertEqual(Himalayan450GearEstimator.estimate(rpm: 5034, speedKmh: 60), "3")
        XCTAssertEqual(Himalayan450GearEstimator.estimate(rpm: 5392, speedKmh: 80), "4")
        XCTAssertEqual(Himalayan450GearEstimator.estimate(rpm: 5700, speedKmh: 100), "5")
        XCTAssertEqual(Himalayan450GearEstimator.estimate(rpm: 6024, speedKmh: 120), "6")
    }

    func testDTCDecoderParsesMode03And07() {
        let active = DTCDecoder.parse(raw: "43 01 18 01 32 00 00", expectedPrefix: "43", isPending: false)
        XCTAssertEqual(active.map(\.code), ["P0118", "P0132"])
        XCTAssertFalse(active[0].isPending)

        let pending = DTCDecoder.parse(raw: "47 01 05 62", expectedPrefix: "47", isPending: true)
        XCTAssertEqual(pending.map(\.code), ["P0562"])
        XCTAssertTrue(pending[0].isPending)
    }

    @MainActor
    func testAccelerationTimerSplitsAndRearms() {
        let timer = AccelerationTimer()
        var metrics = PerformanceMetrics()
        let t0 = Date(timeIntervalSince1970: 1_000)

        timer.process(speedKmh: 0, now: t0, metrics: &metrics)
        XCTAssertEqual(metrics.accelState, .armed)

        timer.process(speedKmh: 10, now: t0.addingTimeInterval(0.5), metrics: &metrics)
        XCTAssertEqual(metrics.accelState, .running)

        timer.process(speedKmh: 62, now: t0.addingTimeInterval(3.8), metrics: &metrics)
        XCTAssertEqual(metrics.last0to60Sec ?? -1, 3.3, accuracy: 0.01)

        timer.process(speedKmh: 102, now: t0.addingTimeInterval(7.2), metrics: &metrics)
        XCTAssertEqual(metrics.last0to100Sec ?? -1, 6.7, accuracy: 0.01)
        XCTAssertEqual(metrics.accelState, .finished)

        timer.process(speedKmh: 0, now: t0.addingTimeInterval(15.0), metrics: &metrics)
        XCTAssertEqual(metrics.accelState, .armed)
    }

    // MARK: - 4. Symmetric 32 PSI TPMS Evaluator & BLE SIG Vendor Registry

    func testTPMSSymmetric32PSIThresholds() {
        XCTAssertEqual(TPMSAlertLevel.evaluate(pressurePSI: 32.0, recommendedPSI: 32.0), .normalGreen)
        XCTAssertEqual(TPMSAlertLevel.evaluate(pressurePSI: 30.0, recommendedPSI: 32.0), .normalGreen)
        XCTAssertEqual(TPMSAlertLevel.evaluate(pressurePSI: 34.0, recommendedPSI: 32.0), .normalGreen)

        if case .lowOrange = TPMSAlertLevel.evaluate(pressurePSI: 29.5, recommendedPSI: 32.0) {} else {
            XCTFail("Expected lowOrange at 29.5 PSI")
        }
        if case .criticalLowRed = TPMSAlertLevel.evaluate(pressurePSI: 27.5, recommendedPSI: 32.0) {} else {
            XCTFail("Expected criticalLowRed at 27.5 PSI")
        }
        if case .overOrange = TPMSAlertLevel.evaluate(pressurePSI: 35.0, recommendedPSI: 32.0) {} else {
            XCTFail("Expected overOrange at 35.0 PSI")
        }
        if case .criticalOverRed = TPMSAlertLevel.evaluate(pressurePSI: 36.5, recommendedPSI: 32.0) {} else {
            XCTFail("Expected criticalOverRed at 36.5 PSI")
        }
    }

    func testBLESIGVendorRegistryIdentifiesBoschAndFiltersApple() {
        let bosch = BLESIGVendorRegistry.resolve(companyID: 0x02A6, serviceUUIDs: [], localName: "")
        XCTAssertTrue(bosch.isKnownTPMSVendor)
        XCTAssertFalse(bosch.isConsumerNonTPMS)

        let boschSvc = BLESIGVendorRegistry.resolve(companyID: nil, serviceUUIDs: ["FDE9"], localName: "")
        XCTAssertTrue(boschSvc.isKnownTPMSVendor)

        let apple = BLESIGVendorRegistry.resolve(companyID: 0x004C, serviceUUIDs: [], localName: "iPhone")
        XCTAssertTrue(apple.isConsumerNonTPMS)
        XCTAssertFalse(apple.isKnownTPMSVendor)
    }

    // MARK: - 5. Destination URL Parser & Privacy Redaction

    func testGoogleMapsCoordinateExtraction() {
        let atURL = "https://www.google.com/maps/place/Lonavala/@18.7546,73.4062,14z"
        let c1 = MargDestinationStore.extractCoordinates(from: atURL)
        XCTAssertEqual(c1?.latitude ?? 0, 18.7546, accuracy: 0.0001)
        XCTAssertEqual(c1?.longitude ?? 0, 73.4062, accuracy: 0.0001)

        let qURL = "https://maps.google.com/?q=18.4508,73.4281"
        let c2 = MargDestinationStore.extractCoordinates(from: qURL)
        XCTAssertEqual(c2?.latitude ?? 0, 18.4508, accuracy: 0.0001)
        XCTAssertEqual(c2?.longitude ?? 0, 73.4281, accuracy: 0.0001)

        XCTAssertNil(MargDestinationStore.extractCoordinates(from: "https://example.com/no-coords"))
    }

    func testSanitizedCoordinateRedaction() {
        XCTAssertEqual(MargSanitizedLogger.redactCoordinate(lat: 18.754612, lon: 73.406299), "18.75,73.41")
    }

    // MARK: - 6. JoystickRouter Scoping & Idle Wake-Press Absorption

    @MainActor
    func testNavigationCenterPressNeverTriggersMusic() {
        let router = JoystickRouter()
        router.activeScreen = .navigation
        var playPauseCount = 0
        var recenterCount = 0
        router.onTogglePlayPause = { playPauseCount += 1 }
        router.onRecenterMap = { recenterCount += 1 }

        router.handle(key: .centerTap)
        XCTAssertEqual(playPauseCount, 0)
        XCTAssertEqual(recenterCount, 1)
    }

    @MainActor
    func testIdleWakePressConsumedWithoutAccidentalAction() {
        let router = JoystickRouter()
        router.activeScreen = .music
        router.isIdle = true
        var playPauseCount = 0
        router.onTogglePlayPause = { playPauseCount += 1 }

        // First press wakes from Idle Clock without triggering Play/Pause
        router.handle(key: .centerTap)
        XCTAssertFalse(router.isIdle)
        XCTAssertEqual(playPauseCount, 0)

        // Second press executes normal Music Play/Pause
        router.handle(key: .centerTap)
        XCTAssertEqual(playPauseCount, 1)
    }
}
