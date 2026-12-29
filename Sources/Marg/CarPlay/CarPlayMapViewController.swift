//
//  CarPlayMapViewController.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 6: Live Map Surface hosted inside Apple CarPlay's CPWindow.
//  Renders the active OSRM route polyline, heading-up rider camera, and pan/zoom controls.
//

import CoreLocation
import MapKit
import UIKit

@MainActor
public final class CarPlayMapViewController: UIViewController {
    private let mapView = MKMapView(frame: .zero)
    private var currentOverlay: MKPolyline?

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        mapView.translatesAutoresizingMaskIntoConstraints = false
        mapView.showsUserLocation = true
        mapView.showsCompass = true
        mapView.pointOfInterestFilter = .excludingAll
        mapView.delegate = self

        view.addSubview(mapView)
        NSLayoutConstraint.activate([
            mapView.topAnchor.constraint(equalTo: view.topAnchor),
            mapView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            mapView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            mapView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
    }

    public func applyMapTheme(isLight: Bool) {
        mapView.overrideUserInterfaceStyle = isLight ? .light : .dark
        view.backgroundColor = isLight ? UIColor(red: 0.96, green: 0.97, blue: 0.98, alpha: 1) : .black
    }

    public func updateLocation(_ location: CLLocation) {
        let camera = MKMapCamera(
            lookingAtCenter: location.coordinate,
            fromDistance: 650,
            pitch: 45,
            heading: location.course >= 0 ? location.course : 0
        )
        mapView.setCamera(camera, animated: true)
    }

    public func updateRoute(_ route: MargRoutePlan?) {
        if let existing = currentOverlay {
            mapView.removeOverlay(existing)
            currentOverlay = nil
        }
        guard let route, !route.polyline.isEmpty else { return }
        let coords = route.polyline.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
        let polyline = MKPolyline(coordinates: coords, count: coords.count)
        currentOverlay = polyline
        mapView.addOverlay(polyline)
        mapView.setVisibleMapRect(
            polyline.boundingMapRect,
            edgePadding: UIEdgeInsets(top: 48, left: 48, bottom: 48, right: 48),
            animated: true
        )
    }

    public func zoom(factor: Double) {
        var region = mapView.region
        region.span.latitudeDelta = max(0.002, min(40.0, region.span.latitudeDelta * factor))
        region.span.longitudeDelta = max(0.002, min(40.0, region.span.longitudeDelta * factor))
        mapView.setRegion(region, animated: true)
    }

    public func pan(dx: Double, dy: Double) {
        var center = mapView.region.center
        center.latitude += dy * mapView.region.span.latitudeDelta * 0.25
        center.longitude += dx * mapView.region.span.longitudeDelta * 0.25
        mapView.setCenter(center, animated: true)
    }
}

extension CarPlayMapViewController: @preconcurrency MKMapViewDelegate {
    public nonisolated func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
        if let poly = overlay as? MKPolyline {
            let renderer = MKPolylineRenderer(polyline: poly)
            renderer.strokeColor = UIColor(red: 0.23, green: 0.51, blue: 0.96, alpha: 1.0)
            renderer.lineWidth = 6.0
            return renderer
        }
        return MKOverlayRenderer(overlay: overlay)
    }
}
