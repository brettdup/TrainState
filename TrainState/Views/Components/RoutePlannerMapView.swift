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
    var onWaypointsWillChange: (([CLLocation]) -> Void)?
    var onWaypointTapped: ((Int) -> Void)?
    var onUserLocationChange: ((CLLocation) -> Void)?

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
        context.coordinator.requestLocationAccess(for: mapView)

        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        context.coordinator.parent = self
        mapView.mapType = displayMode.mapType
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

        /// Taps this close to the drawn route add a point between the two points it joins.
        private let routeLineHitRadius: CGFloat = 22
        /// Taps or drags this close to a marker act on that marker.
        private let markerHitRadius: CGFloat = 56

        init(parent: RoutePlannerMapView) {
            self.parent = parent
            self.lastFitRequest = parent.fitRequest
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
            guard let mapView = gesture.view as? MKMapView else { return }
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
            guard let mapView = gesture.view as? MKMapView else { return }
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
            mapView.removeOverlays(mapView.overlays)
            guard route.count > 1 else { return }

            let coordinates = route.map(\.coordinate)
            let polyline = MKPolyline(coordinates: coordinates, count: coordinates.count)
            mapView.addOverlay(polyline)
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
            let coordinates = (parent.resolvedRoute + parent.waypoints).map(\.coordinate)
            guard coordinates.count > 1 else { return }

            let rect = MKPolyline(coordinates: coordinates, count: coordinates.count).boundingMapRect
            var region = MKCoordinateRegion(rect)
            region.span.latitudeDelta = max(region.span.latitudeDelta * 1.35, 0.004)
            region.span.longitudeDelta = max(region.span.longitudeDelta * 1.35, 0.004)
            mapView.userTrackingMode = .none
            mapView.setRegion(region, animated: animated)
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
            guard let panGesture = gestureRecognizer as? UIPanGestureRecognizer,
                  let mapView = gestureRecognizer.view as? MKMapView else {
                return true
            }

            guard panGesture.numberOfTouches <= 1,
                  nearestWaypointIndex(to: panGesture.location(in: mapView), in: mapView) != nil else {
                return false
            }

            let velocity = panGesture.velocity(in: mapView)
            let dominantVelocity = max(abs(velocity.x), abs(velocity.y))
            return dominantVelocity < 650
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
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
        self.tintColor = tintColor
        self.suggestedDistanceKilometers = suggestedDistanceKilometers
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                plannerToolbar

                RoutePlannerMapView(
                    waypoints: $draftWaypoints,
                    resolvedRoute: $resolvedRoute,
                    status: $status,
                    displayMode: displayMode,
                    fitRequest: fitRequest,
                    onWaypointsWillChange: storeUndoState,
                    onWaypointTapped: { waypointPendingRemoval = $0 },
                    onUserLocationChange: { currentLocation = $0 }
                )
                .ignoresSafeArea(edges: .bottom)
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
                    .disabled(!canUseRoute)
                }
            }
            .sheet(isPresented: $showingGenerator) {
                RouteGeneratorSheet(
                    pointCount: draftWaypoints.count,
                    startAndFinishAreApart: startAndFinishAreApart,
                    hasCurrentLocation: currentLocation != nil,
                    suggestedDistanceKilometers: suggestedDistanceKilometers,
                    tintColor: tintColor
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
        }
    }

    private var plannerToolbar: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Map Style", selection: $displayMode) {
                ForEach(RouteMapDisplayMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            HStack(spacing: 10) {
                Label(routeSummaryText, systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                if status == .calculating || isGenerating {
                    ProgressView()
                        .controlSize(.small)
                }

                Spacer(minLength: 0)

                Button {
                    closeLoop()
                } label: {
                    Image(systemName: "arrow.triangle.capsulepath")
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.bordered)
                .disabled(!canCloseLoop || isGenerating)
                .accessibilityLabel("Return to start")

                Button {
                    undoLastPoint()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.bordered)
                .disabled(!canUndo || isGenerating)
                .accessibilityLabel("Undo last route edit")

                Button(role: .destructive) {
                    clearRoute()
                } label: {
                    Image(systemName: "trash")
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.bordered)
                .disabled(draftWaypoints.isEmpty || isGenerating)
                .accessibilityLabel("Clear route")
            }

            HStack(spacing: 10) {
                Button {
                    showingGenerator = true
                } label: {
                    Label("Generate", systemImage: "wand.and.stars")
                }
                .disabled(isGenerating)

                if let lastGeneration {
                    Button {
                        var next = lastGeneration
                        next.variation += 1
                        generateRoute(next)
                    } label: {
                        Label("Try Another", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(isGenerating)
                }

                Spacer(minLength: 0)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .font(.subheadline)
            .labelStyle(.titleAndIcon)
            .tint(tintColor)

            Text(footnoteText)
                .font(.footnote)
                .foregroundStyle(generationError == nil ? Color.secondary : Color.red)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .background(.regularMaterial)
    }

    // MARK: - Route state

    private var routeToSave: [CLLocation] {
        resolvedRoute
    }

    private var canUseRoute: Bool {
        routeIsReady && !isGenerating
    }

    private var routeSummaryText: String {
        if isGenerating {
            return "Generating route..."
        }
        guard draftWaypoints.count > 1 else {
            return "\(draftWaypoints.count) point\(draftWaypoints.count == 1 ? "" : "s")"
        }
        guard resolvedRoute.count > 1 else {
            return "Finding walking route..."
        }
        guard routeIsReady else {
            return "Updating route..."
        }

        let distance = routeToSave.routeDistanceKilometers
        let pointCount = draftWaypoints.isClosedLoop ? draftWaypoints.count - 1 : draftWaypoints.count
        return "\(String(format: "%.2f", distance)) km · \(pointCount) points"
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
        return "Tap the map to add points, or tap the route line to add one in between. Drag a marker to move it, or tap it to remove it. The loop button returns the route to its start. Routes follow walking roads and paths."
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

    // MARK: - Generating

    private func generateRoute(_ settings: RouteGenerationSettings) {
        let start: CLLocation?
        let finish: CLLocation?
        switch settings.shape {
        case .loop:
            start = draftWaypoints.first ?? currentLocation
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
            variation: settings.variation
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
        return "\(kind) of \(actual) km for your \(target) km target. Try Another heads out a different way, and you can still drag points to adjust it."
    }
}

// MARK: - Generator sheet

struct RouteGenerationSettings: Equatable {
    var shape: RouteGenerationShape
    var distanceKilometers: Double
    var variation: Int = 0
}

private struct RouteGeneratorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("routeGeneratorDistanceKilometers") private var savedDistanceKilometers = 5.0
    @State private var shape: RouteGenerationShape
    @State private var distanceKilometers: Double

    let pointCount: Int
    let hasCurrentLocation: Bool
    let tintColor: Color
    let onGenerate: (RouteGenerationSettings) -> Void

    init(
        pointCount: Int,
        startAndFinishAreApart: Bool,
        hasCurrentLocation: Bool,
        suggestedDistanceKilometers: Double?,
        tintColor: Color,
        onGenerate: @escaping (RouteGenerationSettings) -> Void
    ) {
        self.pointCount = pointCount
        self.hasCurrentLocation = hasCurrentLocation
        self.tintColor = tintColor
        self.onGenerate = onGenerate
        _shape = State(initialValue: startAndFinishAreApart ? .startToFinish : .loop)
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
                        onGenerate(RouteGenerationSettings(shape: shape, distanceKilometers: distance))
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
            return pointCount > 0 || hasCurrentLocation
        case .startToFinish:
            return pointCount > 1
        }
    }

    private var pointsExplanation: String {
        switch shape {
        case .loop:
            if pointCount > 0 {
                return "Starts and ends at your start point. Any other points on the map are replaced."
            }
            if hasCurrentLocation {
                return "Starts and ends at your current location."
            }
            return "Tap the map to set a start point first."
        case .startToFinish:
            if pointCount > 1 {
                return "Uses your first point as the start and your last point as the finish, and adds a detour to reach the distance. Points in between are replaced."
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
