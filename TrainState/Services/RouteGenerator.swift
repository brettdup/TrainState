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
    /// When set, shaping points stay inside this area and routes that leave it score worse.
    var area: RunArea? = nil
}

struct GeneratedRoute {
    let waypoints: [CLLocation]
    let route: PlannedWalkingRoute
    let targetMeters: Double
    /// True when even the most direct path between start and finish is longer than the target.
    let directPathIsLongerThanTarget: Bool
    /// More than 1 when the area is too small for the whole distance in one loop, so the
    /// route is one lap and running it this many times reaches the target.
    let laps: Int
    /// The share of the route outside the drawn area, or nil when no area was used or it stayed inside.
    let fractionOutsideArea: Double?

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
/// back to the start or between a start and a finish, optionally kept inside a drawn area.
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
    /// Close enough on area when at most this share of the route leaves it.
    var areaToleranceFraction: Double = 0.05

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
                return try await generateLoop(loopRequest)
            }
            return try await generateStartToFinish(request, finish: finish)
        }
    }

    // MARK: - Loop

    private func generateLoop(_ request: RouteGenerationRequest) async throws -> GeneratedRoute {
        let start = request.start.plannerPoint
        let area = request.area

        // A loop can't be much longer than the area's edge, so a long run in a small area
        // becomes one lap to repeat.
        var laps = 1
        var lapTarget = request.targetMeters
        if let area {
            let longestLap = max(area.perimeterMeters * 0.95, 400)
            if lapTarget > longestLap {
                laps = Int((request.targetMeters / longestLap).rounded(.up))
                lapTarget = request.targetMeters / Double(laps)
            }
        }

        // Walking paths are rarely straight, so aim the straight-line outline a bit short.
        var outlineLength = lapTarget / 1.25
        var bearingOffset = 0.0
        var best: Candidate?
        let anchor = loopAnchor(start: start, area: area)

        for _ in 0..<attempts(for: area) {
            try Task.checkCancellation()
            let bearing = baseBearing(start: start, area: area, variation: request.variation) + bearingOffset
            var waypoints = loopWaypoints(start: start, outlineLength: outlineLength, bearing: bearing)
            if let area {
                waypoints = keep(waypoints, inside: area, toward: anchor)
            }
            let route = try await service.route(through: waypoints, attemptsPerLeg: 2)
            let candidate = Candidate(waypoints: waypoints, route: route, target: lapTarget, area: area)
            if best.map({ candidate.score < $0.score }) ?? true {
                best = candidate
            }
            if candidate.isCloseEnough(
                toleranceFraction: toleranceFraction,
                toleranceMeters: toleranceMeters,
                areaToleranceFraction: areaToleranceFraction
            ) {
                break
            }
            if route.straightLegCount > 0 || candidate.outsideFraction > areaToleranceFraction {
                // Part of the outline landed somewhere without paths or outside the area, so turn it.
                bearingOffset += area == nil ? 40 : 30
            }
            outlineLength = Self.adjusted(outlineLength, actual: route.distanceMeters, target: lapTarget)
        }

        guard let best, best.route.locations.count > 1 else { throw RouteGenerationError.noRoute }
        return makeResult(best, target: request.targetMeters, laps: laps, directPathIsLongerThanTarget: false)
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

    /// Where shaping points are pulled towards when they fall outside the area.
    private func loopAnchor(start: CLLocation, area: RunArea?) -> CLLocationCoordinate2D {
        guard let area else { return start.coordinate }
        return area.contains(start.coordinate) ? start.coordinate : area.interiorPoint
    }

    /// Which way the loop heads out. Inside an area it heads into the area and later tries
    /// swing either side of that; elsewhere tries spread around the compass.
    private func baseBearing(start: CLLocation, area: RunArea?, variation: Int) -> Double {
        guard let area else {
            return (Double(variation) * 137.508).truncatingRemainder(dividingBy: 360)
        }
        let towardArea = start.coordinate.bearing(to: area.interiorPoint)
        let swings: [Double] = [0, 45, -45, 90, -90, 135, -135, 180]
        return towardArea + swings[variation % swings.count]
    }

    // MARK: - Start to finish

    private func generateStartToFinish(_ request: RouteGenerationRequest, finish: CLLocation) async throws -> GeneratedRoute {
        let start = request.start.plannerPoint
        let end = finish.plannerPoint
        let target = request.targetMeters
        let area = request.area

        let direct = try await service.route(through: [start, end], attemptsPerLeg: 2)
        let directCandidate = Candidate(waypoints: [start, end], route: direct, target: target, area: area)
        if direct.locations.count > 1,
           direct.distanceMeters >= target * (1 - toleranceFraction) {
            // The shortest way is already as long as asked for, so there's nothing to add.
            return makeResult(
                directCandidate,
                target: target,
                laps: 1,
                directPathIsLongerThanTarget: direct.distanceMeters > target + toleranceMeters
            )
        }

        let straightDistance = start.distance(from: end)
        let pathFactor = min(max(direct.distanceMeters / max(straightDistance, 1), 1.1), 1.6)
        var attemptSide: Double = request.variation.isMultiple(of: 2) ? 1 : -1
        if let area, request.variation < 2 {
            // Start on the side of the line where more of the area is.
            attemptSide = preferredSide(start: start, finish: end, area: area) * (request.variation == 0 ? 1 : -1)
        }
        var outlineLength = target / pathFactor
        var best: Candidate? = directCandidate.route.locations.count > 1 ? directCandidate : nil
        let anchor = detourAnchor(start: start, finish: end, area: area)

        for _ in 0..<attempts(for: area) {
            try Task.checkCancellation()
            var waypoints = detourWaypoints(
                start: start,
                finish: end,
                outlineLength: outlineLength,
                side: attemptSide,
                variation: request.variation
            )
            if let area {
                waypoints = keep(waypoints, inside: area, toward: anchor)
            }
            let route = try await service.route(through: waypoints, attemptsPerLeg: 2)
            let candidate = Candidate(waypoints: waypoints, route: route, target: target, area: area)
            if best.map({ candidate.score < $0.score }) ?? true {
                best = candidate
            }
            if candidate.isCloseEnough(
                toleranceFraction: toleranceFraction,
                toleranceMeters: toleranceMeters,
                areaToleranceFraction: areaToleranceFraction
            ) {
                break
            }
            if route.straightLegCount > 0 || candidate.outsideFraction > areaToleranceFraction {
                // That side ran into somewhere without paths or outside the area, so try the other side.
                attemptSide = -attemptSide
            }
            outlineLength = max(
                Self.adjusted(outlineLength, actual: route.distanceMeters, target: target),
                straightDistance * 1.05
            )
        }

        guard let best, best.route.locations.count > 1 else { throw RouteGenerationError.noRoute }
        return makeResult(best, target: target, laps: 1, directPathIsLongerThanTarget: false)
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

    private func detourAnchor(start: CLLocation, finish: CLLocation, area: RunArea?) -> CLLocationCoordinate2D {
        let middle = CLLocationCoordinate2D(
            latitude: (start.coordinate.latitude + finish.coordinate.latitude) / 2,
            longitude: (start.coordinate.longitude + finish.coordinate.longitude) / 2
        )
        guard let area else { return middle }
        return area.contains(middle) ? middle : area.interiorPoint
    }

    /// The side (as used by `detourWaypoints`) of the start-to-finish line that holds the area's middle.
    private func preferredSide(start: CLLocation, finish: CLLocation, area: RunArea) -> Double {
        let lineBearing = start.coordinate.bearing(to: finish.coordinate)
        let areaBearing = start.coordinate.bearing(to: area.interiorPoint)
        let difference = (areaBearing - lineBearing + 540).truncatingRemainder(dividingBy: 360) - 180
        // detourWaypoints turns by +90 · side, so a positive side is clockwise of the line.
        return difference >= 0 ? 1 : -1
    }

    // MARK: - Helpers

    private func attempts(for area: RunArea?) -> Int {
        area == nil ? 4 : 6
    }

    /// Pulls shaping points that fall outside the area back inside it. The start and finish stay put.
    private func keep(_ waypoints: [CLLocation], inside area: RunArea, toward anchor: CLLocationCoordinate2D) -> [CLLocation] {
        guard waypoints.count > 2 else { return waypoints }
        var kept = waypoints
        for index in 1..<(waypoints.count - 1) {
            let clamped = area.clamped(waypoints[index].coordinate, toward: anchor)
            kept[index] = CLLocation(coordinate: clamped)
        }
        return kept
    }

    private struct Candidate {
        let waypoints: [CLLocation]
        let route: PlannedWalkingRoute
        let target: Double
        let outsideFraction: Double

        init(waypoints: [CLLocation], route: PlannedWalkingRoute, target: Double, area: RunArea?) {
            self.waypoints = waypoints
            self.route = route
            self.target = target
            self.outsideFraction = area?.fractionOutside(route.locations) ?? 0
        }

        var error: Double { abs(route.distanceMeters - target) }

        /// Lower is better; straight legs and time outside the area count heavily against a candidate.
        var score: Double {
            guard route.locations.count > 1 else { return .infinity }
            return error
                + Double(route.straightLegCount) * target * 0.5
                + outsideFraction * target * 1.5
        }

        func isCloseEnough(toleranceFraction: Double, toleranceMeters: Double, areaToleranceFraction: Double) -> Bool {
            route.straightLegCount == 0
                && route.locations.count > 1
                && outsideFraction <= areaToleranceFraction
                && (error <= target * toleranceFraction || error <= toleranceMeters)
        }
    }

    /// Moves the shaping points onto the paths the route actually uses, so markers sit on the
    /// route, and caches the legs between them so the map doesn't ask for directions again.
    private func makeResult(
        _ candidate: Candidate,
        target: Double,
        laps: Int,
        directPathIsLongerThanTarget: Bool
    ) -> GeneratedRoute {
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
            directPathIsLongerThanTarget: directPathIsLongerThanTarget,
            laps: laps,
            fractionOutsideArea: candidate.outsideFraction > 0 ? candidate.outsideFraction : nil
        )
    }

    /// Scales the outline by how far the last route missed, with limits so one odd result can't overshoot.
    private static func adjusted(_ outlineLength: Double, actual: Double, target: Double) -> Double {
        guard actual > 0 else { return outlineLength }
        let ratio = min(max(target / actual, 0.5), 2)
        return outlineLength * ratio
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
