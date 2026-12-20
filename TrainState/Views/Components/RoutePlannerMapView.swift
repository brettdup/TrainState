import SwiftUI
import MapKit
import CoreLocation

/// Where the planned route stands relative to its waypoints.
enum RoutePlannerStatus: Equatable {
    /// Fewer than two points, so there's nothing to route yet.
    case idle
    /// Directions are being worked out for the current points.
    case calculating
    /// The route matches the current points. `straightLegs` counts sections drawn as a
    /// straight line because no walking path was found.
    case ready(straightLegs: Int)

    var isReady: Bool {
        if case .ready = self { return true }
        return false
    }
}

struct RoutePlannerMapView: UIViewRepresentable {
    @Binding var waypoints: [CLLocation]
    @Binding var resolvedRoute: [CLLocation]
    @Binding var status: RoutePlannerStatus
    var displayMode: RouteMapDisplayMode = .standard
    /// Change this value to zoom the map to the whole route.
    var fitRequest: Int = 0
    /// The outline of the area generated routes should stay in, shaded on the map.
    var area: [CLLocationCoordinate2D] = []
    /// While true, dragging one finger draws a line (an area or a rough route) instead of moving the map.
    var isSketching: Bool = false
    /// The colour of the line under the finger while sketching.
    var sketchColor: UIColor = .systemGreen
    /// Change this value to follow the user's location again.
    var recenterRequest: Int = 0
    /// Height of anything floating over the bottom of the map, so the Maps logo and a fitted
    /// route stay clear of it.
    var bottomObstruction: CGFloat = 0
    var onWaypointsWillChange: (([CLLocation]) -> Void)?
    var onWaypointTapped: ((Int) -> Void)?
    var onUserLocationChange: ((CLLocation) -> Void)?
    /// Called with the line when the user lifts their finger after sketching.
    var onSketchFinished: (([CLLocationCoordinate2D]) -> Void)?

    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView()
        mapView.delegate = context.coordinator
        mapView.mapType = displayMode.mapType
        mapView.showsUserLocation = true
        mapView.showsCompass = false
        mapView.showsScale = true
        // Only follow the user when there's no route to show yet.
        mapView.userTrackingMode = waypoints.isEmpty ? .follow : .none

        let tapGesture = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        mapView.addGestureRecognizer(tapGesture)
        let pointDragGesture = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePointDrag(_:)))
        pointDragGesture.delegate = context.coordinator
        pointDragGesture.minimumNumberOfTouches = 1
        pointDragGesture.maximumNumberOfTouches = 1
        pointDragGesture.cancelsTouchesInView = false
        mapView.addGestureRecognizer(pointDragGesture)
        let areaDrawGesture = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleAreaDraw(_:)))
        areaDrawGesture.delegate = context.coordinator
        areaDrawGesture.minimumNumberOfTouches = 1
        areaDrawGesture.maximumNumberOfTouches = 1
        areaDrawGesture.isEnabled = false
        mapView.addGestureRecognizer(areaDrawGesture)
        context.coordinator.areaDrawGesture = areaDrawGesture
        context.coordinator.requestLocationAccess(for: mapView)

        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        context.coordinator.parent = self
        mapView.mapType = displayMode.mapType
        if mapView.layoutMargins.bottom != bottomObstruction {
            mapView.layoutMargins = UIEdgeInsets(top: 0, left: 8, bottom: bottomObstruction, right: 8)
        }
        context.coordinator.syncDrawingMode(on: mapView)
        context.coordinator.syncArea(on: mapView)
        context.coordinator.recenterIfRequested(on: mapView)
        context.coordinator.syncRoute(on: mapView)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    final class Coordinator: NSObject, MKMapViewDelegate, CLLocationManagerDelegate, UIGestureRecognizerDelegate {
        var parent: RoutePlannerMapView
        private let locationManager = CLLocationManager()
        private var waypointSignature = ""
        private var renderedRouteSignature = ""
        private var activeRouteRequestSignature = ""
        private var hasSyncedWaypoints = false
        private var lastFitRequest = 0
        private weak var mapView: MKMapView?
        private var hasPositionedInitialRegion = false
        private var hasPositionedOnUserLocation = false
        private var directionsTask: Task<Void, Never>?
        private var draggedWaypointIndex: Int?
        private var lastReportedUserLocation: CLLocation?
        fileprivate weak var areaDrawGesture: UIPanGestureRecognizer?
        private var isSketching = false
        private var sketchCoordinates: [CLLocationCoordinate2D] = []
        private var lastSketchPoint: CGPoint?
        private var sketchOverlay: SketchPolyline?
        private var renderedAreaSignature = ""
        private var lastRecenterRequest = 0

        /// Points closer together than this, on screen, are skipped while drawing an area.
        private let sketchSpacing: CGFloat = 8
        private let maximumSketchPoints = 240

        /// Taps this close to the drawn route add a point between the two points it joins.
        private let routeLineHitRadius: CGFloat = 22
        /// Taps or drags this close to a marker act on that marker.
        private let markerHitRadius: CGFloat = 56

        init(parent: RoutePlannerMapView) {
            self.parent = parent
            self.lastFitRequest = parent.fitRequest
            self.lastRecenterRequest = parent.recenterRequest
            super.init()
            locationManager.delegate = self
            locationManager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        }

        deinit {
            directionsTask?.cancel()
        }

        func requestLocationAccess(for mapView: MKMapView) {
            self.mapView = mapView
            switch locationManager.authorizationStatus {
            case .notDetermined:
                locationManager.requestWhenInUseAuthorization()
            case .authorizedAlways, .authorizedWhenInUse:
                locationManager.requestLocation()
            case .denied, .restricted:
                positionInitialRegion(on: mapView, userCoordinate: nil)
            @unknown default:
                positionInitialRegion(on: mapView, userCoordinate: nil)
            }
        }

        // MARK: - Gestures

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard !isSketching, let mapView = gesture.view as? MKMapView else { return }
            let point = gesture.location(in: mapView)

            if let index = nearestWaypointIndex(to: point, in: mapView) {
                parent.onWaypointTapped?(index)
                return
            }

            let coordinate = mapView.convert(point, toCoordinateFrom: mapView)
            let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)

            parent.onWaypointsWillChange?(parent.waypoints)
            if let insertIndex = insertionIndex(forTapAt: point, in: mapView) {
                parent.waypoints.insert(location, at: insertIndex)
            } else {
                parent.waypoints.append(location)
            }
        }

        @objc func handlePointDrag(_ gesture: UIPanGestureRecognizer) {
            guard !isSketching, let mapView = gesture.view as? MKMapView else { return }
            let point = gesture.location(in: mapView)

            switch gesture.state {
            case .began:
                guard gesture.numberOfTouches == 1 else {
                    draggedWaypointIndex = nil
                    mapView.isScrollEnabled = true
                    return
                }
                draggedWaypointIndex = nearestWaypointIndex(to: point, in: mapView)
                mapView.isScrollEnabled = draggedWaypointIndex == nil
            case .changed:
                guard gesture.numberOfTouches == 1, let draggedWaypointIndex else {
                    self.draggedWaypointIndex = nil
                    mapView.isScrollEnabled = true
                    return
                }
                let coordinate = mapView.convert(point, toCoordinateFrom: mapView)
                annotation(for: draggedWaypointIndex, in: mapView)?.coordinate = coordinate
            case .ended, .cancelled, .failed:
                defer {
                    draggedWaypointIndex = nil
                    mapView.isScrollEnabled = true
                }
                guard let draggedWaypointIndex,
                      parent.waypoints.indices.contains(draggedWaypointIndex) else {
                    return
                }

                let isLoop = parent.waypoints.isClosedLoop
                parent.onWaypointsWillChange?(parent.waypoints)
                let coordinate = mapView.convert(point, toCoordinateFrom: mapView)
                let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
                var updated = parent.waypoints
                updated[draggedWaypointIndex] = location
                if isLoop, draggedWaypointIndex == 0 {
                    // Moving the start of a loop moves its finish with it.
                    updated[updated.count - 1] = location
                }
                parent.waypoints = updated
                // Redraw the markers even if the point landed back where it started.
                waypointSignature = ""
            default:
                break
            }
        }

        // MARK: - Run area

        /// Switches between moving the map and drawing an area with one finger.
        func syncDrawingMode(on mapView: MKMapView) {
            let shouldDraw = parent.isSketching
            guard shouldDraw != isSketching else { return }
            isSketching = shouldDraw

            areaDrawGesture?.isEnabled = shouldDraw
            mapView.isScrollEnabled = !shouldDraw
            mapView.isZoomEnabled = !shouldDraw
            mapView.isRotateEnabled = !shouldDraw
            mapView.isPitchEnabled = !shouldDraw
            if shouldDraw {
                mapView.userTrackingMode = .none
                draggedWaypointIndex = nil
            } else {
                clearSketch(on: mapView)
            }
        }

        @objc func handleAreaDraw(_ gesture: UIPanGestureRecognizer) {
            guard isSketching, let mapView = gesture.view as? MKMapView else { return }
            let point = gesture.location(in: mapView)

            switch gesture.state {
            case .began:
                clearSketch(on: mapView)
                addSketchPoint(point, on: mapView)
            case .changed:
                guard sketchCoordinates.count < maximumSketchPoints else { return }
                if let lastSketchPoint, hypot(point.x - lastSketchPoint.x, point.y - lastSketchPoint.y) < sketchSpacing {
                    return
                }
                addSketchPoint(point, on: mapView)
            case .ended:
                addSketchPoint(point, on: mapView)
                let outline = sketchCoordinates
                clearSketch(on: mapView)
                parent.onSketchFinished?(outline)
            case .cancelled, .failed:
                clearSketch(on: mapView)
            default:
                break
            }
        }

        private func addSketchPoint(_ point: CGPoint, on mapView: MKMapView) {
            lastSketchPoint = point
            sketchCoordinates.append(mapView.convert(point, toCoordinateFrom: mapView))

            if let sketchOverlay {
                mapView.removeOverlay(sketchOverlay)
            }
            guard sketchCoordinates.count > 1 else {
                sketchOverlay = nil
                return
            }
            let overlay = SketchPolyline(coordinates: sketchCoordinates, count: sketchCoordinates.count)
            mapView.addOverlay(overlay)
            sketchOverlay = overlay
        }

        private func clearSketch(on mapView: MKMapView) {
            if let sketchOverlay {
                mapView.removeOverlay(sketchOverlay)
            }
            sketchOverlay = nil
            sketchCoordinates = []
            lastSketchPoint = nil
        }

        /// Shades the area the routes should stay in, under the route line.
        func syncArea(on mapView: MKMapView) {
            let coordinates = parent.area
            let signature = coordinates.isEmpty
                ? "none"
                : coordinates.map { WalkingRouteService.coordinateKey($0) }.joined(separator: "|")
            guard signature != renderedAreaSignature else { return }
            renderedAreaSignature = signature

            mapView.removeOverlays(mapView.overlays.filter { $0 is RunAreaPolygon })
            guard coordinates.count > 2 else { return }
            let polygon = RunAreaPolygon(coordinates: coordinates, count: coordinates.count)
            mapView.insertOverlay(polygon, at: 0)
        }

        func recenterIfRequested(on mapView: MKMapView) {
            guard parent.recenterRequest != lastRecenterRequest else { return }
            lastRecenterRequest = parent.recenterRequest
            switch locationManager.authorizationStatus {
            case .notDetermined:
                locationManager.requestWhenInUseAuthorization()
            case .authorizedAlways, .authorizedWhenInUse:
                mapView.setUserTrackingMode(.follow, animated: true)
            default:
                break
            }
        }

        // MARK: - Routing

        func syncRoute(on mapView: MKMapView) {
            self.mapView = mapView
            positionInitialRegion(on: mapView, userCoordinate: mapView.userLocation.location?.coordinate)
            fitRouteIfRequested(on: mapView)

            let waypoints = parent.waypoints
            let signature = mapSignature(for: waypoints)
            guard signature != waypointSignature else {
                renderRouteIfNeeded(on: mapView)
                return
            }

            let isFirstSync = !hasSyncedWaypoints
            hasSyncedWaypoints = true
            waypointSignature = signature
            refreshAnnotations(on: mapView)

            guard waypoints.count > 1 else {
                directionsTask?.cancel()
                directionsTask = nil
                activeRouteRequestSignature = ""
                publish(route: waypoints.map(\.plannerPoint), status: .idle)
                renderRouteIfNeeded(on: mapView)
                return
            }

            if isFirstSync, parent.status.isReady, routeMatchesEndpoints(of: waypoints) {
                // An existing route was passed in for these points, so show it as it is.
                renderRouteIfNeeded(on: mapView)
                return
            }

            calculateRoute(for: waypoints, signature: signature, on: mapView)
        }

        private func calculateRoute(for waypoints: [CLLocation], signature: String, on mapView: MKMapView) {
            guard signature != activeRouteRequestSignature else { return }

            directionsTask?.cancel()
            activeRouteRequestSignature = signature
            directionsTask = Task { [weak self, weak mapView] in
                self?.parent.status = .calculating

                let result: PlannedWalkingRoute
                do {
                    result = try await WalkingRouteService.shared.route(through: waypoints)
                } catch {
                    return
                }

                guard let self, !Task.isCancelled, self.activeRouteRequestSignature == signature else { return }
                self.activeRouteRequestSignature = ""
                self.parent.resolvedRoute = result.locations
                self.parent.status = .ready(straightLegs: result.straightLegCount)
                if let mapView {
                    self.renderRouteIfNeeded(on: mapView)
                }
            }
        }

        /// Updates the bindings after the current view update, so SwiftUI isn't changed mid-update.
        private func publish(route: [CLLocation], status: RoutePlannerStatus) {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.parent.resolvedRoute = route
                self.parent.status = status
            }
        }

        private func routeMatchesEndpoints(of waypoints: [CLLocation]) -> Bool {
            let route = parent.resolvedRoute
            guard route.count > 1,
                  let firstWaypoint = waypoints.first,
                  let lastWaypoint = waypoints.last,
                  let firstRoutePoint = route.first,
                  let lastRoutePoint = route.last else {
                return false
            }
            return firstRoutePoint.distance(from: firstWaypoint) < 50
                && lastRoutePoint.distance(from: lastWaypoint) < 50
        }

        private func renderRouteIfNeeded(on mapView: MKMapView) {
            let route = parent.resolvedRoute
            let signature = mapSignature(for: route)
            guard renderedRouteSignature != signature else { return }

            renderedRouteSignature = signature
            // Leave the run area and any area being drawn in place.
            mapView.removeOverlays(mapView.overlays.filter { $0 is PlannedRoutePolyline })
            guard route.count > 1 else { return }

            let coordinates = route.map(\.coordinate)
            let polyline = PlannedRoutePolyline(coordinates: coordinates, count: coordinates.count)
            mapView.addOverlay(polyline, level: .aboveRoads)
        }

        // MARK: - Markers

        private func refreshAnnotations(on mapView: MKMapView) {
            mapView.removeAnnotations(mapView.annotations.filter { !($0 is MKUserLocation) })

            let waypoints = parent.waypoints
            let isLoop = waypoints.isClosedLoop
            let annotations = waypoints.enumerated().compactMap { index, location -> RouteWaypointAnnotation? in
                let kind = RouteWaypointAnnotation.Kind(index: index, count: waypoints.count, isLoop: isLoop)
                // A loop's finish sits on its start, so one marker stands for both.
                if isLoop, kind == .finish { return nil }
                return RouteWaypointAnnotation(coordinate: location.coordinate, index: index, kind: kind)
            }
            mapView.addAnnotations(annotations)
        }

        private func annotation(for index: Int, in mapView: MKMapView) -> RouteWaypointAnnotation? {
            mapView.annotations.compactMap { $0 as? RouteWaypointAnnotation }.first { $0.index == index }
        }

        private func nearestWaypointIndex(to point: CGPoint, in mapView: MKMapView) -> Int? {
            let waypoints = parent.waypoints
            let lastSelectableIndex = waypoints.isClosedLoop ? waypoints.count - 2 : waypoints.count - 1
            guard lastSelectableIndex >= 0 else { return nil }

            return waypoints.prefix(lastSelectableIndex + 1).enumerated().compactMap { index, location -> (Int, CGFloat)? in
                let waypointPoint = mapView.convert(location.coordinate, toPointTo: mapView)
                let distance = hypot(point.x - waypointPoint.x, point.y - waypointPoint.y)
                guard distance <= markerHitRadius else { return nil }
                return (index, distance)
            }
            .min { $0.1 < $1.1 }?
            .0
        }

        /// When a tap lands on the drawn route, returns where to insert a point so it joins the
        /// two points on either side of the tap, instead of adding it to the end.
        private func insertionIndex(forTapAt point: CGPoint, in mapView: MKMapView) -> Int? {
            let waypoints = parent.waypoints
            let route = parent.resolvedRoute
            guard waypoints.count > 1, route.count > 1 else { return nil }

            let screenPoints = route.map { mapView.convert($0.coordinate, toPointTo: mapView) }
            var nearestRouteIndex: Int?
            var nearestDistance = CGFloat.greatestFiniteMagnitude
            for index in 0..<(screenPoints.count - 1) {
                let distance = point.distance(toSegmentFrom: screenPoints[index], to: screenPoints[index + 1])
                if distance < nearestDistance {
                    nearestDistance = distance
                    nearestRouteIndex = index
                }
            }

            guard let nearestRouteIndex, nearestDistance <= routeLineHitRadius else { return nil }

            let anchors = route.nearestIndices(of: waypoints)
            var leg = 0
            for (waypointIndex, anchor) in anchors.enumerated() where anchor <= nearestRouteIndex {
                leg = waypointIndex
            }
            return min(leg + 1, waypoints.count - 1)
        }

        // MARK: - Map position

        private func positionInitialRegion(on mapView: MKMapView, userCoordinate: CLLocationCoordinate2D?) {
            if !hasPositionedInitialRegion, parent.waypoints.count > 1 || parent.resolvedRoute.count > 1 {
                hasPositionedInitialRegion = true
                hasPositionedOnUserLocation = true
                fitRoute(on: mapView, animated: false)
                return
            }

            if hasPositionedInitialRegion {
                guard !hasPositionedOnUserLocation, parent.waypoints.isEmpty, userCoordinate != nil else { return }
            }
            hasPositionedInitialRegion = true
            hasPositionedOnUserLocation = userCoordinate != nil && parent.waypoints.isEmpty

            let center = parent.waypoints.first?.coordinate
                ?? userCoordinate
                ?? locationManager.location?.coordinate
                ?? CLLocationCoordinate2D(latitude: -33.9249, longitude: 18.4241)
            mapView.setRegion(
                MKCoordinateRegion(
                    center: center,
                    span: MKCoordinateSpan(latitudeDelta: 0.025, longitudeDelta: 0.025)
                ),
                animated: false
            )
        }

        private func fitRouteIfRequested(on mapView: MKMapView) {
            guard parent.fitRequest != lastFitRequest else { return }
            lastFitRequest = parent.fitRequest
            hasPositionedInitialRegion = true
            hasPositionedOnUserLocation = true
            fitRoute(on: mapView, animated: true)
        }

        private func fitRoute(on mapView: MKMapView, animated: Bool) {
            let coordinates = (parent.resolvedRoute + parent.waypoints).map(\.coordinate) + parent.area
            guard coordinates.count > 1 else { return }

            var rect = MKPolyline(coordinates: coordinates, count: coordinates.count).boundingMapRect
            // Don't zoom in further than about 500 m across.
            let minimumSize = 500 * MKMapPointsPerMeterAtLatitude(coordinates[0].latitude)
            rect = rect.insetBy(
                dx: -max(0, (minimumSize - rect.size.width) / 2),
                dy: -max(0, (minimumSize - rect.size.height) / 2)
            )

            let safeArea = mapView.safeAreaInsets
            let padding = UIEdgeInsets(
                top: safeArea.top + 40,
                left: safeArea.left + 32,
                bottom: safeArea.bottom + parent.bottomObstruction + 32,
                right: safeArea.right + 64
            )
            mapView.userTrackingMode = .none
            let bounds = mapView.bounds.size
            guard bounds.width > padding.left + padding.right + 80,
                  bounds.height > padding.top + padding.bottom + 80 else {
                // The map hasn't been laid out yet, so there's nothing to pad against.
                var region = MKCoordinateRegion(rect)
                region.span.latitudeDelta *= 1.35
                region.span.longitudeDelta *= 1.35
                mapView.setRegion(region, animated: animated)
                return
            }
            mapView.setVisibleMapRect(rect, edgePadding: padding, animated: animated)
        }

        // MARK: - Location

        private func reportUserLocation(_ location: CLLocation) {
            if let lastReportedUserLocation, lastReportedUserLocation.distance(from: location) < 25 {
                return
            }
            lastReportedUserLocation = location
            parent.onUserLocationChange?(location)
        }

        func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
            guard let mapView else { return }
            switch manager.authorizationStatus {
            case .authorizedAlways, .authorizedWhenInUse:
                manager.requestLocation()
            default:
                positionInitialRegion(on: mapView, userCoordinate: nil)
            }
        }

        func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
            guard let location = locations.last else { return }
            reportUserLocation(location)
            guard let mapView else { return }
            positionInitialRegion(on: mapView, userCoordinate: location.coordinate)
        }

        func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
            guard let mapView else { return }
            positionInitialRegion(on: mapView, userCoordinate: nil)
        }

        // MARK: - MKMapViewDelegate

        func mapView(_ mapView: MKMapView, didUpdate userLocation: MKUserLocation) {
            guard let location = userLocation.location else { return }
            reportUserLocation(location)
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let area = overlay as? RunAreaPolygon {
                let renderer = MKPolygonRenderer(polygon: area)
                renderer.fillColor = UIColor.systemGreen.withAlphaComponent(0.12)
                renderer.strokeColor = UIColor.systemGreen.withAlphaComponent(0.85)
                renderer.lineWidth = 2
                renderer.lineDashPattern = [6, 4]
                return renderer
            }

            if let sketch = overlay as? SketchPolyline {
                let renderer = MKPolylineRenderer(polyline: sketch)
                renderer.strokeColor = parent.sketchColor
                renderer.lineWidth = 4
                renderer.lineJoin = .round
                renderer.lineCap = .round
                return renderer
            }

            guard let polyline = overlay as? MKPolyline else {
                return MKOverlayRenderer(overlay: overlay)
            }

            let renderer = MKPolylineRenderer(polyline: polyline)
            renderer.strokeColor = UIColor.systemBlue.withAlphaComponent(0.82)
            renderer.lineWidth = 5
            renderer.lineJoin = .round
            renderer.lineCap = .round
            return renderer
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let waypoint = annotation as? RouteWaypointAnnotation else { return nil }

            let identifier = "RoutePlannerPoint"
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? MKMarkerAnnotationView
                ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: identifier)
            view.annotation = annotation
            view.canShowCallout = false
            view.isDraggable = false
            view.displayPriority = .required

            switch waypoint.kind {
            case .start:
                view.markerTintColor = .systemGreen
                view.glyphText = nil
                view.glyphImage = UIImage(systemName: "figure.run")
            case .loopStart:
                view.markerTintColor = .systemGreen
                view.glyphText = nil
                view.glyphImage = UIImage(systemName: "arrow.triangle.2.circlepath")
            case .finish:
                view.markerTintColor = .systemRed
                view.glyphText = nil
                view.glyphImage = UIImage(systemName: "flag.checkered")
            case .via:
                view.markerTintColor = .systemBlue
                view.glyphImage = nil
                view.glyphText = "\(waypoint.index + 1)"
            }

            return view
        }

        // MARK: - UIGestureRecognizerDelegate

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === areaDrawGesture {
                return isSketching
            }

            guard let panGesture = gestureRecognizer as? UIPanGestureRecognizer,
                  let mapView = gestureRecognizer.view as? MKMapView else {
                return true
            }

            guard !isSketching,
                  panGesture.numberOfTouches <= 1,
                  nearestWaypointIndex(to: panGesture.location(in: mapView), in: mapView) != nil else {
                return false
            }

            let velocity = panGesture.velocity(in: mapView)
            let dominantVelocity = max(abs(velocity.x), abs(velocity.y))
            return dominantVelocity < 650
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === areaDrawGesture || otherGestureRecognizer === areaDrawGesture {
                return false
            }
            guard gestureRecognizer is UIPanGestureRecognizer else { return true }
            return draggedWaypointIndex == nil
        }

        // MARK: - Helpers

        private func mapSignature(for route: [CLLocation]) -> String {
            guard !route.isEmpty else {
                return "empty"
            }

            return route
                .map { WalkingRouteService.coordinateKey($0.coordinate) }
                .joined(separator: "|")
        }
    }
}

/// The walking route, kept apart from the area overlays so redrawing one leaves the others.
private final class PlannedRoutePolyline: MKPolyline {}
/// The line under the finger while an area or a rough route is being drawn.
private final class SketchPolyline: MKPolyline {}
/// The area generated routes stay in.
private final class RunAreaPolygon: MKPolygon {}

private final class RouteWaypointAnnotation: NSObject, MKAnnotation {
    enum Kind {
        case start
        case loopStart
        case finish
        case via

        init(index: Int, count: Int, isLoop: Bool) {
            if index == 0 {
                self = isLoop ? .loopStart : .start
            } else if index == count - 1 {
                self = .finish
            } else {
                self = .via
            }
        }

        func name(index: Int) -> String {
            switch self {
            case .start: return "Start"
            case .loopStart: return "Start and Finish"
            case .finish: return "Finish"
            case .via: return "Point \(index + 1)"
            }
        }
    }

    dynamic var coordinate: CLLocationCoordinate2D
    let index: Int
    let kind: Kind

    var title: String? {
        kind.name(index: index)
    }

    init(coordinate: CLLocationCoordinate2D, index: Int, kind: Kind) {
        self.coordinate = coordinate
        self.index = index
        self.kind = kind
    }
}

// MARK: - Planner sheet

struct RoutePlannerSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draftWaypoints: [CLLocation]
    @State private var resolvedRoute: [CLLocation]
    @State private var status: RoutePlannerStatus
    @State private var waypointHistory: [[CLLocation]] = []
    @State private var displayMode: RouteMapDisplayMode = .standard
    @State private var fitRequest = 0
    @State private var currentLocation: CLLocation?
    @State private var waypointPendingRemoval: Int?
    @State private var showingGenerator = false
    @State private var lastGeneration: RouteGenerationSettings?
    @State private var generationTask: Task<Void, Never>?
    @State private var generationID = 0
    @State private var isGenerating = false
    @State private var generationMessage: String?
    @State private var generationError: String?
    @State private var area: [CLLocationCoordinate2D]
    @State private var sketchMode: SketchMode?
    @State private var reopenGeneratorAfterDrawing = false
    @State private var recenterRequest = 0
    @State private var panelHeight: CGFloat = 0

    let tintColor: Color
    let suggestedDistanceKilometers: Double?
    let onSave: ([CLLocation], [CLLocation]) -> Void

    init(
        route: [CLLocation],
        waypoints: [CLLocation]? = nil,
        tintColor: Color,
        suggestedDistanceKilometers: Double? = nil,
        onSave: @escaping ([CLLocation], [CLLocation]) -> Void
    ) {
        // Routes saved before waypoints were stored use every GPS point as a waypoint, which
        // would mean hundreds of markers and direction requests. Keep a few points along it instead.
        let sourceWaypoints = waypoints ?? route
        let initialWaypoints = sourceWaypoints.count > 25
            ? sourceWaypoints.plannerControlPoints()
            : sourceWaypoints
        _draftWaypoints = State(initialValue: initialWaypoints)
        _resolvedRoute = State(initialValue: route)
        _status = State(initialValue: route.count > 1 && initialWaypoints.count > 1 ? .ready(straightLegs: 0) : .idle)
        // The last area drawn is kept, since people tend to run in the same places.
        _area = State(initialValue: Self.loadSavedArea())
        self.tintColor = tintColor
        self.suggestedDistanceKilometers = suggestedDistanceKilometers
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            ZStack {
                RoutePlannerMapView(
                    waypoints: $draftWaypoints,
                    resolvedRoute: $resolvedRoute,
                    status: $status,
                    displayMode: displayMode,
                    fitRequest: fitRequest,
                    area: area,
                    isSketching: sketchMode != nil,
                    sketchColor: sketchMode == .route ? .systemBlue : .systemGreen,
                    recenterRequest: recenterRequest,
                    bottomObstruction: panelHeight + 8,
                    onWaypointsWillChange: storeUndoState,
                    onWaypointTapped: { waypointPendingRemoval = $0 },
                    onUserLocationChange: { currentLocation = $0 },
                    onSketchFinished: sketchFinished
                )
                .ignoresSafeArea()

                VStack(spacing: 0) {
                    HStack {
                        Spacer()
                        if sketchMode == nil {
                            mapControls
                        }
                    }
                    Spacer(minLength: 0)
                    bottomPanel
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.size.height
                        } action: { height in
                            panelHeight = height
                        }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 8)
                .glassEffectContainer(spacing: 12)
            }
            .navigationTitle("Plan Route")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        generationTask?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use Route") {
                        onSave(routeToSave, draftWaypoints)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canUseRoute || sketchMode != nil)
                }
            }
            .sheet(isPresented: $showingGenerator) {
                RouteGeneratorSheet(
                    pointCount: draftWaypoints.count,
                    startAndFinishAreApart: startAndFinishAreApart,
                    hasCurrentLocation: currentLocation != nil,
                    hasArea: runArea != nil,
                    suggestedDistanceKilometers: suggestedDistanceKilometers,
                    tintColor: tintColor,
                    onDrawArea: {
                        startDrawingArea(reopenGenerator: true)
                    }
                ) { settings in
                    generateRoute(settings)
                }
            }
            .confirmationDialog(
                pendingRemovalTitle,
                isPresented: isConfirmingRemoval,
                titleVisibility: .visible
            ) {
                if let index = waypointPendingRemoval {
                    Button("Remove \(pointName(at: index))", role: .destructive) {
                        removeWaypoint(at: index)
                    }
                }
                Button("Cancel", role: .cancel) {
                    waypointPendingRemoval = nil
                }
            }
            .onDisappear {
                generationTask?.cancel()
            }
            .animation(.snappy, value: sketchMode)
            .animation(.snappy, value: lastGeneration != nil)
        }
        .tint(tintColor)
    }

    // MARK: - Panels

    /// A floating card over the bottom of the map, like the one in Apple Maps.
    private var bottomPanel: some View {
        Group {
            if let sketchMode {
                sketchPanel(for: sketchMode)
            } else {
                editingPanel
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .plannerPanelBackground()
    }

    private var editingPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(distanceTitle)
                        .font(.title2.weight(.bold))
                        .fontDesign(.rounded)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    Text(routeDetailText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)

                if status == .calculating || isGenerating {
                    ProgressView()
                } else if let lastGeneration {
                    Button {
                        var next = lastGeneration
                        next.variation += 1
                        generateRoute(next)
                    } label: {
                        Label("Try Another", systemImage: "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                    }
                    .plannerSecondaryButton()
                    .controlSize(.small)
                }

                Button {
                    undoLastPoint()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 18, height: 18)
                }
                .plannerSecondaryButton()
                .buttonBorderShape(.circle)
                .controlSize(.small)
                .disabled(!canUndo || isGenerating)
                .accessibilityLabel("Undo")
            }

            Text(footnoteText)
                .font(.footnote)
                .foregroundStyle(generationError == nil ? Color.secondary : Color.red)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Button {
                    showingGenerator = true
                } label: {
                    Label("Generate Route", systemImage: "wand.and.stars")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .plannerPrimaryButton()
                .disabled(isGenerating)

                Button {
                    startSketching(.route)
                } label: {
                    PlannerIcon(systemName: "scribble.variable")
                }
                .plannerCircleButton()
                .disabled(isGenerating)
                .accessibilityLabel("Sketch a route")
                .accessibilityHint("Draw a rough line on the map and it becomes a route on walking paths.")

                areaButton
                    .disabled(isGenerating)

                moreMenu
                    .disabled(isGenerating)
            }
        }
    }

    private func sketchPanel(for mode: SketchMode) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: mode == .route ? "scribble.variable" : "lasso")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(mode == .route ? Color.blue : Color.green)
                VStack(alignment: .leading, spacing: 4) {
                    Text(mode == .route ? "Sketch Your Route" : "Draw Your Running Area")
                        .font(.headline)
                    Text(sketchInstructions(for: mode))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let generationError {
                Text(generationError)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                stopSketching()
            } label: {
                Text("Cancel")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .plannerSecondaryButton()
            .controlSize(.large)
        }
    }

    private func sketchInstructions(for mode: SketchMode) -> String {
        switch mode {
        case .area:
            return "Drag one finger around where you want to run, then lift it to finish."
        case .route:
            let base = "Draw roughly where you want to run with one finger. When you lift it, the line becomes a route on walking paths. End where you started for a loop."
            return draftWaypoints.isEmpty ? base : base + " It replaces your current points."
        }
    }

    /// Map style and location, floating at the top right like Apple Maps.
    private var mapControls: some View {
        VStack(spacing: 10) {
            Button {
                displayMode = displayMode == .standard ? .satellite : .standard
            } label: {
                PlannerIcon(systemName: displayMode == .standard ? "globe.europe.africa" : "map")
            }
            .plannerCircleButton()
            .accessibilityLabel(displayMode == .standard ? "Show satellite map" : "Show standard map")

            Button {
                recenterRequest += 1
            } label: {
                PlannerIcon(systemName: "location")
            }
            .plannerCircleButton()
            .accessibilityLabel("Show my location")
        }
    }

    private var moreMenu: some View {
        Menu {
            Button {
                closeLoop()
            } label: {
                Label("Return to Start", systemImage: "arrow.triangle.capsulepath")
            }
            .disabled(!canCloseLoop)

            Button {
                fitRequest += 1
            } label: {
                Label("Show Whole Route", systemImage: "arrow.up.left.and.arrow.down.right")
            }
            .disabled(draftWaypoints.count < 2 && area.isEmpty)

            Divider()

            Button(role: .destructive) {
                clearRoute()
            } label: {
                Label("Clear Route", systemImage: "trash")
            }
            .disabled(draftWaypoints.isEmpty)
        } label: {
            PlannerIcon(systemName: "ellipsis")
        }
        .plannerCircleButton()
        .accessibilityLabel("More")
    }

    // MARK: - Route state

    private var routeToSave: [CLLocation] {
        resolvedRoute
    }

    private var canUseRoute: Bool {
        routeIsReady && !isGenerating
    }

    private var distanceTitle: String {
        if isGenerating {
            return "Generating…"
        }
        guard draftWaypoints.count > 1 else {
            return "Plan a Route"
        }
        guard resolvedRoute.count > 1, routeIsReady else {
            return "Finding Route…"
        }
        return String(format: "%.2f km", routeToSave.routeDistanceKilometers)
    }

    private var routeDetailText: String {
        let pointCount = draftWaypoints.isClosedLoop ? draftWaypoints.count - 1 : draftWaypoints.count
        let points = pointCount == 1 ? "1 point" : "\(pointCount) points"
        var parts: [String] = []
        if pointCount > 0 {
            parts.append(points)
        }
        if draftWaypoints.isClosedLoop {
            parts.append("Loop")
        }
        if !area.isEmpty {
            parts.append("Area set")
        }
        return parts.isEmpty ? "Walking paths and roads" : parts.joined(separator: " · ")
    }

    private var footnoteText: String {
        if let generationError {
            return generationError
        }
        if case .ready(let straightLegs) = status, straightLegs > 0, draftWaypoints.count > 1 {
            let sections = straightLegs == 1 ? "1 section" : "\(straightLegs) sections"
            return "\(sections) couldn't follow walking paths, so \(straightLegs == 1 ? "it's" : "they're") drawn as a straight line. Moving the nearby points can help."
        }
        if let generationMessage {
            return generationMessage
        }
        if draftWaypoints.isEmpty {
            if runArea != nil {
                return "Generate a route around your green area, sketch a rough line, or tap the map to set a start."
            }
            return "Tap the map to set a start, sketch a rough line with the pen, or generate a route for a set distance. The lasso marks where you want to run."
        }
        if draftWaypoints.count == 1 {
            return "Tap the map to add the next point. Routes follow walking roads and paths."
        }
        return "Tap the route to add a point in between. Drag a marker to move it, or tap it to remove it."
    }

    @ViewBuilder
    private var areaButton: some View {
        if area.isEmpty {
            Button {
                startDrawingArea(reopenGenerator: false)
            } label: {
                PlannerIcon(systemName: "lasso")
            }
            .plannerCircleButton()
            .accessibilityLabel("Draw running area")
        } else {
            Menu {
                Button {
                    startDrawingArea(reopenGenerator: false)
                } label: {
                    Label("Redraw Area", systemImage: "lasso")
                }
                Button(role: .destructive) {
                    removeArea()
                } label: {
                    Label("Remove Area", systemImage: "xmark.circle")
                }
            } label: {
                PlannerIcon(systemName: "lasso")
            }
            .plannerCircleButton(isActive: true)
            .accessibilityLabel("Running area")
            .accessibilityHint("An area is set. Opens options to redraw or remove it.")
        }
    }

    private var routeIsReady: Bool {
        guard status.isReady,
              draftWaypoints.count > 1,
              resolvedRoute.count > 1,
              let firstWaypoint = draftWaypoints.first,
              let lastWaypoint = draftWaypoints.last,
              let firstRoutePoint = resolvedRoute.first,
              let lastRoutePoint = resolvedRoute.last else {
            return false
        }

        return firstRoutePoint.distance(from: firstWaypoint) < 50
            && lastRoutePoint.distance(from: lastWaypoint) < 50
    }

    private var startAndFinishAreApart: Bool {
        guard draftWaypoints.count > 1,
              let first = draftWaypoints.first,
              let last = draftWaypoints.last else {
            return false
        }
        return first.distance(from: last) >= 75
    }

    private var canCloseLoop: Bool {
        draftWaypoints.count > 1 && !draftWaypoints.isClosedLoop
    }

    // MARK: - Editing

    private func undoLastPoint() {
        clearGenerationNotes()
        if let previousWaypoints = waypointHistory.popLast() {
            draftWaypoints = previousWaypoints
        } else if !draftWaypoints.isEmpty {
            draftWaypoints.removeLast()
        }
    }

    private var canUndo: Bool {
        !waypointHistory.isEmpty || !draftWaypoints.isEmpty
    }

    private func storeUndoState(_ waypoints: [CLLocation]) {
        clearGenerationNotes()
        waypointHistory.append(waypoints)
    }

    private func clearRoute() {
        storeUndoState(draftWaypoints)
        lastGeneration = nil
        draftWaypoints.removeAll()
        resolvedRoute.removeAll()
    }

    private func closeLoop() {
        guard let first = draftWaypoints.first, canCloseLoop else { return }
        storeUndoState(draftWaypoints)
        draftWaypoints.append(first.plannerPoint)
    }

    private func removeWaypoint(at index: Int) {
        waypointPendingRemoval = nil
        guard draftWaypoints.indices.contains(index) else { return }
        storeUndoState(draftWaypoints)

        var updated = draftWaypoints
        let isLoop = updated.isClosedLoop
        updated.remove(at: index)
        if isLoop, index == 0, let newStart = updated.first, updated.count > 2 {
            // Removing a loop's start moves both its start and finish to the next point.
            updated[updated.count - 1] = newStart.plannerPoint
        }
        draftWaypoints = updated
    }

    private var isConfirmingRemoval: Binding<Bool> {
        Binding(
            get: { waypointPendingRemoval != nil },
            set: { if !$0 { waypointPendingRemoval = nil } }
        )
    }

    private var pendingRemovalTitle: String {
        guard let index = waypointPendingRemoval else { return "Remove point?" }
        return "Remove \(pointName(at: index).lowercased())?"
    }

    private func pointName(at index: Int) -> String {
        let kind = RouteWaypointAnnotation.Kind(
            index: index,
            count: draftWaypoints.count,
            isLoop: draftWaypoints.isClosedLoop
        )
        return kind.name(index: index)
    }

    // MARK: - Run area

    private var runArea: RunArea? {
        RunArea(coordinates: area)
    }

    private func startDrawingArea(reopenGenerator: Bool) {
        reopenGeneratorAfterDrawing = reopenGenerator
        startSketching(.area)
    }

    private func startSketching(_ mode: SketchMode) {
        clearGenerationNotes()
        if mode == .route {
            reopenGeneratorAfterDrawing = false
        }
        sketchMode = mode
    }

    private func stopSketching() {
        sketchMode = nil
        generationError = nil
        if reopenGeneratorAfterDrawing {
            reopenGeneratorAfterDrawing = false
            showingGenerator = true
        }
    }

    private func sketchFinished(_ line: [CLLocationCoordinate2D]) {
        switch sketchMode {
        case .area:
            areaDrawn(line)
        case .route:
            routeSketched(line)
        case nil:
            break
        }
    }

    /// Turns a rough line into route points; directions between them follow real paths.
    private func routeSketched(_ line: [CLLocationCoordinate2D]) {
        guard let points = RouteSketch.waypoints(from: line) else {
            generationError = "That line is too short. Draw roughly the whole way you want to run."
            return
        }
        generationTask?.cancel()
        isGenerating = false
        storeUndoState(draftWaypoints)
        lastGeneration = nil
        draftWaypoints = points
        sketchMode = nil
        generationError = nil
        generationMessage = "Your sketch now follows walking paths. Drag a point to fix any part, or sketch again."
        fitRequest += 1
    }

    private func areaDrawn(_ outline: [CLLocationCoordinate2D]) {
        guard RunArea(coordinates: outline) != nil else {
            generationError = "That area is too small. Draw a bigger loop around where you want to run."
            return
        }
        area = outline
        Self.saveArea(outline)
        sketchMode = nil
        generationError = nil
        if reopenGeneratorAfterDrawing {
            reopenGeneratorAfterDrawing = false
            showingGenerator = true
        } else {
            generationMessage = "Area set. Tap Generate for a route that stays inside it."
        }
    }

    private func removeArea() {
        area = []
        Self.saveArea([])
        clearGenerationNotes()
    }

    private static let savedAreaKey = "routePlannerSavedArea"

    private static func loadSavedArea() -> [CLLocationCoordinate2D] {
        guard let saved = UserDefaults.standard.string(forKey: savedAreaKey), !saved.isEmpty else { return [] }
        let coordinates = saved.split(separator: ";").compactMap { pair -> CLLocationCoordinate2D? in
            let parts = pair.split(separator: ",")
            guard parts.count == 2,
                  let latitude = Double(parts[0]),
                  let longitude = Double(parts[1]) else { return nil }
            return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        }
        return RunArea(coordinates: coordinates) == nil ? [] : coordinates
    }

    private static func saveArea(_ coordinates: [CLLocationCoordinate2D]) {
        let value = coordinates
            .map { String(format: "%.6f,%.6f", $0.latitude, $0.longitude) }
            .joined(separator: ";")
        UserDefaults.standard.set(value, forKey: savedAreaKey)
    }

    // MARK: - Generating

    private func generateRoute(_ settings: RouteGenerationSettings) {
        let stayArea = settings.staysInArea ? runArea : nil
        if settings.staysInArea, stayArea == nil {
            generationError = "Draw an area first, or turn off Stay Inside My Area."
            return
        }

        let start: CLLocation?
        let finish: CLLocation?
        switch settings.shape {
        case .loop:
            if let first = draftWaypoints.first {
                start = first
            } else if let currentLocation, stayArea?.contains(currentLocation.coordinate) ?? true {
                start = currentLocation
            } else if let stayArea {
                // You're not in the area right now, so start the loop in the middle of it.
                start = CLLocation(latitude: stayArea.interiorPoint.latitude, longitude: stayArea.interiorPoint.longitude)
            } else {
                start = nil
            }
            finish = nil
        case .startToFinish:
            start = draftWaypoints.first
            finish = draftWaypoints.count > 1 ? draftWaypoints.last : nil
        }

        guard let start else {
            generationError = "Tap the map to set a start point first."
            return
        }
        if settings.shape == .startToFinish, finish == nil {
            generationError = RouteGenerationError.missingFinish.errorDescription
            return
        }

        generationTask?.cancel()
        generationID += 1
        let currentID = generationID
        isGenerating = true
        generationError = nil
        generationMessage = nil

        let request = RouteGenerationRequest(
            shape: settings.shape,
            start: start,
            finish: finish,
            targetMeters: settings.distanceKilometers * 1000,
            variation: settings.variation,
            area: stayArea
        )

        generationTask = Task {
            do {
                let generated = try await RouteGenerator().generate(request)
                guard currentID == generationID, !Task.isCancelled else { return }
                waypointHistory.append(draftWaypoints)
                draftWaypoints = generated.waypoints
                resolvedRoute = generated.route.locations
                status = .ready(straightLegs: generated.route.straightLegCount)
                lastGeneration = settings
                generationMessage = Self.message(for: generated, shape: settings.shape)
                fitRequest += 1
            } catch is CancellationError {
                return
            } catch {
                guard currentID == generationID else { return }
                generationError = error.localizedDescription
            }
            if currentID == generationID {
                isGenerating = false
            }
        }
    }

    private func clearGenerationNotes() {
        generationMessage = nil
        generationError = nil
    }

    private static func message(for generated: GeneratedRoute, shape: RouteGenerationShape) -> String {
        let actual = String(format: "%.2f", generated.distanceMeters / 1000)
        let target = String(format: "%.1f", generated.targetMeters / 1000)
        if generated.directPathIsLongerThanTarget {
            return "The shortest walking route from start to finish is \(actual) km, which is already longer than \(target) km."
        }
        let kind = shape == .loop || generated.waypoints.isClosedLoop ? "Loop" : "Route"
        var parts: [String]
        if generated.laps > 1 {
            parts = ["Your area fits a loop of about \(actual) km, so run it \(generated.laps) times for your \(target) km."]
        } else {
            parts = ["\(kind) of \(actual) km for your \(target) km target."]
        }
        if let outside = generated.fractionOutsideArea, outside > 0.05 {
            let percent = Int((outside * 100).rounded())
            parts.append("About \(percent)% of it is outside your area.")
        }
        return parts.joined(separator: " ")
    }
}

// MARK: - Planner styling

/// An icon sized the same in every round planner button.
private struct PlannerIcon: View {
    let systemName: String

    var body: some View {
        Image(systemName: systemName)
            .font(.body.weight(.semibold))
            .frame(width: 22, height: 22)
    }
}

private struct PlannerPanelBackground: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        } else {
            content
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                .shadow(color: .black.opacity(0.15), radius: 16, y: 4)
        }
    }
}

private struct PlannerPrimaryButton: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
        } else {
            content
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
        }
    }
}

private struct PlannerSecondaryButton: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
        } else {
            content
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
        }
    }
}

/// A round icon button. `isActive` fills it in, as for an area that is switched on.
private struct PlannerCircleButton: ViewModifier {
    var isActive: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            if isActive {
                content
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
                    .tint(.green)
            } else {
                content
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
            }
        } else {
            if isActive {
                content
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
                    .tint(.green)
            } else {
                content
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
            }
        }
    }
}

private extension View {
    func plannerPanelBackground() -> some View {
        modifier(PlannerPanelBackground())
    }

    func plannerPrimaryButton() -> some View {
        modifier(PlannerPrimaryButton())
    }

    func plannerSecondaryButton() -> some View {
        modifier(PlannerSecondaryButton())
    }

    func plannerCircleButton(isActive: Bool = false) -> some View {
        modifier(PlannerCircleButton(isActive: isActive))
    }
}

// MARK: - Generator sheet

/// What a finger drawn on the planner's map makes.
enum SketchMode: Equatable {
    /// An outline of where generated routes should stay.
    case area
    /// A rough line that becomes route points.
    case route
}

struct RouteGenerationSettings: Equatable {
    var shape: RouteGenerationShape
    var distanceKilometers: Double
    var variation: Int = 0
    var staysInArea: Bool = false
}

private struct RouteGeneratorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("routeGeneratorDistanceKilometers") private var savedDistanceKilometers = 5.0
    @State private var shape: RouteGenerationShape
    @State private var distanceKilometers: Double
    @State private var staysInArea: Bool

    let pointCount: Int
    let hasCurrentLocation: Bool
    let hasArea: Bool
    let tintColor: Color
    let onDrawArea: () -> Void
    let onGenerate: (RouteGenerationSettings) -> Void

    init(
        pointCount: Int,
        startAndFinishAreApart: Bool,
        hasCurrentLocation: Bool,
        hasArea: Bool,
        suggestedDistanceKilometers: Double?,
        tintColor: Color,
        onDrawArea: @escaping () -> Void,
        onGenerate: @escaping (RouteGenerationSettings) -> Void
    ) {
        self.pointCount = pointCount
        self.hasCurrentLocation = hasCurrentLocation
        self.hasArea = hasArea
        self.tintColor = tintColor
        self.onDrawArea = onDrawArea
        self.onGenerate = onGenerate
        _shape = State(initialValue: startAndFinishAreApart ? .startToFinish : .loop)
        _staysInArea = State(initialValue: hasArea)
        let saved = UserDefaults.standard.object(forKey: "routeGeneratorDistanceKilometers") as? Double
        let initialDistance = suggestedDistanceKilometers.flatMap { $0 > 0 ? $0 : nil } ?? saved ?? 5
        _distanceKilometers = State(initialValue: Self.clamped(initialDistance))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Shape", selection: $shape) {
                        ForEach(RouteGenerationShape.allCases) { shape in
                            Text(shape.rawValue).tag(shape)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                } footer: {
                    Text(pointsExplanation)
                }

                Section("Distance") {
                    HStack {
                        TextField(
                            "Distance",
                            value: $distanceKilometers,
                            format: .number.precision(.fractionLength(0...2))
                        )
                        .keyboardType(.decimalPad)
                        Text("km")
                            .foregroundStyle(.secondary)
                    }

                    Stepper(
                        "Adjust by 0.5 km",
                        value: $distanceKilometers,
                        in: Self.distanceRange,
                        step: 0.5
                    )
                }

                Section {
                    if hasArea {
                        Toggle("Stay Inside My Area", isOn: $staysInArea)
                    } else {
                        Button {
                            dismiss()
                            onDrawArea()
                        } label: {
                            Label("Draw an Area to Stay In", systemImage: "lasso")
                        }
                    }
                } header: {
                    Text("Area")
                } footer: {
                    Text(areaExplanation)
                }
            }
            .navigationTitle("Generate Route")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Generate") {
                        let distance = Self.clamped(distanceKilometers)
                        savedDistanceKilometers = distance
                        onGenerate(
                            RouteGenerationSettings(
                                shape: shape,
                                distanceKilometers: distance,
                                staysInArea: hasArea && staysInArea
                            )
                        )
                        dismiss()
                    }
                    .disabled(!canGenerate)
                }
            }
            .tint(tintColor)
        }
        .presentationDetents([.medium, .large])
    }

    private var canGenerate: Bool {
        guard distanceKilometers >= Self.distanceRange.lowerBound,
              distanceKilometers <= Self.distanceRange.upperBound else {
            return false
        }
        switch shape {
        case .loop:
            return pointCount > 0 || hasCurrentLocation || (hasArea && staysInArea)
        case .startToFinish:
            return pointCount > 1
        }
    }

    private var areaExplanation: String {
        guard hasArea else {
            return "Mark the streets or park you want to run in, and the route keeps to them."
        }
        guard staysInArea else {
            return "The route can go anywhere."
        }
        if shape == .loop {
            return "The route goes around the inside of your green area, lap after lap if it needs to, and comes back to the start."
        }
        return "The route goes around your green area, past the finish if it needs to, until it reaches the distance, then ends at your finish."
    }

    private var pointsExplanation: String {
        switch shape {
        case .loop:
            if pointCount > 0 {
                return "Starts and ends at your start point. Any other points on the map are replaced."
            }
            if hasArea, staysInArea {
                return hasCurrentLocation
                    ? "Starts and ends where you are if you're in your area, or in the middle of it if not."
                    : "Starts and ends in the middle of your area."
            }
            if hasCurrentLocation {
                return "Starts and ends at your current location."
            }
            return "Tap the map to set a start point first."
        case .startToFinish:
            if pointCount > 1 {
                return "Uses your first point as the start and your last point as the finish. Points in between are replaced."
            }
            return "Tap the map to add a start and a finish first."
        }
    }

    private static let distanceRange: ClosedRange<Double> = 0.5...60

    private static func clamped(_ distance: Double) -> Double {
        min(max(distance, distanceRange.lowerBound), distanceRange.upperBound)
    }
}

// MARK: - Helpers

extension Array where Element == CLLocation {
    var routeDistanceKilometers: Double {
        routeDistanceMeters / 1000
    }

    /// True when the last point returns to the first, as in a loop.
    var isClosedLoop: Bool {
        guard count > 2, let first, let last else { return false }
        return first.distance(from: last) < 10
    }

    /// A handful of points spread evenly along a long route, used as editable waypoints.
    func plannerControlPoints(maxCount: Int = 12, spacingMeters: Double = 400) -> [CLLocation] {
        guard count > maxCount, let first, let last else { return map(\.plannerPoint) }

        let total = routeDistanceMeters
        let legCount = Swift.min(Swift.max(Int((total / spacingMeters).rounded()), 1), maxCount - 1)
        let step = total / Double(legCount)
        var points = [first.plannerPoint]
        var travelled = 0.0
        var nextMark = step

        for (previous, next) in zip(self, dropFirst()) {
            travelled += previous.distance(from: next)
            while travelled >= nextMark, points.count < legCount {
                points.append(next.plannerPoint)
                nextMark += step
            }
        }

        points.append(last.plannerPoint)
        return points
    }

    /// For each target, the index of the nearest point in this route, searching forward so
    /// points that the route passes twice (such as a loop's start and finish) map in order.
    func nearestIndices(of targets: [CLLocation]) -> [Int] {
        var indices: [Int] = []
        var searchStart = 0
        for target in targets {
            guard searchStart < count else {
                indices.append(count - 1)
                continue
            }
            var bestIndex = searchStart
            var bestDistance = CLLocationDistance.greatestFiniteMagnitude
            for index in searchStart..<count {
                let distance = self[index].distance(from: target)
                if distance < bestDistance {
                    bestDistance = distance
                    bestIndex = index
                }
            }
            indices.append(bestIndex)
            searchStart = bestIndex
        }
        return indices
    }
}

private extension CGPoint {
    func distance(toSegmentFrom start: CGPoint, to end: CGPoint) -> CGFloat {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else {
            return hypot(x - start.x, y - start.y)
        }
        let t = Swift.max(0, Swift.min(1, ((x - start.x) * dx + (y - start.y) * dy) / lengthSquared))
        return hypot(x - (start.x + t * dx), y - (start.y + t * dy))
    }
}

#Preview {
    RoutePlannerSheetView(route: [], tintColor: .blue) { _, _ in }
}
