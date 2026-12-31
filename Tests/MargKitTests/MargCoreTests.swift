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

    @MainActor
    func testMenuHomeButtonClosesBackToPreviousScreen() {
        let router = JoystickRouter()
        router.selectScreen(.weather)
        XCTAssertEqual(router.activeScreen, .weather)
        XCTAssertFalse(router.isMenuDrawerOpen)

        // First Home press opens Menu Drawer
        router.handle(key: .homeButton)
        XCTAssertTrue(router.isMenuDrawerOpen)

        // Second Home press closes Menu Drawer back to Weather (not Navigation)
        router.handle(key: .homeButton)
        XCTAssertFalse(router.isMenuDrawerOpen)
        XCTAssertEqual(router.activeScreen, .weather)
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

    // MARK: - 7. ETA Math, Shortest-Arc Heading Wrap-Around & Heading-Up Projection

    func testETAMathMatches12hAnd24hWithoutDoubleCounting() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let start = cal.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 16, minute: 1))!

        // 16:01 + 52 min = 16:53 (24h) / 04:53 (12h) — never 17:45
        XCTAssertEqual(NavigationCoordinator.formatETA(from: start, remainingSeconds: 52 * 60, use12Hour: false, calendar: cal), "16:53")
        XCTAssertEqual(NavigationCoordinator.formatETA(from: start, remainingSeconds: 52 * 60, use12Hour: true, calendar: cal), "04:53")
    }

    func testShortestArcHeadingCrossesNorthWithoutSpinningBackward() {
        // 355° -> 5° (+10° clockwise): 355 + 0.35 * 10 = 358.5°
        let cw = NavigationCoordinator.shortestArcHeading(current: 355.0, target: 5.0, alpha: 0.35)
        XCTAssertEqual(cw, 358.5, accuracy: 0.01)

        // 5° -> 355° (-10° counter-clockwise): 5 - 3.5 = 1.5°
        let ccw = NavigationCoordinator.shortestArcHeading(current: 5.0, target: 355.0, alpha: 0.35)
        XCTAssertEqual(ccw, 1.5, accuracy: 0.01)
    }

    func testHeadingUpProjectionSignWhenFacingEast() {
        let rider = MargCoordinate(latitude: 18.5200, longitude: 73.8500)
        let anchor = CGPoint(x: 263, y: 206)

        // Point directly East of rider: when facing East (90°), must project straight UP (x ≈ 263, y < 206)
        let eastPoint = MargCoordinate(latitude: 18.5200, longitude: 73.8510)
        let pEast = TFTDisplayEngine.projectHeadingUp(
            coord: eastPoint, rider: rider, headingDegrees: 90.0, anchor: anchor, metersPerPx: 2.0
        )
        XCTAssertEqual(pEast.x, anchor.x, accuracy: 0.5)
        XCTAssertLessThan(pEast.y, anchor.y - 30)

        // Point directly South of rider: when facing East (90°), must project straight RIGHT (x > 263, y ≈ 206)
        let southPoint = MargCoordinate(latitude: 18.5190, longitude: 73.8500)
        let pSouth = TFTDisplayEngine.projectHeadingUp(
            coord: southPoint, rider: rider, headingDegrees: 90.0, anchor: anchor, metersPerPx: 2.0
        )
        XCTAssertGreaterThan(pSouth.x, anchor.x + 30)
        XCTAssertEqual(pSouth.y, anchor.y, accuracy: 0.5)
    }

    func testValhallaPolyline6Decoder() {
        // Encodes (38.500000, -120.200000) in precision 6
        let coords = OSRMAndOpenFreeMapProvider.decodePolyline6("_izlhA~rlgdF")
        XCTAssertEqual(coords.count, 1)
        XCTAssertEqual(coords[0].latitude, 38.5, accuracy: 0.0001)
        XCTAssertEqual(coords[0].longitude, -120.2, accuracy: 0.0001)
    }

    func testMapTileConfigPlaceholderRejectionAndRedaction() {
        XCTAssertEqual(MapTileConfig.providerCacheID, "carto_dark_all")
        XCTAssertEqual(MapTileConfig.maxZoom, 20)
        XCTAssertNil(BasemapConfig.rasterURLTemplate(for: .cartoDark, apiKey: ""))
        XCTAssertNil(BasemapConfig.rasterURLTemplate(for: .cartoDark, apiKey: "$(MAP_TILE_API_KEY)"))
        XCTAssertEqual(
            BasemapConfig.rasterURLTemplate(for: .cartoDark, apiKey: "  AbC123xYz \n"),
            "https://basemaps.cartocdn.com/rastertiles/dark_all/{z}/{x}/{y}.png?key=AbC123xYz"
        )
        XCTAssertEqual(
            BasemapConfig.rasterURLTemplate(for: .cartoVoyager, apiKey: "Key1"),
            "https://basemaps.cartocdn.com/rastertiles/voyager/{z}/{x}/{y}.png?key=Key1"
        )
        XCTAssertEqual(
            BasemapConfig.rasterURLTemplate(for: .osmStandard),
            "https://tile.openstreetmap.org/{z}/{x}/{y}.png"
        )
        let redacted = BasemapConfig.redactedURL("https://basemaps.cartocdn.com/rastertiles/dark_all/14/11534/7382.png?key=SecretVal123")
        XCTAssertFalse(redacted.contains("SecretVal123"))
        XCTAssertTrue(redacted.contains("REDACTED"))
    }

    // MARK: - 8. Free-Only DashBasemapProvider Policies, OSM Compliance & MapKit Geometry

    func testBasemapPoliciesEnforceCellularPrefetchAndDiskCacheRules() {
        for carto in [DashBasemapKind.cartoDark, .cartoVoyager, .cartoLight] {
            XCTAssertTrue(carto.policy.usesCellularNWConnection)
            XCTAssertTrue(carto.policy.allowsDiskCache)
            XCTAssertTrue(carto.policy.allowsRoutePrefetch)
            XCTAssertEqual(carto.maxZoom, 20)
        }

        XCTAssertTrue(DashBasemapKind.osmStandard.policy.usesCellularNWConnection)
        XCTAssertTrue(DashBasemapKind.osmStandard.policy.allowsDiskCache)
        XCTAssertFalse(DashBasemapKind.osmStandard.policy.allowsRoutePrefetch)
        XCTAssertTrue(DashBasemapKind.osmStandard.policy.respectsHTTPCacheMetadata)
        XCTAssertEqual(DashBasemapKind.osmStandard.maxZoom, 19)

        for mk in [DashBasemapKind.appleMapKitDark, .appleMapKitLight] {
            XCTAssertFalse(mk.policy.usesCellularNWConnection)
            XCTAssertFalse(mk.policy.allowsDiskCache)
            XCTAssertFalse(mk.policy.allowsRoutePrefetch)
        }
    }

    func testOSMUserAgentHasGitHubRepoZeroEmailAndNoBrowserImpersonation() {
        let ua = OSMConfig.userAgent
        XCTAssertTrue(ua.contains("https://github.com/bobenagesh/WayFindr-iOS"))
        XCTAssertFalse(ua.contains("@"))
        XCTAssertFalse(ua.contains("Mozilla"))
        XCTAssertFalse(ua.contains("Chrome"))
        XCTAssertFalse(ua.contains("Safari"))
    }

    func testOSMCacheMetadataParsingAndFallbackTTL() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let expMaxAge = BasemapConfig.parseExpiry(cacheControl: "public, max-age=3600", expires: nil, now: now)
        XCTAssertEqual(expMaxAge.timeIntervalSince(now), 3600, accuracy: 1.0)

        let expHeader = BasemapConfig.parseExpiry(cacheControl: nil, expires: "Wed, 15 Nov 2023 00:00:00 GMT", now: now)
        XCTAssertGreaterThan(expHeader, now)

        let expFallback = BasemapConfig.parseExpiry(cacheControl: nil, expires: nil, now: now)
        XCTAssertEqual(expFallback.timeIntervalSince(now), 7 * 24 * 3600, accuracy: 1.0)
    }

    func testMapKitSnapshotSquareSizeRefreshTriggerAndCornerVisibility() {
        let side = MapKitDashSnapshotProvider.minimumSnapshotSquareSide(
            canvasSize: CGSize(width: 526, height: 300),
            anchor: CGPoint(x: 263, y: 195)
        )
        XCTAssertEqual(side, 660, accuracy: 1.0)

        let base = MargCoordinate(latitude: 18.5200, longitude: 73.8500)
        let near = MargCoordinate(latitude: 18.5205, longitude: 73.8500) // ~55 m
        let far = MargCoordinate(latitude: 18.5220, longitude: 73.8500)  // ~222 m
        XCTAssertFalse(MapKitDashSnapshotProvider.needsRefresh(
            cachedCenter: base, cachedMetersPerPx: 3.0, cachedKind: .appleMapKitDark,
            rider: near, metersPerPx: 3.0, kind: .appleMapKitDark
        ))
        XCTAssertTrue(MapKitDashSnapshotProvider.needsRefresh(
            cachedCenter: base, cachedMetersPerPx: 3.0, cachedKind: .appleMapKitDark,
            rider: far, metersPerPx: 3.0, kind: .appleMapKitDark
        ))

        // Verify corner visibility helper runs cleanly across 0/45/90/180/270°
        for hdg in [0.0, 45.0, 90.0, 180.0, 270.0] {
            let v = MapKitDashSnapshotProvider.rotatedCornerVisibility(snapshotSide: side, headingDegrees: hdg)
            XCTAssertFalse(v.anyBottomCornerVisibleInBezel) // 660x660 corners lie outside r=254 round bezel
        }
    }

    func testMercatorTileMathAlignsWithHeadingUpProjection() {
        let lat = 18.5204
        let lon = 73.8567
        let z = MercatorTileMath.bestZoom(latitude: lat, targetMetersPerPx: 3.0, maxZoom: 19)
        XCTAssertTrue((15...17).contains(z))
        let frac = MercatorTileMath.fractionalTile(latitude: lat, longitude: lon, zoom: z)
        let topLeft = MercatorTileMath.tileTopLeftCoordinate(z: z, x: Int(floor(frac.x)), y: Int(floor(frac.y)))
        XCTAssertGreaterThanOrEqual(topLeft.latitude, lat)
        XCTAssertLessThanOrEqual(topLeft.longitude, lon)
    }
}
