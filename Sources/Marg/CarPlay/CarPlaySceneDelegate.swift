//
//  CarPlaySceneDelegate.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 6: Apple CarPlay Navigation Scene Delegate (`CPTemplateApplicationSceneDelegate`)
//  - Shares the single `NavigationCoordinator` from `AppContainer.shared` so starting,
//    updating, or stopping a route stays 100% synced with the Tripper Dash TFT.
//  - Templates: CPMapTemplate (with CPNavigationSession & CPManeuver), CPSearchTemplate,
//    CPListTemplate (saved destinations), and CPAlertTemplate (TPMS 32 PSI / link alerts).
//
//  Entitlement & Xcode CarPlay Simulator Notes:
//  - Requires `com.apple.developer.carplay-maps` (in Resources/Marg-AppStore.entitlements)
//    with a manual App Store/Dev provisioning profile for real head units.
//  - Test immediately in Xcode Simulator via I/O -> External Displays -> CarPlay.
//

import CoreLocation
import Foundation
import MapKit
import UIKit

#if canImport(CarPlay)
import CarPlay

@MainActor
public final class CarPlaySceneDelegate: UIResponder, @preconcurrency CPTemplateApplicationSceneDelegate {
    private var interfaceController: CPInterfaceController?
    private var carWindow: CPWindow?
    private var mapViewController: CarPlayMapViewController?
    private var mapTemplate: CPMapTemplate?
    private var navigationSession: CPNavigationSession?

    public func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController,
        to window: CPWindow
    ) {
        self.interfaceController = interfaceController
        self.carWindow = window

        let mapVC = CarPlayMapViewController()
        self.mapViewController = mapVC
        window.rootViewController = mapVC

        let rootMap = buildMapTemplate()
        self.mapTemplate = rootMap
        interfaceController.setRootTemplate(rootMap, animated: true, completion: nil)

        bindToSharedContainer()
        AppContainer.shared.diagnosticsLog.record(category: "CarPlay", message: "Connected CarPlay CPMapTemplate scene.")
    }

    public func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didDisconnect interfaceController: CPInterfaceController,
        from window: CPWindow
    ) {
        navigationSession?.finishTrip()
        navigationSession = nil
        self.interfaceController = nil
        self.carWindow = nil
        self.mapViewController = nil
        self.mapTemplate = nil
        AppContainer.shared.diagnosticsLog.record(category: "CarPlay", message: "Disconnected CarPlay scene.")
    }

    private func buildMapTemplate() -> CPMapTemplate {
        let template = CPMapTemplate()
        template.mapDelegate = self

        let searchBtn = CPBarButton(title: "Search") { [weak self] _ in
            self?.presentSearchTemplate()
        }
        let savedBtn = CPBarButton(title: "Saved") { [weak self] _ in
            self?.presentSavedDestinationsList()
        }
        let panBtn = CPBarButton(title: "Pan") { [weak template] _ in
            template?.showPanningInterface(animated: true)
        }
        template.leadingNavigationBarButtons = [searchBtn, savedBtn]
        template.trailingNavigationBarButtons = [panBtn]
        return template
    }

    private func bindToSharedContainer() {
        let container = AppContainer.shared
        let nav = container.navigationCoordinator

        if let loc = nav.currentLocation {
            mapViewController?.updateLocation(loc)
        }
        mapViewController?.applyMapTheme(isLight: container.appearance.tftMapTheme.resolvedIsLight())
        if let route = nav.activeRoute {
            startOrUpdateCarPlaySession(for: route)
        }

        container.onCarPlayMapThemeChanged = { [weak self] isLight in
            self?.mapViewController?.applyMapTheme(isLight: isLight)
        }
        container.onCarPlayLocationUpdated = { [weak self] loc in
            self?.mapViewController?.updateLocation(loc)
        }
        container.onCarPlayRouteChanged = { [weak self] route in
            self?.mapViewController?.updateRoute(route)
            if let route {
                self?.startOrUpdateCarPlaySession(for: route)
            } else {
                self?.navigationSession?.finishTrip()
                self?.navigationSession = nil
            }
        }
        container.onCarPlaySnapshotUpdated = { [weak self] snap in
            self?.updateActiveManeuver(from: snap)
        }
        container.onCarPlaySafetyAlert = { [weak self] title in
            self?.presentSafetyAlert(title: title)
        }
    }

    private func startOrUpdateCarPlaySession(for route: MargRoutePlan) {
        guard let mapTemplate else { return }
        navigationSession?.finishTrip()

        let originLoc = AppContainer.shared.navigationCoordinator.currentLocation?.coordinate
            ?? CLLocationCoordinate2D(latitude: 18.5204, longitude: 73.8567)
        let destCoord = CLLocationCoordinate2D(
            latitude: route.destinationCoordinate.latitude,
            longitude: route.destinationCoordinate.longitude
        )

        let originItem = MKMapItem(placemark: MKPlacemark(coordinate: originLoc))
        let destItem = MKMapItem(placemark: MKPlacemark(coordinate: destCoord))
        destItem.name = route.destinationName

        let summary = String(format: "%.1f km • %d min", route.totalDistanceMeters / 1000.0, max(1, Int(route.totalDurationSeconds / 60.0)))
        let choice = CPRouteChoice(
            summaryVariants: [summary],
            additionalInformationVariants: ["OSRM Road Route"],
            selectionSummaryVariants: [route.destinationName]
        )
        let trip = CPTrip(origin: originItem, destination: destItem, routeChoices: [choice])
        navigationSession = mapTemplate.startNavigationSession(for: trip)
        updateActiveManeuver(from: AppContainer.shared.navigationCoordinator.navigationSnapshot)
    }

    private func updateActiveManeuver(from snap: TFTNavigationSnapshot) {
        guard let session = navigationSession else { return }
        let maneuver = CPManeuver()
        maneuver.instructionVariants = [snap.instructionText]
        let distMeasurement = Measurement(value: Double(snap.maneuverDistanceMeters), unit: UnitLength.meters)
        maneuver.initialTravelEstimates = CPTravelEstimates(
            distanceRemaining: distMeasurement,
            timeRemaining: TimeInterval(snap.durationRemainingMin * 60)
        )
        session.upcomingManeuvers = [maneuver]
    }

    private func presentSearchTemplate() {
        let search = CPSearchTemplate()
        search.delegate = self
        interfaceController?.pushTemplate(search, animated: true, completion: nil)
    }

    private func presentSavedDestinationsList() {
        let saved = AppContainer.shared.destinationStore.saved
        let items: [CPListItem] = saved.map { dest in
            let item = CPListItem(text: dest.name, detailText: dest.subtitle)
            item.handler = { [weak self] _, completion in
                AppContainer.shared.navigationCoordinator.startNavigation(to: dest)
                self?.interfaceController?.popToRootTemplate(animated: true, completion: nil)
                completion()
            }
            return item
        }
        let section = CPListSection(items: items, header: "Saved Destinations", sectionIndexTitle: nil)
        let list = CPListTemplate(title: "Destinations", sections: [section])
        interfaceController?.pushTemplate(list, animated: true, completion: nil)
    }

    private func presentSafetyAlert(title: String) {
        guard let interfaceController else { return }
        let ok = CPAlertAction(title: "Dismiss", style: .default) { [weak interfaceController] _ in
            interfaceController?.dismissTemplate(animated: true, completion: nil)
        }
        let alert = CPAlertTemplate(titleVariants: [title], actions: [ok])
        interfaceController.presentTemplate(alert, animated: true, completion: nil)
    }
}

extension CarPlaySceneDelegate: @preconcurrency CPMapTemplateDelegate {
    public nonisolated func mapTemplate(_ mapTemplate: CPMapTemplate, panWith direction: CPMapTemplate.PanDirection) {
        Task { @MainActor [weak self] in
            switch direction {
            case .left: self?.mapViewController?.pan(dx: -1, dy: 0)
            case .right: self?.mapViewController?.pan(dx: 1, dy: 0)
            case .up: self?.mapViewController?.pan(dx: 0, dy: 1)
            case .down: self?.mapViewController?.pan(dx: 0, dy: -1)
            default: break
            }
        }
    }

    public nonisolated func mapTemplate(_ mapTemplate: CPMapTemplate, startedTrip trip: CPTrip, using routeChoice: CPRouteChoice) {
        Task { @MainActor in
            let coord = trip.destination.placemark.coordinate
            let dest = MargSavedDestination(
                name: trip.destination.name ?? "CarPlay Destination",
                subtitle: "CarPlay Route",
                coordinate: MargCoordinate(latitude: coord.latitude, longitude: coord.longitude)
            )
            AppContainer.shared.navigationCoordinator.startNavigation(to: dest)
        }
    }
}

extension CarPlaySceneDelegate: @preconcurrency CPSearchTemplateDelegate {
    public nonisolated func searchTemplate(
        _ searchTemplate: CPSearchTemplate,
        updatedSearchText searchText: String,
        completionHandler: @escaping ([CPListItem]) -> Void
    ) {
        Task { @MainActor in
            let near = AppContainer.shared.navigationCoordinator.currentLocation.map {
                MargCoordinate(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude)
            }
            let results = await AppContainer.shared.navigationCoordinator.mapProvider.searchPlaces(
                query: searchText,
                near: near
            )
            let items = results.map { res -> CPListItem in
                let item = CPListItem(text: res.title, detailText: res.subtitle)
                item.userInfo = res
                return item
            }
            completionHandler(items)
        }
    }

    public nonisolated func searchTemplate(
        _ searchTemplate: CPSearchTemplate,
        selectedResult item: CPListItem,
        completionHandler: @escaping () -> Void
    ) {
        Task { @MainActor [weak self] in
            if let res = item.userInfo as? MargSearchResult {
                let dest = MargSavedDestination(name: res.title, subtitle: res.subtitle, coordinate: res.coordinate)
                AppContainer.shared.destinationStore.addDestination(
                    name: res.title,
                    subtitle: res.subtitle,
                    latitude: res.coordinate.latitude,
                    longitude: res.coordinate.longitude
                )
                AppContainer.shared.navigationCoordinator.startNavigation(to: dest)
            }
            self?.interfaceController?.popToRootTemplate(animated: true, completion: nil)
            completionHandler()
        }
    }
}
#endif
