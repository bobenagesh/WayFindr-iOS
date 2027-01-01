import CoreLocation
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

    func testMapLinkCoordinateExtraction() {
        let atURL = "https://maps.example.com/place/Lonavala/@18.7546,73.4062,14z"
        let c1 = MargDestinationStore.extractCoordinates(from: atURL)
        XCTAssertEqual(c1?.latitude ?? 0, 18.7546, accuracy: 0.0001)
        XCTAssertEqual(c1?.longitude ?? 0, 73.4062, accuracy: 0.0001)

        let qURL = "https://maps.example.com/?q=18.4508,73.4281"
        let c2 = MargDestinationStore.extractCoordinates(from: qURL)
        XCTAssertEqual(c2?.latitude ?? 0, 18.4508, accuracy: 0.0001)
        XCTAssertEqual(c2?.longitude ?? 0, 73.4281, accuracy: 0.0001)

        XCTAssertNil(MargDestinationStore.extractCoordinates(from: "https://example.com/no-coords"))
    }

    func testSanitizedCoordinateRedaction() {
        XCTAssertEqual(MargSanitizedLogger.redactCoordinate(lat: 18.754612, lon: 73.406299), "18.75,73.41")
    }

    // MARK: - 6. Root Menu FSM (2x3 Grid), Joystick Wrap-Around & Idle Overlay

    @MainActor
    func testNavigationCenterPressNeverTriggersMusic() {
        let router = JoystickRouter()
        router.selectScreen(.navigation)
        var playPauseCount = 0
        var recenterCount = 0
        var exitRouteCount = 0
        router.onTogglePlayPause = { playPauseCount += 1 }
        router.onRecenterMap = { recenterCount += 1 }
        router.onExitNavigationToMenu = {
            exitRouteCount += 1
            router.returnToMenu(selecting: .navigation)
        }

        // Right recenters map
        router.handle(key: .right)
        XCTAssertEqual(recenterCount, 1)
        XCTAssertEqual(playPauseCount, 0)

        // Center press exits current navigation route back to .menu (never triggers Music)
        router.handle(key: .centerTap)
        XCTAssertEqual(playPauseCount, 0)
        XCTAssertEqual(exitRouteCount, 1)
        XCTAssertEqual(router.rootScreen, .menu(selectedIndex: 0))
    }

    @MainActor
    func testRootMenu2x3FocusWrapAroundAndExitNavigation() {
        let router = JoystickRouter()
        // Cold launch defaults directly to .menu(selectedIndex: 0)
        XCTAssertEqual(router.rootScreen, .menu(selectedIndex: 0))
        XCTAssertTrue(router.isMenuDrawerOpen)

        // Wrap-around LEFT from 0 -> 5 (TPMS)
        router.handle(key: .left)
        XCTAssertEqual(router.rootScreen, .menu(selectedIndex: 5))

        // Wrap-around RIGHT from 5 -> 0 (Navigation)
        router.handle(key: .right)
        XCTAssertEqual(router.rootScreen, .menu(selectedIndex: 0))

        // DOWN moves 0 -> 3 (Weather), UP wraps 3 -> 0
        router.handle(key: .down)
        XCTAssertEqual(router.rootScreen, .menu(selectedIndex: 3))
        router.handle(key: .up)
        XCTAssertEqual(router.rootScreen, .menu(selectedIndex: 0))

        // CENTER opens selected tile (.navigation)
        router.handle(key: .centerTap)
        XCTAssertEqual(router.rootScreen, .navigation)
        XCTAssertFalse(router.isMenuDrawerOpen)

        // HOME from .navigation triggers centralized exit callback
        var exitCalled = 0
        router.onExitNavigationToMenu = {
            exitCalled += 1
            router.returnToMenu(selecting: .navigation)
        }
        router.handle(key: .homeButton)
        XCTAssertEqual(exitCalled, 1)
        XCTAssertEqual(router.rootScreen, .menu(selectedIndex: 0))
    }

    @MainActor
    func testIdleTimerDoesNotResetOnTicksAndWakePressRevealsMenu() {
        let router = JoystickRouter()
        router.idleTimeoutSeconds = 30.0
        let t0 = Date(timeIntervalSince1970: 10_000)
        router.recordUserInteraction(now: t0)

        // Suppressed while navigating or moving fast — without resetting lastUserInputAt
        router.isNavigatingProvider = { true }
        router.evaluateIdleTransition(now: t0.addingTimeInterval(40))
        XCTAssertFalse(router.isIdleOverlayVisible)

        router.isNavigatingProvider = { false }
        router.isMovingFastProvider = { true }
        router.evaluateIdleTransition(now: t0.addingTimeInterval(45))
        XCTAssertFalse(router.isIdleOverlayVisible)

        // Once stationary and not navigating, original elapsed time still triggers idle
        router.isMovingFastProvider = { false }
        router.evaluateIdleTransition(now: t0.addingTimeInterval(50))
        XCTAssertTrue(router.isIdleOverlayVisible)

        // First joystick press wakes from idle, consumes the press, and reveals .menu without opening a tile
        var playPauseCount = 0
        router.onTogglePlayPause = { playPauseCount += 1 }
        router.handle(key: .centerTap)
        XCTAssertFalse(router.isIdleOverlayVisible)
        XCTAssertEqual(router.rootScreen, .menu(selectedIndex: 0))
        XCTAssertEqual(playPauseCount, 0)
    }

    @MainActor
    func testDashTelemetryParsesClusterClockAndUnitPreferences() {
        let store = DashTelemetryStore()
        // Live Himalayan 450 frames: 03 08 = AA (12h), 03 03 = 55 (Metric)
        store.ingestSegments([
            K1GSegment(type: 0x03, sub: 0x08, payload: Data([0xAA])),
            K1GSegment(type: 0x03, sub: 0x03, payload: Data([0x55]))
        ])
        XCTAssertTrue(store.telemetry.use12HourClock)
        XCTAssertTrue(store.telemetry.useMetricUnits)

        // Toggle to 24h & Imperial
        store.ingestSegments([
            K1GSegment(type: 0x03, sub: 0x08, payload: Data([0x55])),
            K1GSegment(type: 0x03, sub: 0x03, payload: Data([0xAA]))
        ])
        XCTAssertFalse(store.telemetry.use12HourClock)
        XCTAssertFalse(store.telemetry.useMetricUnits)
    }

    // MARK: - 7. ETA Math, Heading Wrap-Around, Heading-Up Projection & Reroute Guards

    func testETAMathMatches12hAnd24hWithoutDoubleCounting() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let start = cal.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 16, minute: 1))!

        // 16:01 + 52 min = 16:53 (24h) / 04:53 (12h) — never 17:45
        XCTAssertEqual(NavigationCoordinator.formatETA(from: start, remainingSeconds: 52 * 60, use12Hour: false, calendar: cal), "16:53")
        XCTAssertEqual(NavigationCoordinator.formatETA(from: start, remainingSeconds: 52 * 60, use12Hour: true, calendar: cal), "04:53")
    }

    func testShortestArcHeadingCrossesNorthWithoutSpinningBackward() {
        let cw = NavigationCoordinator.shortestArcHeading(current: 355.0, target: 5.0, alpha: 0.35)
        XCTAssertEqual(cw, 358.5, accuracy: 0.01)

        let ccw = NavigationCoordinator.shortestArcHeading(current: 5.0, target: 355.0, alpha: 0.35)
        XCTAssertEqual(ccw, 1.5, accuracy: 0.01)
    }

    func testHeadingUpProjectionSignWhenFacingEast() {
        let rider = MargCoordinate(latitude: 18.5200, longitude: 73.8500)
        let anchor = CGPoint(x: 263, y: 206)

        let eastPoint = MargCoordinate(latitude: 18.5200, longitude: 73.8510)
        let pEast = TFTDisplayEngine.projectHeadingUp(
            coord: eastPoint, rider: rider, headingDegrees: 90.0, anchor: anchor, metersPerPx: 2.0
        )
        XCTAssertEqual(pEast.x, anchor.x, accuracy: 0.5)
        XCTAssertLessThan(pEast.y, anchor.y - 30)

        let southPoint = MargCoordinate(latitude: 18.5190, longitude: 73.8500)
        let pSouth = TFTDisplayEngine.projectHeadingUp(
            coord: southPoint, rider: rider, headingDegrees: 90.0, anchor: anchor, metersPerPx: 2.0
        )
        XCTAssertGreaterThan(pSouth.x, anchor.x + 30)
        XCTAssertEqual(pSouth.y, anchor.y, accuracy: 0.5)
    }

    func testValhallaPolyline6Decoder() {
        let coords = OSRMAndOpenFreeMapProvider.decodePolyline6("_izlhA~rlgdF")
        XCTAssertEqual(coords.count, 1)
        XCTAssertEqual(coords[0].latitude, 38.5, accuracy: 0.0001)
        XCTAssertEqual(coords[0].longitude, -120.2, accuracy: 0.0001)
    }

    @MainActor
    func testRerouteStaleRequestRejectedAndErrorPreservesValidRoute() {
        XCTAssertTrue(NavigationCoordinator.shouldAcceptReroute(requestID: 5, latestRequestID: 5))
        XCTAssertFalse(NavigationCoordinator.shouldAcceptReroute(requestID: 4, latestRequestID: 5))

        let nav = NavigationCoordinator()
        let dest = MargSavedDestination(name: "Lonavala", latitude: 18.7546, longitude: 73.4062)
        let validRoute = MargRoutePlan(
            destination: dest,
            totalDistanceMeters: 42_000,
            expectedTravelTimeSeconds: 3_000,
            steps: [MargRouteStep(instruction: "Continue on NH 48", distanceMeters: 42_000, maneuver: .straight, coordinate: dest.coordinate)],
            polyline: [MargCoordinate(latitude: 18.52, longitude: 73.85), dest.coordinate],
            providerName: "Valhalla Motorcycle"
        )
        // Initial requestID is 0; applying validRoute succeeds
        XCTAssertTrue(nav.applyRerouteResult(validRoute, requestID: 0))
        XCTAssertEqual(nav.activeRoute?.totalDistanceMeters, 42_000)

        // Failed reroute (nil) must preserve activeRoute — never overwrite with 5 km straight line
        XCTAssertFalse(nav.applyRerouteResult(nil, requestID: 0))
        XCTAssertEqual(nav.activeRoute?.totalDistanceMeters, 42_000)

        // Stale requestID must be rejected
        XCTAssertFalse(nav.applyRerouteResult(validRoute, requestID: 999))
    }

    // MARK: - 8. Always-On Ride Logger & Secret Redaction

    func testDashAuditLoggerUniqueCollisionSuffixesAndSecretRedaction() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("saarathi-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let u1 = DashAuditLogger.uniqueFileURL(in: tmpDir, baseName: "saarathi-ride-2026-12-31_16-00-00-abcd", ext: "txt")
        XCTAssertEqual(u1.lastPathComponent, "saarathi-ride-2026-12-31_16-00-00-abcd.txt")
        FileManager.default.createFile(atPath: u1.path, contents: Data())

        let u2 = DashAuditLogger.uniqueFileURL(in: tmpDir, baseName: "saarathi-ride-2026-12-31_16-00-00-abcd", ext: "txt")
        XCTAssertEqual(u2.lastPathComponent, "saarathi-ride-2026-12-31_16-00-00-abcd-01.txt")
        FileManager.default.createFile(atPath: u2.path, contents: Data())

        let u3 = DashAuditLogger.uniqueFileURL(in: tmpDir, baseName: "saarathi-ride-2026-12-31_16-00-00-abcd", ext: "txt")
        XCTAssertEqual(u3.lastPathComponent, "saarathi-ride-2026-12-31_16-00-00-abcd-02.txt")

        let sample = "GET https://basemaps.cartocdn.com/x.png?key=SecretKey123&api_key=ApiVal456&access_token=Tok789"
        let redacted = DashAuditLogger.shared.redactSecrets(in: sample)
        XCTAssertFalse(redacted.contains("SecretKey123"))
        XCTAssertFalse(redacted.contains("ApiVal456"))
        XCTAssertFalse(redacted.contains("Tok789"))
        XCTAssertTrue(redacted.contains("key=REDACTED"))
        XCTAssertTrue(redacted.contains("api_key=REDACTED"))
        XCTAssertTrue(redacted.contains("access_token=REDACTED"))
    }

    // MARK: - 9. CellularHTTPClient HTTP/1.1 Parser

    func testCellularHTTPClientEvaluatesContentLengthChunked304AndEOF() {
        // Content-Length
        let clRaw = Data("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello".utf8)
        if case .complete(let status, _, let body) = CellularHTTPClient.evaluateHTTPBuffer(clRaw, eof: false) {
            XCTAssertEqual(status, 200)
            XCTAssertEqual(String(data: body, encoding: .utf8), "hello")
        } else {
            XCTFail("Expected complete Content-Length response")
        }

        // Transfer-Encoding: chunked
        let chunkedRaw = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n".utf8)
        if case .complete(let status, _, let body) = CellularHTTPClient.evaluateHTTPBuffer(chunkedRaw, eof: false) {
            XCTAssertEqual(status, 200)
            XCTAssertEqual(String(data: body, encoding: .utf8), "hello world")
        } else {
            XCTFail("Expected complete chunked response")
        }

        // 304 Not Modified (no body)
        let notModRaw = Data("HTTP/1.1 304 Not Modified\r\nETag: \"abc\"\r\n\r\n".utf8)
        if case .complete(let status, let headers, let body) = CellularHTTPClient.evaluateHTTPBuffer(notModRaw, eof: false) {
            XCTAssertEqual(status, 304)
            XCTAssertEqual(headers["etag"], "\"abc\"")
            XCTAssertTrue(body.isEmpty)
        } else {
            XCTFail("Expected complete 304 response")
        }

        // EOF-delimited body (no Content-Length)
        let eofRaw = Data("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\npayload".utf8)
        XCTAssertEqual(CellularHTTPClient.evaluateHTTPBuffer(eofRaw, eof: false), .needMore)
        if case .complete(let status, _, let body) = CellularHTTPClient.evaluateHTTPBuffer(eofRaw, eof: true) {
            XCTAssertEqual(status, 200)
            XCTAssertEqual(String(data: body, encoding: .utf8), "payload")
        } else {
            XCTFail("Expected complete EOF response")
        }
    }

    // MARK: - 10. Free-Only Basemap Policies, OSM Compliance & MapKit Geometry

    func testBasemapPoliciesAndTileURLPlaceholderRejection() {
        for carto in [DashBasemapKind.cartoDark, .cartoVoyager, .cartoLight] {
            XCTAssertTrue(carto.policy.usesCellularNWConnection)
            XCTAssertTrue(carto.policy.allowsDiskCache)
            XCTAssertTrue(carto.policy.allowsRoutePrefetch)
            XCTAssertEqual(carto.policy.maxZoom, 20)
        }

        XCTAssertTrue(DashBasemapKind.osmStandard.policy.usesCellularNWConnection)
        XCTAssertTrue(DashBasemapKind.osmStandard.policy.allowsDiskCache)
        XCTAssertFalse(DashBasemapKind.osmStandard.policy.allowsRoutePrefetch)
        XCTAssertTrue(DashBasemapKind.osmStandard.policy.respectsHTTPCacheMetadata)
        XCTAssertEqual(DashBasemapKind.osmStandard.policy.maxZoom, 19)

        for mk in [DashBasemapKind.appleMapKitDark, .appleMapKitLight] {
            XCTAssertFalse(mk.policy.usesCellularNWConnection)
            XCTAssertFalse(mk.policy.allowsDiskCache)
            XCTAssertFalse(mk.policy.allowsRoutePrefetch)
        }

        XCTAssertNil(MapTileConfig.tileURL(for: .cartoDark, z: 14, x: 11534, y: 7382, apiKeyOverride: ""))
        XCTAssertNil(MapTileConfig.tileURL(for: .cartoDark, z: 14, x: 11534, y: 7382, apiKeyOverride: "$(MAP_TILE_API_KEY)"))
        XCTAssertEqual(
            MapTileConfig.tileURL(for: .cartoDark, z: 14, x: 11534, y: 7382, apiKeyOverride: "  AbC123xYz \n")?.absoluteString,
            "https://basemaps.cartocdn.com/rastertiles/dark_all/14/11534/7382.png?key=AbC123xYz"
        )
        XCTAssertEqual(
            MapTileConfig.tileURL(for: .osmStandard, z: 14, x: 11534, y: 7382)?.absoluteString,
            "https://tile.openstreetmap.org/14/11534/7382.png"
        )
    }

    func testOSMUserAgentCacheMetadataAndCancelAllGeneration() {
        let ua = OSMConfig.userAgent
        XCTAssertTrue(ua.contains("https://github.com/bobenagesh/WayFindr-iOS"))
        XCTAssertFalse(ua.contains("@"))
        XCTAssertFalse(ua.contains("Mozilla"))
        XCTAssertFalse(ua.contains("Chrome"))
        XCTAssertFalse(ua.contains("Safari"))

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let metaMaxAge = TileCacheMetadata.parse(headers: ["cache-control": "public, max-age=3600", "etag": "\"v1\""], now: now)
        XCTAssertEqual(metaMaxAge.expiresAt.timeIntervalSince(now), 3600, accuracy: 1.0)
        XCTAssertEqual(metaMaxAge.etag, "\"v1\"")

        let metaExpires = TileCacheMetadata.parse(headers: ["expires": "Wed, 15 Nov 2023 00:00:00 GMT"], now: now)
        XCTAssertGreaterThan(metaExpires.expiresAt, now)

        let metaFallback = TileCacheMetadata.parse(headers: [:], now: now)
        XCTAssertEqual(metaFallback.expiresAt.timeIntervalSince(now), 7 * 24 * 3600, accuracy: 1.0)

        let fetcher = CellularTileFetcher()
        let g0 = fetcher.currentGeneration
        fetcher.cancelAll()
        XCTAssertGreaterThan(fetcher.currentGeneration, g0)
    }

    func testMapKitSnapshotSquareSizeAndCornerVisibilityAcrossHeadings() {
        let side = MapKitDashSnapshotProvider.requiredSquareSizePt(
            canvasSize: CGSize(width: 526, height: 300),
            anchor: CGPoint(x: 263, y: 195)
        )
        XCTAssertGreaterThanOrEqual(side, 660)

        let report = MapKitDashSnapshotProvider.cornerVisibilityReport(
            squareSizePt: side,
            canvasSize: CGSize(width: 526, height: 300),
            anchor: CGPoint(x: 263, y: 195)
        )
        XCTAssertEqual(report.count, 5) // 0°, 45°, 90°, 180°, 270°
        for entry in report {
            XCTAssertEqual(entry.cornersInCanvas, 0)
            XCTAssertEqual(entry.cornersInEstimatedBezel, 0)
        }

        // Assert drawn rect bounds cover all 4 canvas corners when rider == snap.center at hdg = 270°
        let center = CLLocationCoordinate2D(latitude: 18.9900, longitude: 73.1100)
        let anchor = CGPoint(x: 263, y: 195)
        let drawRect = MapKitDashSnapshotProvider.snapshotDrawRect(
            riderCoordinate: center,
            snapshotCenter: center,
            snapshotMetersPerPx: 3.0,
            targetMetersPerPx: 3.0,
            squarePt: side
        )
        XCTAssertEqual(drawRect.midX, 0, accuracy: 0.01)
        XCTAssertEqual(drawRect.midY, 0, accuracy: 0.01)
        XCTAssertEqual(drawRect.width, side, accuracy: 0.01)
        XCTAssertEqual(drawRect.height, side, accuracy: 0.01)

        // Transform each canvas corner into snapshot local space at hdg = 270° (inverse of rotate(-270°))
        let invRad = 270.0 * .pi / 180.0
        let canvasCorners = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: 526, y: 0),
            CGPoint(x: 0, y: 300),
            CGPoint(x: 526, y: 300)
        ]
        for corner in canvasCorners {
            let dx = Double(corner.x - anchor.x)
            let dy = Double(corner.y - anchor.y)
            let localPt = CGPoint(
                x: dx * cos(invRad) - dy * sin(invRad),
                y: dx * sin(invRad) + dy * cos(invRad)
            )
            XCTAssertTrue(drawRect.contains(localPt), "Snapshot rect must cover canvas corner \(corner) at hdg=270°")
        }
    }

    func testAccuracyAwareOffRouteThresholdAndIdleSpeedDismissalAndAnchoredRedaction() {
        XCTAssertEqual(NavigationCoordinator.offRouteThresholdMeters(horizontalAccuracy: 10), 40.0, accuracy: 0.01)
        XCTAssertEqual(NavigationCoordinator.offRouteThresholdMeters(horizontalAccuracy: 14), 40.0, accuracy: 0.01)
        XCTAssertEqual(NavigationCoordinator.offRouteThresholdMeters(horizontalAccuracy: 20), 50.0, accuracy: 0.01)
        XCTAssertEqual(NavigationCoordinator.offRouteThresholdMeters(horizontalAccuracy: 35), 65.0, accuracy: 0.01)

        // Non-secret log fields like `key=center` must NOT be redacted while `?key=Secret` IS redacted
        let logLine = "state=woken_by_input key=center url=https://basemaps.cartocdn.com/x.png?key=SecretVal123"
        let cleaned = DashAuditLogger.shared.redactSecrets(in: logLine)
        XCTAssertTrue(cleaned.contains("key=center"))
        XCTAssertTrue(cleaned.contains("?key=REDACTED"))
        XCTAssertFalse(cleaned.contains("SecretVal123"))
    }

    @MainActor
    func testIdleOverlayAutoDismissesAfterTwoConsecutiveValidMovingFixes() {
        let router = JoystickRouter()
        router.isIdleOverlayVisible = true

        // Poor GPS accuracy does not dismiss
        router.handleMovementSample(speedMps: 3.0, horizontalAccuracy: 40.0)
        router.handleMovementSample(speedMps: 3.0, horizontalAccuracy: 40.0)
        XCTAssertTrue(router.isIdleOverlayVisible)

        // Single valid moving fix does not dismiss yet
        router.handleMovementSample(speedMps: 1.8, horizontalAccuracy: 12.0)
        XCTAssertTrue(router.isIdleOverlayVisible)

        // Second consecutive valid moving fix dismisses idle overlay
        router.handleMovementSample(speedMps: 2.4, horizontalAccuracy: 10.0)
        XCTAssertFalse(router.isIdleOverlayVisible)
    }

    @MainActor
    func test0x12And0x18ReturnToMenuFromEverySiblingScreen() {
        let router = JoystickRouter()
        let siblings: [(TripperDashScreen, Int)] = [
            (.music, 1), (.phone, 2), (.weather, 3), (.obd, 4), (.tpms, 5)
        ]
        for (screen, expectedIndex) in siblings {
            // 0x12 (LHS Home) returns to .menu(selectedIndex: expectedIndex)
            router.selectScreen(screen)
            router.handle(key: .homeButton, rawCode: 0x12)
            XCTAssertEqual(router.rootScreen, .menu(selectedIndex: expectedIndex), "0x12 must exit \(screen.rawValue) to menu(\(expectedIndex))")

            // 0x18 (Back/Exit) also returns to .menu(selectedIndex: expectedIndex)
            router.selectScreen(screen)
            router.handle(key: .centerTap, rawCode: 0x18)
            XCTAssertEqual(router.rootScreen, .menu(selectedIndex: expectedIndex), "0x18 must exit \(screen.rawValue) to menu(\(expectedIndex))")
        }
    }

    @MainActor
    func testPerSameKeyDebounceAllowsRapidDifferentKeysAndCoalescedMultiTLV() {
        let store = DashTelemetryStore()
        var events: [JoystickRawButtonEvent] = []
        store.onRawButtonEvent = { events.append($0) }

        let t0 = Date(timeIntervalSince1970: 20_000)
        // Coalesced multi-TLV packet: 0C 19 (unrelated) + 09 00 18 (button)
        let segs1 = [
            K1GSegment(type: 0x0C, sub: 0x19, payload: Data([0x01])),
            K1GSegment(type: 0x09, sub: 0x00, payload: Data([0x18]))
        ]
        let raw1 = K1GPacketCodec.encode(segments: segs1, seq: 1)
        store.ingestSegments(segs1, rawDatagram: raw1, now: t0)

        // Same key 20 ms later -> debounced duplicate (still emits raw event for audit log)
        store.ingestSegments([K1GSegment(type: 0x09, sub: 0x00, payload: Data([0x18]))], now: t0.addingTimeInterval(0.020))

        // Different key (0x0A) 65 ms after t0 -> MUST NOT be dropped
        store.ingestSegments([K1GSegment(type: 0x09, sub: 0x00, payload: Data([0x0A]))], now: t0.addingTimeInterval(0.065))

        // Unmapped code (0x7F) 124 ms after t0 -> emits raw event with mappedKey == nil
        store.ingestSegments([K1GSegment(type: 0x09, sub: 0x00, payload: Data([0x7F]))], now: t0.addingTimeInterval(0.124))

        XCTAssertEqual(events.count, 4)
        XCTAssertEqual(events[0].seq, 1)
        XCTAssertFalse(events[0].isDebouncedDuplicate)
        XCTAssertEqual(events[0].rawCode, 0x18)
        XCTAssertTrue(events[0].fullPktHex.contains("0C 19"))

        XCTAssertEqual(events[1].seq, 2)
        XCTAssertTrue(events[1].isDebouncedDuplicate)

        XCTAssertEqual(events[2].seq, 3)
        XCTAssertFalse(events[2].isDebouncedDuplicate)
        XCTAssertEqual(events[2].mappedKey, .left)

        XCTAssertEqual(events[3].seq, 4)
        XCTAssertNil(events[3].mappedKey)
    }

    func testMapKitBackgroundTimeoutBackoffAndForegroundReset() {
        let provider = MapKitDashSnapshotProvider(logHandler: { _ in })
        let t0 = Date(timeIntervalSince1970: 30_000)

        // First background timeout does not engage backoff yet
        XCTAssertFalse(provider.recordBackgroundTimeout(now: t0))
        XCTAssertFalse(provider.isBackingOff(now: t0.addingTimeInterval(1)))

        // Second consecutive background timeout engages 18 s backoff
        XCTAssertTrue(provider.recordBackgroundTimeout(now: t0.addingTimeInterval(6)))
        XCTAssertTrue(provider.isBackingOff(now: t0.addingTimeInterval(10)))
        XCTAssertFalse(provider.isBackingOff(now: t0.addingTimeInterval(25)))

        // Foreground activation resets backoff immediately
        provider.handleAppDidBecomeActive()
        XCTAssertFalse(provider.isBackingOff(now: t0.addingTimeInterval(10)))
    }

    @MainActor
    func testOemSafe0x18BackToMenuAnd0x05PrimaryActionsAndMusicMediaBarRelease() {
        let router = JoystickRouter()
        var playPauseCount = 0
        var phoneCallbackCount = 0
        var leavingMusicCount = 0
        var navExitCount = 0
        router.onTogglePlayPause = { playPauseCount += 1 }
        router.onPhoneCallBack = { _, _ in phoneCallbackCount += 1 }
        router.onLeavingMusic = { leavingMusicCount += 1 }
        router.onExitNavigationToMenu = {
            navExitCount += 1
            router.returnToMenu(selecting: .navigation)
        }

        // 1. 0x18 (Hold Menu) returns to .menu(selectedIndex:) from ALL 6 sibling screens
        let allSiblings: [(TripperDashScreen, Int)] = [
            (.navigation, 0), (.music, 1), (.phone, 2), (.weather, 3), (.obd, 4), (.tpms, 5)
        ]
        for (screen, idx) in allSiblings {
            router.selectScreen(screen)
            router.handle(key: .centerTap, rawCode: 0x18)
            XCTAssertEqual(router.rootScreen, .menu(selectedIndex: idx), "0x18 must exit \(screen.rawValue) to menu(\(idx))")
        }
        XCTAssertEqual(navExitCount, 1)
        XCTAssertEqual(leavingMusicCount, 1, "Leaving music -> .menu via 0x18 must trigger 05 17 AA release")

        // 2. 0x05 on Music triggers play/pause (NOT music_back_to_menu)
        router.selectScreen(.music)
        router.handle(key: .centerTap, rawCode: 0x05)
        XCTAssertEqual(router.rootScreen, .music)
        XCTAssertEqual(playPauseCount, 1)

        // 3. Leaving Music -> Idle also triggers 05 17 AA release
        let t0 = Date(timeIntervalSince1970: 50_000)
        router.idleTimeoutSeconds = 30.0
        router.recordUserInteraction(now: t0)
        router.evaluateIdleTransition(now: t0.addingTimeInterval(35.0))
        XCTAssertTrue(router.isIdleOverlayVisible)
        XCTAssertEqual(leavingMusicCount, 2, "Entering Idle from Music must trigger 05 17 AA release")
        router.isIdleOverlayVisible = false

        // 4. 0x05 on Phone exits ONLY when empty, and calls back when a row exists
        router.phoneListCountProvider = { _ in 0 }
        router.selectScreen(.phone)
        router.phoneSubTab = .recent
        router.handle(key: .centerTap, rawCode: 0x05)
        XCTAssertEqual(router.rootScreen, .menu(selectedIndex: 2))
        XCTAssertEqual(phoneCallbackCount, 0)

        router.phoneListCountProvider = { _ in 2 }
        router.selectScreen(.phone)
        router.phoneSubTab = .recent
        router.handle(key: .centerTap, rawCode: 0x05)
        XCTAssertEqual(router.rootScreen, .phone)
        XCTAssertEqual(phoneCallbackCount, 1)

        // 5. 09 -> 05 at 110 ms MUST NOT be dropped by per-same-key debounce
        let store = DashTelemetryStore()
        var events: [JoystickRawButtonEvent] = []
        store.onRawButtonEvent = { events.append($0) }
        let t1 = Date(timeIntervalSince1970: 40_000)
        store.ingestSegments([K1GSegment(type: 0x09, sub: 0x00, payload: Data([0x09]))], now: t1)
        store.ingestSegments([K1GSegment(type: 0x09, sub: 0x00, payload: Data([0x05]))], now: t1.addingTimeInterval(0.110))
        XCTAssertEqual(events.count, 2)
        XCTAssertFalse(events[0].isDebouncedDuplicate)
        XCTAssertFalse(events[1].isDebouncedDuplicate)
        XCTAssertEqual(events[1].rawCode, 0x05)
    }

    func testCancelledValhallaRouteDoesNotFallbackToOSRM() {
        XCTAssertFalse(OSRMAndOpenFreeMapProvider.shouldFallbackToOSRM(after: CancellationError(), taskCancelled: false))
        XCTAssertFalse(OSRMAndOpenFreeMapProvider.shouldFallbackToOSRM(after: CellularHTTPError.cancelled, taskCancelled: false))
        XCTAssertFalse(OSRMAndOpenFreeMapProvider.shouldFallbackToOSRM(after: CellularHTTPError.timeout, taskCancelled: true))
        XCTAssertTrue(OSRMAndOpenFreeMapProvider.shouldFallbackToOSRM(after: CellularHTTPError.timeout, taskCancelled: false))
    }

    func testMapKitBackgroundFallbackToCartoOrOSMAndForegroundRestore() {
        // Backgrounded with CARTO key: mapkit_dark -> carto_dark_all, mapkit_light -> carto_light_all
        let darkSelected: DashBasemapKind = .appleMapKitDark
        let lightSelected: DashBasemapKind = .appleMapKitLight

        XCTAssertEqual(
            DashBasemapKind.resolveEffectiveBasemap(selected: darkSelected, isBackgrounded: true, hasCartoKey: true),
            .cartoDark
        )
        XCTAssertEqual(
            DashBasemapKind.resolveEffectiveBasemap(selected: lightSelected, isBackgrounded: true, hasCartoKey: true),
            .cartoLight
        )

        // Foreground restores original selected MapKit style without mutating persisted preference
        XCTAssertEqual(
            DashBasemapKind.resolveEffectiveBasemap(selected: darkSelected, isBackgrounded: false, hasCartoKey: true),
            .appleMapKitDark
        )
        XCTAssertEqual(
            DashBasemapKind.resolveEffectiveBasemap(selected: lightSelected, isBackgrounded: false, hasCartoKey: true),
            .appleMapKitLight
        )

        // Backgrounded WITHOUT CARTO key: falls back cleanly to osm_standard
        XCTAssertEqual(
            DashBasemapKind.resolveEffectiveBasemap(selected: darkSelected, isBackgrounded: true, hasCartoKey: false),
            .osmStandard
        )
        XCTAssertEqual(
            DashBasemapKind.resolveEffectiveBasemap(selected: lightSelected, isBackgrounded: true, hasCartoKey: false),
            .osmStandard
        )
    }

    func testLegacyGoogleStoredPreferencesDecodeSafely() {
        XCTAssertEqual(MargMapProviderOption.fromStoredRawValue("Google"), .osm)
        XCTAssertEqual(MargMapProviderOption.fromStoredRawValue("google"), .osm)
        XCTAssertEqual(MargMapProviderOption.fromStoredRawValue("google_maps"), .osm)
        XCTAssertEqual(MargMapProviderOption.fromStoredRawValue("Apple"), .appleMaps)
        XCTAssertEqual(MargMapProviderOption.fromStoredRawValue("OSM"), .osm)

        XCTAssertEqual(DashBasemapKind.fromStoredRawValue("google", hasCartoKey: true), .cartoDark)
        XCTAssertEqual(DashBasemapKind.fromStoredRawValue("google_maps", hasCartoKey: false), .osmStandard)
        XCTAssertEqual(DashBasemapKind.fromStoredRawValue("mapkit_dark", hasCartoKey: true), .appleMapKitDark)
    }
}
