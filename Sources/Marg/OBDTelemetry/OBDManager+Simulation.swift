import Foundation

public extension OBDManager {
    func startSimulation() {
        stop()
        central?.stopScan()

        isSimulating = true
        isConnected = true
        supportedPIDs = ["03", "04", "05", "06", "07", "0B", "0C", "0D", "0E", "0F", "11", "14", "15", "1F", "24", "2F", "33", "42", "44", "45", "49"]
        telemetry = TelemetryData(
            coolantTempC: 80,
            intakeAirTempC: 31,
            baroKpa: 100,
            ltftPct: 1.6,
            batteryVoltage: 14.2,
            fuelLevelPct: 74
        )
        performance = PerformanceMetrics()

        simulationTask?.cancel()
        simulationTask = Task { [weak self] in
            guard let self else { return }

            let gearRatios = Himalayan450GearEstimator.gearRatios.map { $0.rpmPerKmh }
            var tick = 0

            while !Task.isCancelled && self.isSimulating {
                // 1. Stopped at 0 km/h (arms 0-60 and 0-100 acceleration timers)
                await self.ramp(
                    duration: 1.5,
                    rpmRange: 1420...1480,
                    speedRange: 0...0,
                    throttle: 0,
                    coolant: 84,
                    leanPeak: 0.0,
                    tick: &tick
                )

                // 2. Hard launch through gears 1 -> 6 (crosses 60 km/h in 2nd and 100 km/h in 4th)
                for (index, ratio) in gearRatios.enumerated() {
                    let gearNumber = index + 1
                    let startRPM: Double = gearNumber == 1 ? 2200 : 5000
                    let peakRPM: Double = (gearNumber == 2 || gearNumber == 3) ? 8450 : 7600
                    let startSpeed = gearNumber == 1 ? 1.0 : (startRPM / ratio)
                    let endSpeed = peakRPM / ratio

                    // Sweep left/right lean angles in gears 4-6 to test lean visualizer
                    let leanPeak: Double = switch gearNumber {
                    case 4: -32.0
                    case 5: 37.5
                    case 6: -24.0
                    default: 0.0
                    }

                    await self.ramp(
                        duration: gearNumber <= 3 ? 1.4 : 1.7,
                        rpmRange: startRPM...peakRPM,
                        speedRange: startSpeed...endSpeed,
                        throttle: gearNumber <= 3 ? 92 : 76,
                        coolant: 85 + gearNumber * 2,
                        leanPeak: leanPeak,
                        tick: &tick
                    )

                    // Quick clutch-in upshift
                    self.telemetry.throttlePct = 0
                    self.telemetry.gripPositionPct = 0
                    self.telemetry.rpm = Int(peakRPM * 0.72)
                    self.updateGear()
                    try? await Task.sleep(nanoseconds: 140_000_000)
                }

                // 3. Decelerate back to a stop
                await self.ramp(
                    duration: 2.5,
                    rpmRange: 5200...1450,
                    speedRange: 115...0,
                    throttle: 0,
                    coolant: 94,
                    leanPeak: 0.0,
                    tick: &tick
                )
            }
        }
    }

    func stopSimulation() {
        simulationTask?.cancel()
        simulationTask = nil
        isSimulating = false
        isConnected = false
        telemetry = TelemetryData()
        performance = PerformanceMetrics()

        if central?.state == .poweredOn {
            central?.scanForPeripherals(withServices: [serviceUUID])
        }
    }

    private func ramp(
        duration: Double,
        rpmRange: ClosedRange<Double>,
        speedRange: ClosedRange<Double>,
        throttle: Int,
        coolant: Int,
        leanPeak: Double,
        tick: inout Int
    ) async {
        let steps = max(Int(duration / 0.05), 1)
        for step in 0...steps {
            guard !Task.isCancelled && isSimulating else { return }

            let t = Double(step) / Double(steps)
            let rpm = Int(rpmRange.lowerBound + (rpmRange.upperBound - rpmRange.lowerBound) * t)
            let speed = Int(speedRange.lowerBound + (speedRange.upperBound - speedRange.lowerBound) * t)

            telemetry.rpm = rpm
            if rpm > telemetry.peakRpm { telemetry.peakRpm = rpm }
            telemetry.throttlePct = throttle
            telemetry.gripPositionPct = min(100, Int(Double(throttle) * 1.06))
            telemetry.relativeThrottlePct = max(0, throttle - 4)
            telemetry.ignitionAdvanceDeg = throttle > 50 ? (14.0 + (Double(rpm) / 9000.0) * 20.0) : 11.5
            telemetry.engineLoadPct = throttle > 0 ? min(98, 35 + Int(Double(throttle) * 0.65)) : 18
            telemetry.mapKpa = throttle > 0 ? min(100, 42 + Int(Double(throttle) * 0.58)) : 32
            telemetry.fuelSystemStatus = throttle > 75 ? .openLoopLoad : .closedLoop
            telemetry.widebandLambda = throttle > 75 ? 0.87 : 1.00
            telemetry.commandedLambda = throttle > 75 ? 0.88 : 1.00
            telemetry.o2Sensor1V = 0.45 + 0.35 * sin(Double(tick) * 0.6)
            telemetry.o2Sensor2V = 0.62
            telemetry.stftPct = 2.5 * sin(Double(tick) * 0.25)
            telemetry.coolantTempC = coolant
            telemetry.intakeAirTempC = 32
            telemetry.batteryVoltage = rpm > 2000 ? 14.2 : 13.8
            telemetry.engineRuntimeSec = tick / 20

            // Smooth sinusoidal cornering lean angle
            let leanDeg = leanPeak * sin(t * .pi)
            let latG = tan(leanDeg * .pi / 180.0)
            applyLeanSample(leanDeg: leanDeg, lateralG: latG)

            // Updates speed, gear, AND 0-60 / 0-100 acceleration timers
            handleSpeedUpdate(speed)

            tick += 1
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}
