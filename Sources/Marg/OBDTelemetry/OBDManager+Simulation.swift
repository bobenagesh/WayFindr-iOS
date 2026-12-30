import Foundation

public extension OBDManager {
    func startSimulation() {
        stop()
        central.stopScan()

        isSimulating = true
        isConnected = true
        telemetry = TelemetryData(coolantTempC: 78, batteryVoltage: 14.2)

        simulationTask?.cancel()
        simulationTask = Task { [weak self] in
            guard let self else { return }

            let gearRatios = Himalayan450GearEstimator.gearRatios.map { $0.rpmPerKmh }

            while !Task.isCancelled && self.isSimulating {
                // 1. Idle in Neutral (2 seconds)
                await self.ramp(
                    duration: 2.0,
                    rpmRange: 1420...1480,
                    speedRange: 0...0,
                    throttle: 0,
                    coolant: 82
                )

                // 2. Pull through gears 1 -> 6
                for (index, ratio) in gearRatios.enumerated() {
                    let gearNumber = index + 1
                    let startRPM: Double = gearNumber == 1 ? 2200 : 4800
                    let peakRPM: Double = (gearNumber == 2 || gearNumber == 3) ? 8450 : 7400
                    let startSpeed = startRPM / ratio
                    let endSpeed = peakRPM / ratio

                    await self.ramp(
                        duration: 1.8,
                        rpmRange: startRPM...peakRPM,
                        speedRange: startSpeed...endSpeed,
                        throttle: gearNumber <= 3 ? 88 : 72,
                        coolant: 84 + gearNumber * 2
                    )

                    // Brief clutch-in / upshift drop
                    self.telemetry.throttlePct = 0
                    self.telemetry.rpm = Int(peakRPM * 0.72)
                    self.updateGear()
                    try? await Task.sleep(nanoseconds: 150_000_000)
                }

                // 3. Decelerate from 6th gear back to a stop
                await self.ramp(
                    duration: 3.0,
                    rpmRange: 5200...1450,
                    speedRange: 105...0,
                    throttle: 0,
                    coolant: 94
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

        if central.state == .poweredOn {
            central.scanForPeripherals(withServices: [serviceUUID])
        }
    }

    private func ramp(
        duration: Double,
        rpmRange: ClosedRange<Double>,
        speedRange: ClosedRange<Double>,
        throttle: Int,
        coolant: Int
    ) async {
        let steps = max(Int(duration / 0.05), 1)
        for step in 0...steps {
            guard !Task.isCancelled && isSimulating else { return }

            let t = Double(step) / Double(steps)
            let rpm = Int(rpmRange.lowerBound + (rpmRange.upperBound - rpmRange.lowerBound) * t)
            let speed = Int(speedRange.lowerBound + (speedRange.upperBound - speedRange.lowerBound) * t)

            telemetry.rpm = rpm
            if rpm > telemetry.peakRpm { telemetry.peakRpm = rpm }
            telemetry.speedKmh = speed
            telemetry.throttlePct = throttle
            telemetry.coolantTempC = coolant
            telemetry.batteryVoltage = rpm > 2000 ? 14.2 : 13.8
            updateGear()

            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}
