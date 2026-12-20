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
    /// While false, taps, drags and drawing on the map are ignored, for example while a drawn
    /// line is being matched to paths.
    var allowsEditing: Bool = true
    /// Called when the user lifts their finger after sketching, with the line and how many
    /// metres one screen point covers at the current zoom.
    var onSketchFinished: (([CLLocationCoordinate2D], Double) -> Void)?

    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView()
        mapView.delegate = context.coordinator
        mapView.mapType = displayMode.mapType
        mapView.showsUserLocation = true
        mapView.showsCompass = false
        mapView.showsScale = true
        // Only follow the user when there's no route to show yet.
        mapView.userTrackingMode = waypoints.isEmpty ? .follow : .none

        // A double tap zooms the map, so it must never also drop two points.
        let doubleTapGesture = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTapGesture.numberOfTapsRequired = 2
        doubleTapGesture.delegate = context.coordinator
        mapView.addGestureRecognizer(doubleTapGesture)

        // Press and hold a marker to pick it up, as in Maps, so a quick drag still moves the map.
        let markerPressGesture = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleMarkerPress(_:)))
        markerPressGesture.minimumPressDuration = 0.2
        markerPressGesture.allowableMovement = 12
        markerPressGesture.delegate = context.coordinator
        mapView.addGestureRecognizer(markerPressGesture)
        context.coordinator.markerPressGesture = markerPressGesture

        let tapGesture = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tapGesture.delegate = context.coordinator
        tapGesture.require(toFail: doubleTapGesture)
        tapGesture.require(toFail: markerPressGesture)
        mapView.addGestureRecognizer(tapGesture)

        let sketchGesture = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSketch(_:)))
        sketchGesture.delegate = context.coordinator
        sketchGesture.minimumNumberOfTouches = 1
        sketchGesture.maximumNumberOfTouches = 1
        sketchGesture.isEnabled = false
        mapView.addGestureRecognizer(sketchGesture)
        context.coordinator.sketchGesture = sketchGesture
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

    /// One section of the route between two neighbouring points.
    fileprivate struct PlannerLeg {
        var locations: [CLLocation]
        var style: RouteLegPolyline.Style
    }

    final class Coordinator: NSObject, MKMapViewDelegate, CLLocationManagerDelegate, UIGestureRecognizerDelegate {
        var parent: RoutePlannerMapView
        private let locationManager = CLLocationManager()
        private var waypointSignature = ""
        private var hasSyncedWaypoints = false
        private var lastFitRequest = 0
        private weak var mapView: MKMapView?
        private var hasPositionedInitialRegion = false
        private var hasPositionedOnUserLocation = false
        private var directionsTask: Task<Void, Never>?
        private var lastReportedUserLocation: CLLocation?
        private var renderedAreaSignature = ""
        private var lastRecenterRequest = 0

        /// Goes up each time the points change, so a late answer for older points is ignored.
        private var routeRevision = 0
        /// The revision whose directions have all come back.
        private var finishedRevision = -1
        /// One overlay per leg, in order, so each can be redrawn on its own.
        private var legOverlays: [RouteLegPolyline] = []
        /// Legs MapKit couldn't route, drawn as straight lines until it can.
        private var straightLegKeys: Set<String> = []
        /// Set when points were moved onto paths, so their markers glide there.
        private var animatesNextMarkerMove = false

        fileprivate weak var markerPressGesture: UILongPressGestureRecognizer?
        private var draggedWaypointIndex: Int?
        /// Where the finger sits relative to the marker's point, so the marker doesn't jump.
        private var dragOffset: CGPoint = .zero
        private var dragStartPoint: CGPoint = .zero
        private var dragHasMoved = false

        fileprivate weak var sketchGesture: UIPanGestureRecognizer?
        private var isSketching = false
        private var sketchCoordinates: [CLLocationCoordinate2D] = []
        private var lastSketchPoint: CGPoint?
        private var sketchOverlay: SketchPolyline?

        /// Points closer together than this, on screen, are skipped while sketching.
        private let sketchSpacing: CGFloat = 8
        private let maximumSketchPoints = 240

        /// Taps this close to the drawn route add a point between the two points it joins.
        private let routeLineHitRadius: CGFloat = 22
        /// Extra room around a marker that still counts as touching it.
        private let markerHitSlop: CGFloat = 10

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

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            // Only here so a single tap waits for it; the map zooms on its own.
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard !isSketching, parent.allowsEditing, draggedWaypointIndex == nil, let mapView = gesture.view as? MKMapView else { return }
            let point = gesture.location(in: mapView)
            let waypoints = parent.waypoints
            let isLoop = waypoints.isClosedLoop

            let location: CLLocation
            if let index = waypointIndex(at: point, in: mapView) {
                let isEnd = waypoints.count < 2 || index == waypoints.count - 1 || (isLoop && index == 0)
                if isEnd {
                    // The finish (or a loop's start): offer to remove it, as before.
                    parent.onWaypointTapped?(index)
                    return
                }
                // An earlier point: the route carries on back to it, so it can run back over
                // the same stretch. Tapping the start of a route that isn't a loop closes it.
                location = waypoints[index]
            } else {
                // Anywhere else, the line included: the route carries on to there, even when
                // that's back over part of the route already planned.
                let coordinate = mapView.convert(point, toCoordinateFrom: mapView)
                location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
            }

            parent.onWaypointsWillChange?(waypoints)
            var updated = waypoints
            if isLoop {
                // A loop carries on before it comes back to the start, so it stays a loop.
                updated.insert(location, at: waypoints.count - 1)
            } else {
                updated.append(location)
            }
            parent.waypoints = updated
        }

        @objc func handleMarkerPress(_ gesture: UILongPressGestureRecognizer) {
            guard let mapView = gesture.view as? MKMapView else { return }
            let point = gesture.location(in: mapView)

            switch gesture.state {
            case .began:
                guard !isSketching,
                      let index = waypointIndex(at: point, in: mapView),
                      parent.waypoints.indices.contains(index) else {
                    return
                }
                draggedWaypointIndex = index
                dragStartPoint = point
                dragHasMoved = false
                let markerPoint = mapView.convert(parent.waypoints[index].coordinate, toPointTo: mapView)
                dragOffset = CGPoint(x: markerPoint.x - point.x, y: markerPoint.y - point.y)
                mapView.isScrollEnabled = false
                mapView.userTrackingMode = .none
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                setMarker(at: index, lifted: true, in: mapView)
            case .changed:
                guard let index = draggedWaypointIndex else { return }
                if hypot(point.x - dragStartPoint.x, point.y - dragStartPoint.y) > 4 {
                    dragHasMoved = true
                }
                guard dragHasMoved else { return }
                let coordinate = draggedCoordinate(for: point, in: mapView)
                annotation(for: index, in: mapView)?.coordinate = coordinate
                previewDrag(of: index, to: coordinate, on: mapView)
            case .ended:
                guard let index = draggedWaypointIndex else { return }
                endDrag(of: index, in: mapView)
                guard parent.waypoints.indices.contains(index) else { return }
                guard dragHasMoved else {
                    // Held and let go without moving: same as a tap on the marker.
                    parent.onWaypointTapped?(index)
                    return
                }

                let isLoop = parent.waypoints.isClosedLoop
                let coordinate = draggedCoordinate(for: point, in: mapView)
                let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
                parent.onWaypointsWillChange?(parent.waypoints)
                var updated = parent.waypoints
                updated[index] = location
                if isLoop, index == 0 {
                    // Moving the start of a loop moves its finish with it.
                    updated[updated.count - 1] = location
                }
                parent.waypoints = updated
            case .cancelled, .failed:
                guard let index = draggedWaypointIndex else { return }
                endDrag(of: index, in: mapView)
                // Put the marker and the line back where they were.
                if parent.waypoints.indices.contains(index) {
                    annotation(for: index, in: mapView)?.coordinate = parent.waypoints[index].coordinate
                }
                renderLegs(currentLegs(for: parent.waypoints), on: mapView)
            default:
                break
            }
        }

        private func draggedCoordinate(for point: CGPoint, in mapView: MKMapView) -> CLLocationCoordinate2D {
            mapView.convert(CGPoint(x: point.x + dragOffset.x, y: point.y + dragOffset.y), toCoordinateFrom: mapView)
        }

        private func endDrag(of index: Int, in mapView: MKMapView) {
            draggedWaypointIndex = nil
            mapView.isScrollEnabled = !isSketching
            setMarker(at: index, lifted: false, in: mapView)
        }

        private func setMarker(at index: Int, lifted: Bool, in mapView: MKMapView) {
            guard let annotation = annotation(for: index, in: mapView),
                  let view = mapView.view(for: annotation) else { return }
            UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                view.transform = lifted ? CGAffineTransform(scaleX: 1.25, y: 1.25) : .identity
                view.alpha = lifted ? 0.9 : 1
            }
        }

        /// While a marker is dragged, its two legs follow the finger as straight dashed lines.
        private func previewDrag(of index: Int, to coordinate: CLLocationCoordinate2D, on mapView: MKMapView) {
            var points = parent.waypoints.map(\.coordinate)
            guard points.indices.contains(index), points.count > 1 else { return }
            let isLoop = parent.waypoints.isClosedLoop
            points[index] = coordinate
            var legs: Set<Int> = []
            if index > 0 { legs.insert(index - 1) }
            if index < points.count - 1 { legs.insert(index) }
            if isLoop, index == 0 {
                points[points.count - 1] = coordinate
                legs.insert(points.count - 2)
            }
            for leg in legs where legOverlays.indices.contains(leg) {
                let line = [points[leg], points[leg + 1]].map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) }
                replaceLeg(leg, with: PlannerLeg(locations: line, style: .pending), on: mapView)
            }
        }

        // MARK: - Sketching

        /// Switches between moving the map and drawing a line with one finger.
        func syncDrawingMode(on mapView: MKMapView) {
            let shouldDraw = parent.isSketching
            guard shouldDraw != isSketching else { return }
            isSketching = shouldDraw

            sketchGesture?.isEnabled = shouldDraw
            mapView.isScrollEnabled = !shouldDraw
            mapView.isZoomEnabled = !shouldDraw
            mapView.isRotateEnabled = !shouldDraw
            mapView.isPitchEnabled = !shouldDraw
            if shouldDraw {
                mapView.userTrackingMode = .none
                if let index = draggedWaypointIndex {
                    endDrag(of: index, in: mapView)
                }
            } else {
                clearSketch(on: mapView)
            }
        }

        @objc func handleSketch(_ gesture: UIPanGestureRecognizer) {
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
                // The line stays on the map while it's matched to paths.
                parent.onSketchFinished?(sketchCoordinates, metersPerPoint(on: mapView))
            case .cancelled, .failed:
                clearSketch(on: mapView)
            default:
                break
            }
        }

        /// How many metres one screen point covers in the middle of the map.
        private func metersPerPoint(on mapView: MKMapView) -> Double {
            let center = CGPoint(x: mapView.bounds.midX, y: mapView.bounds.midY)
            let a = mapView.convert(center, toCoordinateFrom: mapView)
            let b = mapView.convert(CGPoint(x: center.x + 100, y: center.y), toCoordinateFrom: mapView)
            let meters = CLLocation(latitude: a.latitude, longitude: a.longitude)
                .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
            return max(meters / 100, 0.1)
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

        // MARK: - Run area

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
            mapView.insertOverlay(polygon, at: 0, level: .aboveRoads)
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
            guard signature != waypointSignature else { return }

            let isFirstSync = !hasSyncedWaypoints
            hasSyncedWaypoints = true
            waypointSignature = signature
            routeRevision += 1
            let revision = routeRevision
            refreshAnnotations(on: mapView)

            guard waypoints.count > 1 else {
                directionsTask?.cancel()
                directionsTask = nil
                renderLegs([], on: mapView)
                publish(route: waypoints.map(\.plannerPoint), status: .idle, revision: revision)
                return
            }

            if isFirstSync, parent.status.isReady, routeMatchesEndpoints(of: waypoints) {
                // A saved route was passed in: reuse its shape rather than asking MapKit again.
                rememberLegs(of: parent.resolvedRoute, through: waypoints)
            }

            // Draw what's known straight away; legs still being worked out show as dashed lines.
            let legs = currentLegs(for: waypoints)
            renderLegs(legs, on: mapView)
            let route = WalkingRouteService.stitch(legs.map(\.locations))
            guard legs.contains(where: { $0.style == .pending }) else {
                directionsTask?.cancel()
                directionsTask = nil
                let straightLegs = legs.filter { $0.style == .straight }.count
                publish(route: route, status: .ready(straightLegs: straightLegs), revision: revision)
                moveOntoPaths(waypoints, legs: legs, revision: revision)
                return
            }

            publish(route: route, status: .calculating, revision: revision)
            calculateRoute(for: waypoints, revision: revision, on: mapView)
        }

        private func calculateRoute(for waypoints: [CLLocation], revision: Int, on mapView: MKMapView) {
            directionsTask?.cancel()
            directionsTask = Task { [weak self, weak mapView] in
                let result: PlannedWalkingRoute
                do {
                    result = try await WalkingRouteService.shared.route(through: waypoints) { [weak self, weak mapView] index, leg in
                        guard let self, let mapView, self.routeRevision == revision else { return }
                        self.legFinished(index, of: waypoints, leg: leg, on: mapView)
                    }
                } catch {
                    // Only cancellation ends up here, when the points changed again.
                    return
                }

                guard let self, !Task.isCancelled, self.routeRevision == revision else { return }
                self.finishedRevision = revision
                self.parent.resolvedRoute = result.locations
                self.parent.status = .ready(straightLegs: result.straightLegCount)
                let legs = self.currentLegs(for: waypoints)
                if let mapView {
                    self.renderLegs(legs, on: mapView)
                }
                self.moveOntoPaths(waypoints, legs: legs, revision: revision)
            }
        }

        /// Draws a leg as soon as MapKit answers for it, so a long route fills in piece by piece.
        private func legFinished(_ index: Int, of waypoints: [CLLocation], leg: [CLLocation]?, on mapView: MKMapView) {
            guard waypoints.indices.contains(index + 1) else { return }
            let source = waypoints[index]
            let destination = waypoints[index + 1]
            let key = WalkingRouteService.legKey(from: source.coordinate, to: destination.coordinate)
            if let leg {
                straightLegKeys.remove(key)
                replaceLeg(index, with: PlannerLeg(locations: leg, style: .path), on: mapView)
            } else {
                straightLegKeys.insert(key)
                replaceLeg(index, with: PlannerLeg(locations: [source.plannerPoint, destination.plannerPoint], style: .straight), on: mapView)
            }
        }

        /// Each leg from the cache, or a dashed straight line while MapKit is asked for it.
        fileprivate func currentLegs(for waypoints: [CLLocation]) -> [PlannerLeg] {
            zip(waypoints, waypoints.dropFirst()).map { source, destination -> PlannerLeg in
                if let cached = WalkingRouteService.shared.cachedLeg(from: source.coordinate, to: destination.coordinate) {
                    return PlannerLeg(locations: cached, style: .path)
                }
                let key = WalkingRouteService.legKey(from: source.coordinate, to: destination.coordinate)
                return PlannerLeg(
                    locations: [source.plannerPoint, destination.plannerPoint],
                    style: straightLegKeys.contains(key) ? .straight : .pending
                )
            }
        }

        /// Moves each point onto the path its route uses, so a point dropped beside a road, or
        /// dragged near one, sits on it. MapKit's walking directions start and end on the path
        /// nearest each point, which is where the point goes. Points next to straight legs stay.
        private func moveOntoPaths(_ waypoints: [CLLocation], legs: [PlannerLeg], revision: Int) {
            guard waypoints.count > 1, legs.count == waypoints.count - 1 else { return }
            let isLoop = waypoints.isClosedLoop
            var snapped = waypoints
            var moved = false

            for index in waypoints.indices {
                if isLoop, index == waypoints.count - 1 { continue }
                let target: CLLocation?
                if index < legs.count, legs[index].style == .path {
                    target = legs[index].locations.first
                } else if index > 0, legs[index - 1].style == .path {
                    target = legs[index - 1].locations.last
                } else {
                    target = nil
                }
                guard let target else { continue }
                let gap = target.distance(from: waypoints[index])
                // Already on it, or so far away that the path is probably not what was meant.
                guard gap > 3, gap < 500 else { continue }
                snapped[index] = target.plannerPoint
                moved = true
            }
            guard moved else { return }
            if isLoop {
                snapped[snapped.count - 1] = snapped[0]
            }

            // The legs stay the same, so remember them under the moved points.
            for (index, leg) in legs.enumerated() where leg.style == .path {
                WalkingRouteService.shared.storeLeg(leg.locations, from: snapped[index].coordinate, to: snapped[index + 1].coordinate)
            }

            let signature = mapSignature(for: waypoints)
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.routeRevision == revision,
                      self.draggedWaypointIndex == nil,
                      self.mapSignature(for: self.parent.waypoints) == signature else { return }
                self.animatesNextMarkerMove = true
                self.parent.waypoints = snapped
            }
        }

        /// Splits a saved route at its points and remembers each piece, so editing one part
        /// doesn't redraw the rest.
        private func rememberLegs(of route: [CLLocation], through waypoints: [CLLocation]) {
            let anchors = route.nearestIndices(of: waypoints)
            guard anchors.count == waypoints.count else { return }
            for index in 0..<(waypoints.count - 1) {
                let start = anchors[index]
                let end = anchors[index + 1]
                let source = waypoints[index].coordinate
                let destination = waypoints[index + 1].coordinate
                guard end > start else { continue }
                WalkingRouteService.shared.storeLeg(Array(route[start...end]), from: source, to: destination)
            }
        }

        /// Updates the bindings after the current view update, so SwiftUI isn't changed mid-update.
        /// Skipped if the points have changed since, or their final route already came back.
        private func publish(route: [CLLocation], status: RoutePlannerStatus, revision: Int) {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.routeRevision == revision, self.finishedRevision != revision else { return }
                if status.isReady {
                    self.finishedRevision = revision
                }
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

        private func renderLegs(_ legs: [PlannerLeg], on mapView: MKMapView) {
            mapView.removeOverlays(legOverlays)
            let coordinates = legs.map { RouteOverlap.densified($0.locations.map(\.coordinate)) }
            let weights = RouteOverlap.sideWeights(for: coordinates, followsPaths: legs.map { $0.style == .path })
            legOverlays = legs.indices.map { makeOverlay(legs[$0].style, coordinates: coordinates[$0], sideWeights: weights[$0]) }
            mapView.addOverlays(legOverlays, level: .aboveRoads)
        }

        private func replaceLeg(_ index: Int, with leg: PlannerLeg, on mapView: MKMapView) {
            guard legOverlays.indices.contains(index) else { return }
            mapView.removeOverlay(legOverlays[index])
            let overlay = makeOverlay(leg.style, coordinates: RouteOverlap.densified(leg.locations.map(\.coordinate)), sideWeights: [])
            legOverlays[index] = overlay
            mapView.addOverlay(overlay, level: .aboveRoads)
        }

        private func makeOverlay(_ style: RouteLegPolyline.Style, coordinates: [CLLocationCoordinate2D], sideWeights: [CGFloat]) -> RouteLegPolyline {
            let overlay = RouteLegPolyline(coordinates: coordinates, count: coordinates.count)
            overlay.style = style
            overlay.sideWeights = sideWeights.count == coordinates.count ? sideWeights : []
            return overlay
        }

        // MARK: - Markers

        /// Moves existing markers when only positions changed, and rebuilds them otherwise,
        /// so editing doesn't make every marker flicker.
        private func refreshAnnotations(on mapView: MKMapView) {
            let waypoints = parent.waypoints
            let isLoop = waypoints.isClosedLoop
            let wanted: [(index: Int, kind: RouteWaypointAnnotation.Kind, coordinate: CLLocationCoordinate2D)] =
                waypoints.enumerated().compactMap { index, location -> (index: Int, kind: RouteWaypointAnnotation.Kind, coordinate: CLLocationCoordinate2D)? in
                    let kind = RouteWaypointAnnotation.Kind(index: index, count: waypoints.count, isLoop: isLoop)
                    // A loop's finish sits on its start, so one marker stands for both.
                    if isLoop, kind == .finish { return nil }
                    return (index, kind, location.coordinate)
                }

            let existing = mapView.annotations
                .compactMap { $0 as? RouteWaypointAnnotation }
                .sorted { $0.index < $1.index }
            let sameMarkers = existing.count == wanted.count
                && zip(existing, wanted).allSatisfy { $0.index == $1.index && $0.kind == $1.kind }
            let animates = animatesNextMarkerMove
            animatesNextMarkerMove = false
            if sameMarkers {
                let move = {
                    for (annotation, target) in zip(existing, wanted) {
                        annotation.coordinate = target.coordinate
                    }
                }
                if animates {
                    UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseOut, .allowUserInteraction], animations: move)
                } else {
                    move()
                }
                return
            }

            mapView.removeAnnotations(existing)
            mapView.addAnnotations(wanted.map {
                RouteWaypointAnnotation(coordinate: $0.coordinate, index: $0.index, kind: $0.kind)
            })
        }

        private func annotation(for index: Int, in mapView: MKMapView) -> RouteWaypointAnnotation? {
            mapView.annotations.compactMap { $0 as? RouteWaypointAnnotation }.first { $0.index == index }
        }

        /// The marker under a touch, judged by the marker as drawn rather than a wide radius,
        /// so taps near a marker still add points and drags near one still move the map.
        private func waypointIndex(at point: CGPoint, in mapView: MKMapView) -> Int? {
            var best: (index: Int, distance: CGFloat)?
            for annotation in mapView.annotations.compactMap({ $0 as? RouteWaypointAnnotation }) {
                let frame: CGRect
                if let view = mapView.view(for: annotation), view.superview != nil, !view.isHidden {
                    frame = view.convert(view.bounds, to: mapView).insetBy(dx: -markerHitSlop, dy: -markerHitSlop)
                } else {
                    let center = mapView.convert(annotation.coordinate, toPointTo: mapView)
                    frame = CGRect(x: center.x - 22, y: center.y - 22, width: 44, height: 44)
                }
                guard frame.contains(point) else { continue }
                let distance = hypot(point.x - frame.midX, point.y - frame.midY)
                if distance < best?.distance ?? .greatestFiniteMagnitude {
                    best = (annotation.index, distance)
                }
            }
            return best?.index
        }

        /// The leg under a tap on the drawn route, if any.
        private func legIndex(forTapAt point: CGPoint, in mapView: MKMapView) -> Int? {
            guard parent.waypoints.count > 1, legOverlays.count == parent.waypoints.count - 1 else { return nil }
            var best: (index: Int, distance: CGFloat)?
            for (index, overlay) in legOverlays.enumerated() {
                let coordinates = overlay.plannerCoordinates
                guard coordinates.count > 1 else { continue }
                let points = coordinates.map { mapView.convert($0, toPointTo: mapView) }
                for segment in 0..<(points.count - 1) {
                    let distance = point.distance(toSegmentFrom: points[segment], to: points[segment + 1])
                    if distance < best?.distance ?? .greatestFiniteMagnitude {
                        best = (index, distance)
                    }
                }
            }
            guard let best, best.distance <= routeLineHitRadius else { return nil }
            return best.index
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

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            // Taps on markers are handled by the planner, so the map shouldn't also select them.
            if let annotation = view.annotation, !(annotation is MKUserLocation) {
                mapView.deselectAnnotation(annotation, animated: false)
            }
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

            if let leg = overlay as? RouteLegPolyline {
                return RouteLegRenderer(leg: leg)
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let waypoint = annotation as? RouteWaypointAnnotation else { return nil }

            if waypoint.kind == .via {
                let identifier = "RoutePlannerViaPoint"
                let view = mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? WaypointDotView
                    ?? WaypointDotView(annotation: annotation, reuseIdentifier: identifier)
                view.annotation = annotation
                view.transform = .identity
                view.alpha = 1
                view.number = waypoint.index
                view.accessibilityLabel = waypoint.kind.name(index: waypoint.index)
                return view
            }

            let identifier = "RoutePlannerPoint"
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? MKMarkerAnnotationView
                ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: identifier)
            view.annotation = annotation
            view.canShowCallout = false
            view.isDraggable = false
            view.displayPriority = .required
            view.transform = .identity
            view.alpha = 1
            view.accessibilityLabel = waypoint.kind.name(index: waypoint.index)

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
                break
            }

            return view
        }

        // MARK: - UIGestureRecognizerDelegate

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === sketchGesture {
                return isSketching && parent.allowsEditing
            }
            if gestureRecognizer === markerPressGesture {
                guard !isSketching, parent.allowsEditing, let mapView = gestureRecognizer.view as? MKMapView else { return false }
                return waypointIndex(at: gestureRecognizer.location(in: mapView), in: mapView) != nil
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === sketchGesture || otherGestureRecognizer === sketchGesture {
                return false
            }
            if gestureRecognizer === markerPressGesture || otherGestureRecognizer === markerPressGesture {
                // While a marker is held, the map must not move under it.
                return draggedWaypointIndex == nil
            }
            return true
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

/// One leg of the planned route, kept apart from the area overlays so redrawing one leaves the others.
fileprivate final class RouteLegPolyline: MKPolyline {
    enum Style {
        /// Follows walking paths.
        case path
        /// Still being worked out; drawn as a faint dashed line.
        case pending
        /// MapKit couldn't find a path, so it's a straight line.
        case straight
    }

    var style: Style = .path
    /// For each point, how far (0 to 1) to draw the line to the right of its direction, so
    /// where the route passes the same stretch twice the two passes sit side by side.
    var sideWeights: [CGFloat] = []

    var plannerCoordinates: [CLLocationCoordinate2D] {
        var coordinates = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: pointCount)
        getCoordinates(&coordinates, range: NSRange(location: 0, length: pointCount))
        return coordinates
    }
}

/// Draws a leg of the route, with arrows showing which way it runs, and shifted to one side
/// where another part of the route runs along the same stretch.
fileprivate final class RouteLegRenderer: MKOverlayRenderer {
    private let leg: RouteLegPolyline
    /// How far apart, in screen points, the centre of a shifted line moves.
    private let sideShift: CGFloat = 3.5
    private let arrowSpacing: CGFloat = 70
    private let arrowSize: CGFloat = 3.5

    init(leg: RouteLegPolyline) {
        self.leg = leg
        super.init(overlay: leg)
    }

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        let count = leg.pointCount
        guard count > 1, zoomScale > 0 else { return }
        let mapPoints = leg.points()
        var points = (0..<count).map { point(for: mapPoints[$0]) }

        let weights = leg.sideWeights
        if weights.count == count, weights.contains(where: { $0 > 0.01 }) {
            let shift = sideShift / zoomScale
            let original = points
            for index in 0..<count where weights[index] > 0.01 {
                let previous = original[max(index - 1, 0)]
                let next = original[min(index + 1, count - 1)]
                let dx = next.x - previous.x
                let dy = next.y - previous.y
                let length = hypot(dx, dy)
                guard length > 0 else { continue }
                // To the right of the direction of travel.
                points[index] = CGPoint(
                    x: original[index].x - dy / length * shift * weights[index],
                    y: original[index].y + dx / length * shift * weights[index]
                )
            }
        }

        let color: UIColor
        let width: CGFloat
        var dashes: [CGFloat] = []
        switch leg.style {
        case .path:
            color = UIColor.systemBlue.withAlphaComponent(0.85)
            width = 5
        case .pending:
            color = UIColor.systemBlue.withAlphaComponent(0.45)
            width = 4
            dashes = [2, 8]
        case .straight:
            color = UIColor.systemOrange.withAlphaComponent(0.9)
            width = 4
            dashes = [8, 6]
        }

        let line = CGMutablePath()
        line.addLines(between: points)
        context.saveGState()
        context.addPath(line)
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(width / zoomScale)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        if !dashes.isEmpty {
            context.setLineDash(phase: 0, lengths: dashes.map { $0 / zoomScale })
        }
        context.strokePath()
        context.restoreGState()

        guard leg.style == .path else { return }
        drawArrows(along: points, zoomScale: zoomScale, in: context)
    }

    /// Small white chevrons along the line, pointing the way the route runs.
    private func drawArrows(along points: [CGPoint], zoomScale: MKZoomScale, in context: CGContext) {
        let spacing = arrowSpacing / zoomScale
        let size = arrowSize / zoomScale
        let arrows = CGMutablePath()
        var nextMark = spacing / 2
        var travelled: CGFloat = 0

        for (start, end) in zip(points, points.dropFirst()) {
            let dx = end.x - start.x
            let dy = end.y - start.y
            let length = hypot(dx, dy)
            guard length > 0 else { continue }
            let ux = dx / length
            let uy = dy / length
            while nextMark <= travelled + length {
                let t = nextMark - travelled
                let center = CGPoint(x: start.x + ux * t, y: start.y + uy * t)
                let tip = CGPoint(x: center.x + ux * size, y: center.y + uy * size)
                let back = CGPoint(x: center.x - ux * size, y: center.y - uy * size)
                arrows.move(to: CGPoint(x: back.x - uy * size, y: back.y + ux * size))
                arrows.addLine(to: tip)
                arrows.addLine(to: CGPoint(x: back.x + uy * size, y: back.y - ux * size))
                nextMark += spacing
            }
            travelled += length
        }

        context.saveGState()
        context.addPath(arrows)
        context.setStrokeColor(UIColor.white.withAlphaComponent(0.95).cgColor)
        context.setLineWidth(1.8 / zoomScale)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.strokePath()
        context.restoreGState()
    }
}

/// Finds where a route passes the same stretch more than once, so the passes can be drawn
/// side by side instead of on top of each other.
enum RouteOverlap {
    /// Adds points so none are more than `spacing` metres apart; MapKit's lines only have
    /// points at bends, which is too few to compare two passes along a straight road.
    static func densified(_ coordinates: [CLLocationCoordinate2D], spacing: Double = 10) -> [CLLocationCoordinate2D] {
        guard let first = coordinates.first, coordinates.count > 1 else { return coordinates }
        var result = [first]
        for (a, b) in zip(coordinates, coordinates.dropFirst()) {
            let meters = MKMapPoint(a).distance(to: MKMapPoint(b))
            let pieces = Int((meters / spacing).rounded(.up))
            if pieces > 1 {
                for piece in 1..<pieces {
                    let t = Double(piece) / Double(pieces)
                    result.append(CLLocationCoordinate2D(
                        latitude: a.latitude + (b.latitude - a.latitude) * t,
                        longitude: a.longitude + (b.longitude - a.longitude) * t
                    ))
                }
            }
            result.append(b)
        }
        return result
    }

    /// For each leg (points no more than about 10 m apart), a weight per point: 1 where
    /// another part of the route, further along it, runs within `closeness` metres, easing to 0
    /// either side. Legs that don't follow paths get no weights.
    static func sideWeights(
        for legs: [[CLLocationCoordinate2D]],
        followsPaths: [Bool],
        closeness: Double = 12,
        separation: Double = 60
    ) -> [[CGFloat]] {
        struct Sample {
            let leg: Int
            let index: Int
            let point: MKMapPoint
            let along: Double
        }

        var samples: [Sample] = []
        var along = 0.0
        for (legIndex, leg) in legs.enumerated() {
            for (index, coordinate) in leg.enumerated() {
                let point = MKMapPoint(coordinate)
                if index > 0 {
                    along += MKMapPoint(leg[index - 1]).distance(to: point)
                }
                if followsPaths.indices.contains(legIndex), followsPaths[legIndex] {
                    samples.append(Sample(leg: legIndex, index: index, point: point, along: along))
                }
            }
        }

        var weights = legs.map { [CGFloat](repeating: 0, count: $0.count) }
        guard let reference = samples.first else { return weights.map { _ in [] } }

        // A grid of cells about `closeness` metres across, so each point is only compared
        // with points near it.
        let cell = closeness * MKMapPointsPerMeterAtLatitude(reference.point.coordinate.latitude)
        struct Cell: Hashable {
            let x: Int
            let y: Int
        }
        func cellOf(_ point: MKMapPoint) -> Cell {
            Cell(x: Int((point.x / cell).rounded(.down)), y: Int((point.y / cell).rounded(.down)))
        }
        var grid: [Cell: [Int]] = [:]
        for (index, sample) in samples.enumerated() {
            grid[cellOf(sample.point), default: []].append(index)
        }

        for sample in samples {
            let home = cellOf(sample.point)
            var shared = false
            search: for dx in -1...1 {
                for dy in -1...1 {
                    for other in grid[Cell(x: home.x + dx, y: home.y + dy)] ?? [] {
                        let candidate = samples[other]
                        if abs(candidate.along - sample.along) > separation,
                           candidate.point.distance(to: sample.point) < closeness {
                            shared = true
                            break search
                        }
                    }
                }
            }
            if shared {
                weights[sample.leg][sample.index] = 1
            }
        }

        // Ease in and out over a few points so the line bends aside rather than jumping.
        for legIndex in weights.indices where weights[legIndex].count > 2 {
            for _ in 0..<3 {
                let current = weights[legIndex]
                for index in current.indices {
                    let previous = current[max(index - 1, 0)]
                    let next = current[min(index + 1, current.count - 1)]
                    weights[legIndex][index] = max(current[index], (previous + current[index] + next) / 3)
                }
            }
        }
        return legs.indices.map { followsPaths.indices.contains($0) && followsPaths[$0] ? weights[$0] : [] }
    }
}

/// The line under the finger while an area or a rough route is being drawn.
private final class SketchPolyline: MKPolyline {}
/// The area generated routes stay in.
private final class RunAreaPolygon: MKPolygon {}

/// A small dot for the points between the start and the finish, so a route with many
/// points doesn't fill the map with pins.
private final class WaypointDotView: MKAnnotationView {
    private let numberLabel = UILabel()

    /// The point's place in the route, shown in the dot so the order is clear where the
    /// route passes the same place twice.
    var number: Int = 0 {
        didSet {
            numberLabel.text = "\(number)"
            numberLabel.font = .systemFont(ofSize: number >= 10 ? 10 : 12, weight: .bold)
        }
    }

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        frame = CGRect(x: 0, y: 0, width: 24, height: 24)
        backgroundColor = .white
        layer.cornerRadius = 12
        layer.borderWidth = 3
        layer.borderColor = UIColor.systemBlue.cgColor
        numberLabel.frame = bounds
        numberLabel.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        numberLabel.textAlignment = .center
        numberLabel.textColor = .systemBlue
        numberLabel.font = .systemFont(ofSize: 12, weight: .bold)
        numberLabel.adjustsFontSizeToFitWidth = true
        numberLabel.minimumScaleFactor = 0.7
        addSubview(numberLabel)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.25
        layer.shadowRadius = 3
        layer.shadowOffset = CGSize(width: 0, height: 1)
        displayPriority = .required
        collisionMode = .circle
        canShowCallout = false
        isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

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
            case .via: return "Point \(index)"
            }
        }
    }

    @objc dynamic var coordinate: CLLocationCoordinate2D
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
    /// True while a drawn line is being fitted to walking paths.
    @State private var isMatchingSketch = false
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
                    sketchColor: sketchMode == .area ? .systemGreen : .systemBlue,
                    recenterRequest: recenterRequest,
                    bottomObstruction: panelHeight + 8,
                    onWaypointsWillChange: storeUndoState,
                    onWaypointTapped: { waypointPendingRemoval = $0 },
                    onUserLocationChange: { currentLocation = $0 },
                    allowsEditing: !isMatchingSketch,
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

                sketchButton
                    .disabled(isGenerating)

                areaButton
                    .disabled(isGenerating)

                moreMenu
                    .disabled(isGenerating)
            }
        }
    }

    /// Draws a new route, or, once there is one, offers to carry it on as well.
    @ViewBuilder
    private var sketchButton: some View {
        if draftWaypoints.isEmpty {
            Button {
                startSketching(.route)
            } label: {
                PlannerIcon(systemName: "scribble.variable")
            }
            .plannerCircleButton()
            .accessibilityLabel("Sketch a route")
            .accessibilityHint("Draw a rough line on the map and it becomes a route on walking paths.")
        } else {
            Menu {
                Button {
                    startSketching(.extend)
                } label: {
                    Label("Extend Route", systemImage: "scribble.variable")
                }
                Button {
                    startSketching(.route)
                } label: {
                    Label("Draw New Route", systemImage: "pencil.and.scribble")
                }
            } label: {
                PlannerIcon(systemName: "scribble.variable")
            }
            .plannerCircleButton()
            .accessibilityLabel("Sketch")
            .accessibilityHint("Draw on the map to extend your route or start a new one.")
        }
    }

    private func sketchPanel(for mode: SketchMode) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                if isMatchingSketch {
                    ProgressView()
                        .frame(width: 28, height: 28)
                } else {
                    Image(systemName: mode == .area ? "lasso" : "scribble.variable")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(mode == .area ? Color.green : Color.blue)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(isMatchingSketch ? "Finding Paths…" : sketchTitle(for: mode))
                        .font(.headline)
                    Text(isMatchingSketch ? "Fitting your line to the walking paths nearby." : sketchInstructions(for: mode))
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

    private func sketchTitle(for mode: SketchMode) -> String {
        switch mode {
        case .area: return "Draw Your Running Area"
        case .route: return "Sketch Your Route"
        case .extend: return "Extend Your Route"
        }
    }

    private func sketchInstructions(for mode: SketchMode) -> String {
        switch mode {
        case .extend:
            if draftWaypoints.isClosedLoop {
                return "Draw out from your start to where you want to go. End back at the start to keep it a loop."
            }
            if draftWaypoints.count > 1 {
                return "Draw on from the red flag, or back from the start, to where you want to go. It joins your route along walking paths."
            }
            return "Draw from your start to where you want to go. It's fitted to the walking paths nearby."
        case .area:
            return "Drag one finger around where you want to run, then lift it to finish."
        case .route:
            let base = "Draw roughly where you want to run with one finger. When you lift it, the line is fitted to the walking paths nearby. End where you started for a loop."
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
            return "Tap the map to add the next point, or draw on with the pen. Routes follow walking paths."
        }
        return "Tap anywhere to carry on, even back along the route or on an earlier point. Hold a point to drag it; it settles onto the nearest path. Hold and let go to remove it, or tap the finish."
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
        lastGeneration = nil
        if let previousWaypoints = waypointHistory.popLast() {
            draftWaypoints = previousWaypoints
        } else if !draftWaypoints.isEmpty {
            draftWaypoints.removeLast()
        }
    }

    private var canUndo: Bool {
        !waypointHistory.isEmpty || !draftWaypoints.isEmpty
    }

    /// Saves the points before an edit so Undo can bring them back. Any edit also ends
    /// Try Another, which would otherwise throw the edit away.
    private func storeUndoState(_ waypoints: [CLLocation]) {
        clearGenerationNotes()
        lastGeneration = nil
        pushHistory(waypoints)
    }

    private func pushHistory(_ waypoints: [CLLocation]) {
        guard waypointHistory.last != waypoints else { return }
        waypointHistory.append(waypoints)
        if waypointHistory.count > 60 {
            waypointHistory.removeFirst(waypointHistory.count - 60)
        }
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
        if isMatchingSketch {
            generationTask?.cancel()
            generationID += 1
            isMatchingSketch = false
        }
        sketchMode = nil
        generationError = nil
        if reopenGeneratorAfterDrawing {
            reopenGeneratorAfterDrawing = false
            showingGenerator = true
        }
    }

    private func sketchFinished(_ line: [CLLocationCoordinate2D], metersPerPoint: Double) {
        // How far the route may stray from the line: about a fingertip at the current zoom.
        let tolerance = min(max(metersPerPoint * 24, 30), 250)
        switch sketchMode {
        case .area:
            areaDrawn(line)
        case .route:
            matchSketch(line, toleranceMeters: tolerance, extending: false)
        case .extend:
            matchSketch(line, toleranceMeters: tolerance, extending: true)
        case nil:
            break
        }
    }

    /// Fits a rough line to walking paths, as a new route or carrying the current one on.
    private func matchSketch(_ line: [CLLocationCoordinate2D], toleranceMeters: Double, extending: Bool) {
        generationTask?.cancel()
        generationID += 1
        let currentID = generationID
        let before = draftWaypoints
        isGenerating = false
        isMatchingSketch = true
        generationError = nil

        generationTask = Task {
            do {
                let points: [CLLocation]?
                if extending {
                    points = try await SketchRouteMatcher.extend(before, with: line, toleranceMeters: toleranceMeters)
                } else if let result = try await SketchRouteMatcher.match(line, toleranceMeters: toleranceMeters) {
                    SketchRouteMatcher.store(result, reversed: false)
                    points = result.waypoints
                } else {
                    points = nil
                }
                guard currentID == generationID, !Task.isCancelled else { return }
                isMatchingSketch = false

                guard let points, points.count > 1 else {
                    generationError = extending
                        ? "That line is too short. Draw on from your route to where you want to go."
                        : "That line is too short. Draw roughly the whole way you want to run."
                    return
                }
                storeUndoState(before)
                draftWaypoints = points
                sketchMode = nil
                generationError = nil
                if extending {
                    generationMessage = "Your route now carries on along walking paths. Undo takes the new part off."
                } else {
                    generationMessage = "Your line now follows walking paths. Drag a point to change a part, or sketch again."
                    fitRequest += 1
                }
            } catch {
                // Cancelled because the line was drawn again or drawing was cancelled.
                if currentID == generationID {
                    isMatchingSketch = false
                }
            }
        }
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
                pushHistory(draftWaypoints)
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
    /// A rough line that carries the current route on from one of its ends.
    case extend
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
