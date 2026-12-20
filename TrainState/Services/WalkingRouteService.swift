import Foundation
import MapKit
import CoreLocation

/// A route through a list of waypoints, stitched from one walking leg per pair of points.
struct PlannedWalkingRoute {
    /// The full route, ready to draw and save.
    let locations: [CLLocation]
    /// One entry per pair of waypoints, in order.
    let legs: [[CLLocation]]
    /// Legs that could not follow roads or paths and are drawn as a straight line instead.
    let straightLegCount: Int

    var distanceMeters: Double {
        locations.routeDistanceMeters
    }
}

/// Asks MapKit for walking directions between waypoints.
///
/// Legs are cached, so moving one point only re-requests the two legs that touch it, and
/// a leg that MapKit can't route falls back to a straight line instead of blocking the route.
@MainActor
final class WalkingRouteService {
    static let shared = WalkingRouteService()

    /// Points closer than this are joined directly without asking MapKit.
    private let directJoinThresholdMeters: CLLocationDistance = 15
    private let maxCachedLegs = 400
    private var legCache: [String: [CLLocation]] = [:]
    private var legCacheOrder: [String] = []

    /// Routes through every waypoint in order.
    ///
    /// Throws only `CancellationError`; any other failure becomes a straight leg.
    /// `onLeg` is called as each leg is worked out, with nil for a leg drawn as a straight line.
    func route(
        through waypoints: [CLLocation],
        attemptsPerLeg: Int = 3,
        onLeg: ((Int, [CLLocation]?) -> Void)? = nil
    ) async throws -> PlannedWalkingRoute {
        guard waypoints.count > 1 else {
            return PlannedWalkingRoute(locations: waypoints, legs: [], straightLegCount: 0)
        }

        var legs: [[CLLocation]] = []
        var straightLegCount = 0

        for (index, (source, destination)) in zip(waypoints, waypoints.dropFirst()).enumerated() {
            try Task.checkCancellation()
            if let leg = try await walkingLeg(from: source.coordinate, to: destination.coordinate, attempts: attemptsPerLeg) {
                legs.append(leg)
                onLeg?(index, leg)
            } else {
                legs.append([source.plannerPoint, destination.plannerPoint])
                straightLegCount += 1
                onLeg?(index, nil)
            }
        }

        return PlannedWalkingRoute(
            locations: Self.stitch(legs),
            legs: legs,
            straightLegCount: straightLegCount
        )
    }

    /// The leg between two points if it's already known, without asking MapKit.
    func cachedLeg(from source: CLLocationCoordinate2D, to destination: CLLocationCoordinate2D) -> [CLLocation]? {
        if let cached = legCache[Self.legKey(from: source, to: destination)] {
            return cached
        }
        let sourceLocation = CLLocation(latitude: source.latitude, longitude: source.longitude)
        let destinationLocation = CLLocation(latitude: destination.latitude, longitude: destination.longitude)
        if sourceLocation.distance(from: destinationLocation) < directJoinThresholdMeters {
            return [sourceLocation, destinationLocation]
        }
        return nil
    }

    /// Stores a leg that was already worked out, so routing the same pair of points again is instant.
    func storeLeg(_ leg: [CLLocation], from source: CLLocationCoordinate2D, to destination: CLLocationCoordinate2D) {
        guard leg.count > 1 else { return }
        cache(leg, for: Self.legKey(from: source, to: destination))
    }

    static func stitch(_ legs: [[CLLocation]]) -> [CLLocation] {
        var locations: [CLLocation] = []
        for leg in legs {
            if locations.isEmpty {
                locations.append(contentsOf: leg)
            } else {
                locations.append(contentsOf: leg.dropFirst())
            }
        }
        return locations
    }

    // MARK: - Legs

    /// Returns the walking leg, or nil when MapKit can't route it after the given attempts.
    private func walkingLeg(
        from source: CLLocationCoordinate2D,
        to destination: CLLocationCoordinate2D,
        attempts: Int
    ) async throws -> [CLLocation]? {
        let key = Self.legKey(from: source, to: destination)
        if let cached = legCache[key] {
            return cached
        }

        let sourceLocation = CLLocation(latitude: source.latitude, longitude: source.longitude)
        let destinationLocation = CLLocation(latitude: destination.latitude, longitude: destination.longitude)
        if sourceLocation.distance(from: destinationLocation) < directJoinThresholdMeters {
            let leg = [sourceLocation, destinationLocation]
            cache(leg, for: key)
            return leg
        }

        for attempt in 1...max(attempts, 1) {
            try Task.checkCancellation()
            do {
                let leg = try await requestWalkingLeg(from: source, to: destination)
                // A leg with two points is a valid straight path; only an empty answer is a failure.
                guard leg.count > 1 else { return nil }
                cache(leg, for: key)
                return leg
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Self.isPermanentFailure(error) || attempt == attempts {
                    return nil
                }
                let delay = Self.retryDelay(for: error)
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }

        return nil
    }

    private func requestWalkingLeg(from source: CLLocationCoordinate2D, to destination: CLLocationCoordinate2D) async throws -> [CLLocation] {
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: source))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: destination))
        request.transportType = .walking
        request.requestsAlternateRoutes = false

        let response = try await MKDirections(request: request).calculate()

        guard let route = response.routes.first else { return [] }
        return route.polyline.plannerLocations
    }

    private func cache(_ leg: [CLLocation], for key: String) {
        if legCache[key] == nil {
            legCacheOrder.append(key)
        }
        legCache[key] = leg

        if legCacheOrder.count > maxCachedLegs {
            let overflow = legCacheOrder.count - maxCachedLegs
            for oldKey in legCacheOrder.prefix(overflow) {
                legCache[oldKey] = nil
            }
            legCacheOrder.removeFirst(overflow)
        }
    }

    private static func isPermanentFailure(_ error: Error) -> Bool {
        guard let mapError = error as? MKError else { return false }
        return mapError.code == .directionsNotFound || mapError.code == .placemarkNotFound
    }

    private static func retryDelay(for error: Error) -> TimeInterval {
        let nsError = error as NSError
        if let reset = nsError.userInfo["timeUntilReset"] as? TimeInterval {
            return min(reset + 0.75, 20)
        }
        if let reset = nsError.userInfo["timeUntilReset"] as? Int {
            return min(TimeInterval(reset) + 0.75, 20)
        }
        return 1.5
    }

    static func legKey(from source: CLLocationCoordinate2D, to destination: CLLocationCoordinate2D) -> String {
        "\(coordinateKey(source))>\(coordinateKey(destination))"
    }

    static func coordinateKey(_ coordinate: CLLocationCoordinate2D) -> String {
        String(format: "%.5f,%.5f", coordinate.latitude, coordinate.longitude)
    }
}

extension CLLocation {
    /// A plain copy used for planned routes, without timestamps or accuracy from the source.
    var plannerPoint: CLLocation {
        CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
    }
}

extension Array where Element == CLLocation {
    var routeDistanceMeters: Double {
        guard count > 1 else { return 0 }
        return zip(self, dropFirst()).reduce(0) { partialResult, pair in
            partialResult + pair.0.distance(from: pair.1)
        }
    }
}

extension MKPolyline {
    var plannerLocations: [CLLocation] {
        var coordinates = [CLLocationCoordinate2D](
            repeating: kCLLocationCoordinate2DInvalid,
            count: pointCount
        )
        getCoordinates(&coordinates, range: NSRange(location: 0, length: pointCount))
        return coordinates.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) }
    }
}
