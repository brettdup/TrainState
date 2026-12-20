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
            if let area = request.area {
                return try await generateRoaming(request, finish: nil, area: area)
            }
            return try await generateLoop(request)
        case .startToFinish:
            guard let finish = request.finish else { throw RouteGenerationError.missingFinish }
            if let area = request.area {
                // With an area, the route roams around it (and past the finish if need be)
                // to reach the distance, instead of a single detour between the two points.
                return try await generateRoaming(
                    request,
                    finish: finish.distance(from: request.start) < 75 ? nil : finish,
                    area: area
                )
            }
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

    // MARK: - Roaming an area

    /// Runs laps around the inside of the area until the distance is reached, then heads to the
    /// finish (or back to the start for a loop). Each lap sits a little further in from the edge,
    /// so longer runs cover more of the area instead of repeating the same streets.
    private func generateRoaming(
        _ request: RouteGenerationRequest,
        finish: CLLocation?,
        area: RunArea
    ) async throws -> GeneratedRoute {
        let start = request.start.plannerPoint
        let end = finish?.plannerPoint ?? start
        let target = request.targetMeters

        if finish != nil {
            let direct = try await service.route(through: [start, end], attemptsPerLeg: 2)
            if direct.locations.count > 1, direct.distanceMeters >= target * (1 - toleranceFraction) {
                let candidate = Candidate(waypoints: [start, end], route: direct, target: target, area: area)
                return makeResult(
                    candidate,
                    target: target,
                    laps: 1,
                    directPathIsLongerThanTarget: direct.distanceMeters > target + toleranceMeters
                )
            }
        }

        let sequence = roamingSequence(area: area, from: start.coordinate, variation: request.variation, target: target)
        guard !sequence.isEmpty else { throw RouteGenerationError.noRoute }

        // Walking paths wind, so straight lines between the points cover less than the route will.
        var pathFactor = 1.3
        var triedCounts = Set<Int>()
        var best: Candidate?

        for _ in 0..<3 {
            try Task.checkCancellation()
            let count = Self.pointCount(
                along: sequence,
                from: start,
                to: end,
                straightTarget: target / pathFactor
            )
            guard triedCounts.insert(count).inserted else { break }

            let waypoints: [CLLocation] = [start] + Array(sequence.prefix(count)) + [end]
            let route = try await service.route(through: waypoints, attemptsPerLeg: 2)
            let candidate = Candidate(waypoints: waypoints, route: route, target: target, area: area)
            if best.map({ candidate.score < $0.score }) ?? true {
                best = candidate
            }
            if candidate.isCloseEnough(
                toleranceFraction: toleranceFraction,
                toleranceMeters: max(toleranceMeters, target * 0.06),
                areaToleranceFraction: 0.15
            ) {
                break
            }
            let straight = waypoints.routeDistanceMeters
            if route.distanceMeters > 0, straight > 0 {
                pathFactor = min(max(route.distanceMeters / straight, 1), 3)
            }
        }

        guard let best, best.route.locations.count > 1 else { throw RouteGenerationError.noRoute }
        return makeResult(best, target: target, laps: 1, directPathIsLongerThanTarget: false)
    }

    /// Points around the inside of the area, lap after lap, starting near `origin`.
    private func roamingSequence(
        area: RunArea,
        from origin: CLLocationCoordinate2D,
        variation: Int,
        target: Double
    ) -> [CLLocation] {
        let perimeter = area.perimeterMeters
        guard perimeter > 0 else { return [] }

        let pointsPerLap = min(max(Int(perimeter / 500), 5), 9)
        // Try Another changes direction, then how far in from the edge the laps sit.
        let reversed = !variation.isMultiple(of: 2)
        let firstInset = 0.12 + 0.08 * Double((variation / 2) % 3)
        let insets = [firstInset, firstInset + 0.25, firstInset + 0.45]
        let rings = insets.map { inset -> [CLLocation] in
            var ring = ringPoints(area: area, count: pointsPerLap, inset: inset)
            if reversed { ring.reverse() }
            return Self.rotated(ring, toStartNearest: origin)
        }
        guard rings.contains(where: { !$0.isEmpty }) else { return [] }

        var sequence: [CLLocation] = []
        var straightLength = 0.0
        var lap = 0
        let maximumPoints = 48
        while straightLength < target * 1.2, sequence.count < maximumPoints {
            for point in rings[lap % rings.count] where sequence.count < maximumPoints {
                if let last = sequence.last {
                    straightLength += last.distance(from: point)
                }
                sequence.append(point)
            }
            lap += 1
        }
        return sequence
    }

    /// `count` points spaced evenly along the area's edge, each moved `inset` of the way towards its middle.
    private func ringPoints(area: RunArea, count: Int, inset: Double) -> [CLLocation] {
        let outline = (area.coordinates + [area.coordinates[0]]).map {
            CLLocation(latitude: $0.latitude, longitude: $0.longitude)
        }
        let perimeter = outline.routeDistanceMeters
        let middle = area.interiorPoint
        let spacing = perimeter / Double(count)

        var points: [CLLocation] = []
        var travelled = 0.0
        var nextMark = 0.0
        for (a, b) in zip(outline, outline.dropFirst()) {
            let length = a.distance(from: b)
            while nextMark <= travelled + length, points.count < count {
                let t = length > 0 ? (nextMark - travelled) / length : 0
                let edge = CLLocationCoordinate2D(
                    latitude: a.coordinate.latitude + (b.coordinate.latitude - a.coordinate.latitude) * t,
                    longitude: a.coordinate.longitude + (b.coordinate.longitude - a.coordinate.longitude) * t
                )
                var moved = CLLocationCoordinate2D(
                    latitude: edge.latitude + (middle.latitude - edge.latitude) * inset,
                    longitude: edge.longitude + (middle.longitude - edge.longitude) * inset
                )
                if !area.contains(moved) {
                    moved = area.clamped(moved, toward: middle)
                }
                points.append(CLLocation(coordinate: moved))
                nextMark += spacing
            }
            travelled += length
        }
        return points
    }

    private static func rotated(_ ring: [CLLocation], toStartNearest origin: CLLocationCoordinate2D) -> [CLLocation] {
        let here = CLLocation(latitude: origin.latitude, longitude: origin.longitude)
        guard let nearest = ring.indices.min(by: { ring[$0].distance(from: here) < ring[$1].distance(from: here) }) else {
            return ring
        }
        return Array(ring[nearest...] + ring[..<nearest])
    }

    /// How many points of `sequence` to visit so the straight-line length from start, through
    /// them, to the end comes closest to `straightTarget`. At least one point is always used.
    private static func pointCount(
        along sequence: [CLLocation],
        from start: CLLocation,
        to end: CLLocation,
        straightTarget: Double
    ) -> Int {
        var bestCount = 1
        var bestError = Double.greatestFiniteMagnitude
        var travelled = 0.0
        var previous = start
        for (index, point) in sequence.enumerated() {
            travelled += previous.distance(from: point)
            previous = point
            let total = travelled + point.distance(from: end)
            let error = abs(total - straightTarget)
            if error < bestError {
                bestError = error
                bestCount = index + 1
            }
            if travelled > straightTarget * 1.5 { break }
        }
        return bestCount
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
