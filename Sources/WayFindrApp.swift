//
//  WayFindrApp.swift
//  WayFindr (Native iOS Replica)
//
//  Step 6: SwiftUI App Entry Point & Shared Coordinator Wiring
//  - Initializes single shared MapCoordinator & WayFindrHardwareCoordinator
//  - Attaches live coordinators to WayFindrCarPlaySharedBridge for Apple CarPlay
//  - Configures SwiftData ModelContainer (MotorcycleProfile + RideExpenseEntry)
//

import SwiftData
import SwiftUI

@main
public struct WayFindrApp: App {
    @StateObject private var mapCoordinator: MapCoordinator
    @StateObject private var hardwareCoordinator: WayFindrHardwareCoordinator
    private let modelContainer: ModelContainer

    public init() {
        let sharedMap = MapCoordinator(
            initialEngine: .mapLibreOSM,
            framing: .roundTFTCockpit526x300
        )
        let sharedHardware = WayFindrHardwareCoordinator()

        WayFindrCarPlaySharedBridge.shared.attachLiveCoordinators(
            mapCoordinator: sharedMap,
            hardwareCoordinator: sharedHardware
        )

        _mapCoordinator = StateObject(wrappedValue: sharedMap)
        _hardwareCoordinator = StateObject(wrappedValue: sharedHardware)

        if let persistentContainer = try? WayFindrModelContainerFactory.makeContainer(inMemory: false) {
            self.modelContainer = persistentContainer
        } else {
            // Guaranteed fallback so app launch never crashes on storage permission errors.
            self.modelContainer = try! WayFindrModelContainerFactory.makeContainer(inMemory: true)
        }
    }

    public var body: some Scene {
        WindowGroup {
            WayFindrCockpitRootView(
                mapCoordinator: mapCoordinator,
                hardwareCoordinator: hardwareCoordinator
            )
            .preferredColorScheme(.dark)
        }
        .modelContainer(modelContainer)
    }
}
