import Foundation
import CoreLocation

enum RouteGenerationShape: String, CaseIterable, Identifiable {
    case loop = "Loop"
    case startToFinish = "Start to Finish"

    var id: String { rawValue }
}

struct RouteGenerationRequest {
    var shape: RouteGenerationShape
    var start: CLLocation
    /// Needed for `.startToFinish`; ignored for loops.
    var finish: CLLocation?
    var targetMeters: Double
    /// Changes the direction the route heads out in, so "Try Another" gives a different route.
    var variation: Int
}

struct GeneratedRoute {
    let waypoints: [CLLocation]
    let route: PlannedWalkingRoute
    let targetMeters: Double
    /// True when even the most direct path between start and finish is longer than the target.
    let directPathIsLongerThanTarget: Bool

    var distanceMeters: Double { route.distanceMeters }
}

enum RouteGenerationError: LocalizedError {
    case missingFinish
    case noRoute

    var errorDescription: String? {
        switch self {
        case .missingFinish:
            return "Add a finish point on the map first."
        case .noRoute:
            return "Couldn't find walking paths near these points. Try moving the start or a different distance."
        }
    }
}

/// Builds a walking route of roughly a target distance from a start point, either as a loop
/// back to the start or between a start and a finish.
///
/// It places a few shaping points around the start (or beside the line from start to finish),
/// routes through them on walking paths, then grows or shrinks the shape until the distance
/// is close to the target.
@MainActor
struct RouteGenerator {
    private var service: WalkingRouteService { .shared }
    /// Close enough when within this share of the target, or within `toleranceMeters`.
    var toleranceFraction: Double = 0.05
    var toleranceMeters: Double = 150
    var maxAttempts = 4

    func generate(_ request: RouteGenerationRequest) async throws -> GeneratedRoute {
        switch request.shape {
        case .loop:
            return try await generateLoop(request)
        case .startToFinish:
            guard let finish = request.finish else { throw RouteGenerationError.missingFinish }
            if finish.distance(from: request.start) < 75 {
                // Start and finish are in the same place, so this is really a loop.
                var loopRequest = request
                loopRequest.shape = .loop
                let loop = try await generateLoop(loopRequest)
                return loop
            }
            return try await generateStartToFinish(request, finish: finish)
        }
    }

    // MARK: - Loop

    private func generateLoop(_ request: RouteGenerationRequest) async throws -> GeneratedRoute {
        let start = request.start.plannerPoint
        let target = request.targetMeters
        // Walking paths are rarely straight, so aim the straight-line outline a bit short.
        var outlineLength = target / 1.25
        var bearingOffset = 0.0
        var best: Candidate?

        for _ in 0..<maxAttempts {
            try Task.checkCancellation()
            let bearing = Self.baseBearing(for: request.variation) + bearingOffset
            let waypoints = loopWaypoints(start: start, outlineLength: outlineLength, bearing: bearing)
            let route = try await service.route(through: waypoints, attemptsPerLeg: 2)
            let candidate = Candidate(waypoints: waypoints, route: route, target: target)
            if best.map({ candidate.score < $0.score }) ?? true {
                best = candidate
            }
            if candidate.isCloseEnough(toleranceFraction: toleranceFraction, toleranceMeters: toleranceMeters) {
                break
            }
            if route.straightLegCount > 0 {
                // Part of the outline landed somewhere without paths, so turn it a little.
                bearingOffset += 40
            }
            outlineLength = Self.adjusted(outlineLength, actual: route.distanceMeters, target: target)
        }

        guard let best, best.route.locations.count > 1 else { throw RouteGenerationError.noRoute }
        return makeResult(best, target: target, directPathIsLongerThanTarget: false)
    }

    /// The start plus three points spaced around a circle that passes through the start.
    private func loopWaypoints(start: CLLocation, outlineLength: Double, bearing: Double) -> [CLLocation] {
        // A square inscribed in a circle has a perimeter of 4·√2·r.
        let radius = max(outlineLength / (4 * 2.0.squareRoot()), 60)
        let center = start.coordinate.offset(by: radius, bearingDegrees: bearing)
        let startAngleFromCenter = bearing + 180
        let corners = [90.0, 180.0, 270.0].map { step in
            CLLocation(coordinate: center.offset(by: radius, bearingDegrees: startAngleFromCenter + step))
        }
        return [start] + corners + [start]
    }

    // MARK: - Start to finish

    private func generateStartToFinish(_ request: RouteGenerationRequest, finish: CLLocation) async throws -> GeneratedRoute {
        let start = request.start.plannerPoint
        let end = finish.plannerPoint
        let target = request.targetMeters

        let direct = try await service.route(through: [start, end], attemptsPerLeg: 2)
        let directCandidate = Candidate(waypoints: [start, end], route: direct, target: target)
        if direct.locations.count > 1,
           direct.distanceMeters >= target * (1 - toleranceFraction) {
            // The shortest way is already as long as asked for, so there's nothing to add.
            return makeResult(directCandidate, target: target, directPathIsLongerThanTarget: direct.distanceMeters > target + toleranceMeters)
        }

        let straightDistance = start.distance(from: end)
        let pathFactor = min(max(direct.distanceMeters / max(straightDistance, 1), 1.1), 1.6)
        let side: Double = request.variation.isMultiple(of: 2) ? 1 : -1
        var outlineLength = target / pathFactor
        var best: Candidate? = directCandidate.route.locations.count > 1 ? directCandidate : nil
        var attemptSide = side

        for _ in 0..<maxAttempts {
            try Task.checkCancellation()
            let waypoints = detourWaypoints(
                start: start,
                finish: end,
                outlineLength: outlineLength,
                side: attemptSide,
                variation: request.variation
            )
            let route = try await service.route(through: waypoints, attemptsPerLeg: 2)
            let candidate = Candidate(waypoints: waypoints, route: route, target: target)
            if best.map({ candidate.score < $0.score }) ?? true {
                best = candidate
            }
            if candidate.isCloseEnough(toleranceFraction: toleranceFraction, toleranceMeters: toleranceMeters) {
                break
            }
            if route.straightLegCount > 0 {
                // That side ran into somewhere without paths, so try the other side.
                attemptSide = -attemptSide
            }
            outlineLength = max(
                Self.adjusted(outlineLength, actual: route.distanceMeters, target: target),
                straightDistance * 1.05
            )
        }

        guard let best, best.route.locations.count > 1 else { throw RouteGenerationError.noRoute }
        return makeResult(best, target: target, directPathIsLongerThanTarget: false)
    }

    /// Shaping points beside the line from start to finish that make the outline `outlineLength` long.
    ///
    /// A small detour uses one point (a triangle); a long one uses two points level with the
    /// start and finish (three sides of a rectangle), which keeps the route from doubling back on itself.
    private func detourWaypoints(
        start: CLLocation,
        finish: CLLocation,
        outlineLength: Double,
        side: Double,
        variation: Int
    ) -> [CLLocation] {
        let base = start.distance(from: finish)
        let bearing = start.coordinate.bearing(to: finish.coordinate)
        let sideBearing = bearing + 90 * side

        if outlineLength <= base * 1.6 {
            let halfOutline = max(outlineLength / 2, base / 2)
            let offset = (halfOutline * halfOutline - (base / 2) * (base / 2)).squareRoot()
            // Nudge the apex along the line on later tries so each one looks different.
            let along = 0.5 + 0.12 * Double((variation / 2) % 3 - 1)
            let apex = start.coordinate
                .offset(by: base * along, bearingDegrees: bearing)
                .offset(by: max(offset, 40), bearingDegrees: sideBearing)
            return [start, CLLocation(coordinate: apex), finish]
        }

        let offset = max((outlineLength - base) / 2, 40)
        let first = start.coordinate.offset(by: offset, bearingDegrees: sideBearing)
        let second = finish.coordinate.offset(by: offset, bearingDegrees: sideBearing)
        return [start, CLLocation(coordinate: first), CLLocation(coordinate: second), finish]
    }

    // MARK: - Helpers

    private struct Candidate {
        let waypoints: [CLLocation]
        let route: PlannedWalkingRoute
        let target: Double

        var error: Double { abs(route.distanceMeters - target) }

        /// Lower is better; legs that cut straight across count heavily against a candidate.
        var score: Double {
            guard route.locations.count > 1 else { return .infinity }
            return error + Double(route.straightLegCount) * target * 0.5
        }

        func isCloseEnough(toleranceFraction: Double, toleranceMeters: Double) -> Bool {
            route.straightLegCount == 0
                && route.locations.count > 1
                && (error <= target * toleranceFraction || error <= toleranceMeters)
        }
    }

    /// Moves the shaping points onto the paths the route actually uses, so markers sit on the
    /// route, and caches the legs between them so the map doesn't ask for directions again.
    private func makeResult(_ candidate: Candidate, target: Double, directPathIsLongerThanTarget: Bool) -> GeneratedRoute {
        let legs = candidate.route.legs
        var waypoints = candidate.waypoints

        if legs.count == waypoints.count - 1, waypoints.count > 2 {
            for index in 1..<(waypoints.count - 1) where legs[index].count > 1 {
                if let snapped = legs[index].first {
                    waypoints[index] = snapped.plannerPoint
                }
            }
            for (index, leg) in legs.enumerated() where leg.count > 2 {
                service.storeLeg(leg, from: waypoints[index].coordinate, to: waypoints[index + 1].coordinate)
            }
        }

        return GeneratedRoute(
            waypoints: waypoints,
            route: candidate.route,
            targetMeters: target,
            directPathIsLongerThanTarget: directPathIsLongerThanTarget
        )
    }

    /// Scales the outline by how far the last route missed, with limits so one odd result can't overshoot.
    private static func adjusted(_ outlineLength: Double, actual: Double, target: Double) -> Double {
        guard actual > 0 else { return outlineLength }
        let ratio = min(max(target / actual, 0.5), 2)
        return outlineLength * ratio
    }

    /// Spreads successive variations around the compass using the golden angle.
    private static func baseBearing(for variation: Int) -> Double {
        (Double(variation) * 137.508).truncatingRemainder(dividingBy: 360)
    }
}

private extension CLLocation {
    convenience init(coordinate: CLLocationCoordinate2D) {
        self.init(latitude: coordinate.latitude, longitude: coordinate.longitude)
    }
}

extension CLLocationCoordinate2D {
    /// The point `meters` away along `bearingDegrees` (0 is north), on a spherical Earth.
    func offset(by meters: Double, bearingDegrees: Double) -> CLLocationCoordinate2D {
        let earthRadius = 6_371_000.0
        let angularDistance = meters / earthRadius
        let bearing = bearingDegrees * .pi / 180
        let latitude1 = latitude * .pi / 180
        let longitude1 = longitude * .pi / 180

        let latitude2 = asin(
            sin(latitude1) * cos(angularDistance)
                + cos(latitude1) * sin(angularDistance) * cos(bearing)
        )
        let longitude2 = longitude1 + atan2(
            sin(bearing) * sin(angularDistance) * cos(latitude1),
            cos(angularDistance) - sin(latitude1) * sin(latitude2)
        )

        return CLLocationCoordinate2D(
            latitude: latitude2 * 180 / .pi,
            longitude: (longitude2 * 180 / .pi + 540).truncatingRemainder(dividingBy: 360) - 180
        )
    }

    /// The initial bearing in degrees (0 is north) from this point to `other`.
    func bearing(to other: CLLocationCoordinate2D) -> Double {
        let latitude1 = latitude * .pi / 180
        let latitude2 = other.latitude * .pi / 180
        let deltaLongitude = (other.longitude - longitude) * .pi / 180
        let y = sin(deltaLongitude) * cos(latitude2)
        let x = cos(latitude1) * sin(latitude2) - sin(latitude1) * cos(latitude2) * cos(deltaLongitude)
        return (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }
}
