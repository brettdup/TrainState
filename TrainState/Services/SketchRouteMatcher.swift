import Foundation
import CoreLocation

/// Turns a line drawn with a finger into a route on real walking paths.
///
/// The line is cut into a few points, walking directions are asked between them, and wherever
/// the directions wander off the drawing another point from the drawing is added and the
/// directions asked again. The points are then moved onto the paths the route uses, and any
/// detour up a side path and straight back is cut off, so every marker sits on the route.
@MainActor
enum SketchRouteMatcher {
    struct Result {
        /// The route's points, each on a path. A loop ends on its start.
        let waypoints: [CLLocation]
        /// The walking route between each pair of points.
        let legs: [[CLLocation]]
    }

    /// Keeps the number of markers and direction requests reasonable. MapKit limits how many
    /// directions an app can ask for each minute.
    static let maximumPoints = 14
    private static let initialPoints = 8
    private static let refinementRounds = 3
    private static let pointsAddedPerRound = 4
    /// How close two passes along the same path are, in metres, when finding detours.
    private static let spurTolerance = 12.0
    /// Points closer than this along the route are joined into one.
    private static let mergeGap = 15.0
    /// How far either side of a point the drawing is looked at to tell a deliberate turnaround.
    private static let turnReach = 50.0

    private struct Leg {
        var points: [PlanePoint]
        /// False when MapKit had no walking route and the leg is a straight line.
        var followsPaths: Bool
    }

    /// Matches a drawn line to walking paths. `toleranceMeters` is how far the route may stray
    /// from the drawing before another point is added; it should grow as the map zooms out,
    /// since a finger covers more ground. With `fixedStart` the route starts exactly there (used
    /// to carry a route on). Returns nil when the line is too short to be a route.
    static func match(
        _ line: [CLLocationCoordinate2D],
        toleranceMeters: Double,
        fixedStart: CLLocationCoordinate2D? = nil
    ) async throws -> Result? {
        guard let origin = fixedStart ?? line.first, line.count > 1 else { return nil }
        let projection = PlaneProjection(origin: origin)
        let points = RouteSketch.removingNearDuplicates(line.map(projection.point))
        let total = RouteSketch.length(of: points)
        guard points.count > 1, total >= (fixedStart == nil ? 80 : 40) else { return nil }

        let tolerance = toleranceMeters
        let cumulative = RouteSketch.cumulativeLengths(of: points)
        let isLoop = fixedStart == nil
            && total > 300
            && points[0].distance(to: points[points.count - 1]) < max(50, tolerance * 1.5)
        let minimumGap = max(40, tolerance)
        let fixedPoint = fixedStart.map(projection.point)

        var anchors = RouteSketch.initialAnchors(
            points,
            tolerance: tolerance * 1.5,
            maximumSpacing: max(600, total / 8),
            maximumCount: initialPoints,
            minimumGap: minimumGap
        )
        var known: [String: [PlanePoint]?] = [:]

        func anchorPoint(_ k: Int, of anchors: [Int]) -> PlanePoint {
            if k == 0, let fixedPoint { return fixedPoint }
            if isLoop, k == anchors.count - 1 { return points[0] }
            return points[anchors[k]]
        }

        /// The legs through the anchors, with detours cut off, and how far each strays from the
        /// drawing beyond what can't be helped, with the drawing point to add to fix it.
        func evaluate(_ anchors: [Int]) async throws -> (legs: [Leg], deviations: [Pair: (meters: Double, index: Int?)]) {
            let anchorPoints = anchors.indices.map { anchorPoint($0, of: anchors) }
            let raw = try await walkingLegs(between: anchorPoints, projection: projection, known: &known)
            let legs = trimmed(raw, sketch: points, anchors: anchors, tolerance: tolerance, isLoop: isLoop)

            var deviations: [Pair: (meters: Double, index: Int?)] = [:]
            for (k, leg) in legs.enumerated() where leg.followsPaths {
                let low = anchors[k]
                let high = anchors[k + 1]
                let section = Array(points[low...high])
                guard let first = leg.points.first, let last = leg.points.last else { continue }
                // The route can't follow the drawing closer than the drawing is to a path,
                // so allow for how far the ends had to move to reach one.
                let slack = max(anchorPoints[k].distance(to: first), anchorPoints[k + 1].distance(to: last))
                let allowed = (low...high).filter { index in
                    index > low && index < high
                        && cumulative[index] - cumulative[low] >= minimumGap
                        && cumulative[high] - cumulative[index] >= minimumGap
                        && points[index].distance(to: points[low]) >= 20
                        && points[index].distance(to: points[high]) >= 20
                }.map { $0 - low }
                let worst = RouteSketch.worstDeviation(section: section, leg: leg.points, allowed: allowed)
                deviations[Pair(low, high)] = (worst.meters - slack, worst.index.map { $0 + low })
            }
            return (legs, deviations)
        }

        var rejected: Set<Pair> = []
        var previous: [Pair: (meters: Double, index: Int?)] = [:]
        var added: [(left: Int, new: Int, right: Int)] = []
        var legs: [Leg] = []

        for round in 0...refinementRounds {
            try Task.checkCancellation()
            var evaluation = try await evaluate(anchors)

            // Take back points that didn't bring the route closer to the drawing.
            var tookBack = false
            for addition in added {
                let before = previous[Pair(addition.left, addition.right)]?.meters ?? 0
                let after = max(
                    evaluation.deviations[Pair(addition.left, addition.new)]?.meters ?? 0,
                    evaluation.deviations[Pair(addition.new, addition.right)]?.meters ?? 0
                )
                if after > max(tolerance, before * 0.7) {
                    anchors.removeAll { $0 == addition.new }
                    rejected.insert(Pair(addition.left, addition.right))
                    tookBack = true
                }
            }
            if tookBack {
                evaluation = try await evaluate(anchors)
            }
            legs = evaluation.legs
            added = []

            guard round < refinementRounds, anchors.count < maximumPoints else { break }
            let candidates = evaluation.deviations
                .compactMap { pair, worst -> (meters: Double, pair: Pair, index: Int)? in
                    guard worst.meters > tolerance, let index = worst.index, !rejected.contains(pair) else { return nil }
                    return (worst.meters, pair, index)
                }
                .sorted { $0.meters > $1.meters }
            guard !candidates.isEmpty else { break }

            let room = maximumPoints - anchors.count
            for candidate in candidates.prefix(min(pointsAddedPerRound, room)) {
                added.append((candidate.pair.low, candidate.index, candidate.pair.high))
            }
            previous = evaluation.deviations
            anchors = Array(Set(anchors).union(added.map { $0.new })).sorted()
        }

        return finished(legs, projection: projection, fixedStart: fixedStart, isLoop: isLoop)
    }

    /// Carries a route on along a line drawn from one of its ends: the finish, or the start of
    /// a route that isn't a loop, whichever the line was drawn nearest, in whichever direction
    /// it was drawn. Returns the new points, or nil when the line is too short to add anything.
    static func extend(
        _ route: [CLLocation],
        with line: [CLLocationCoordinate2D],
        toleranceMeters: Double
    ) async throws -> [CLLocation]? {
        guard let lineStart = line.first, let lineEnd = line.last else { return nil }
        guard let start = route.first, let finish = route.last else {
            guard let result = try await match(line, toleranceMeters: toleranceMeters) else { return nil }
            store(result, reversed: false)
            return result.waypoints
        }

        func gap(_ location: CLLocation, _ coordinate: CLLocationCoordinate2D) -> CLLocationDistance {
            location.distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
        }

        // (how far the line starts from the route, add at the finish, draw the line backwards)
        var options: [(gap: CLLocationDistance, atFinish: Bool, reversesLine: Bool)] = [
            (gap(finish, lineStart), true, false),
            (gap(finish, lineEnd), true, true)
        ]
        if route.count > 1, !route.isClosedLoop {
            options.append((gap(start, lineStart), false, false))
            options.append((gap(start, lineEnd), false, true))
        }
        guard let choice = options.min(by: { $0.gap < $1.gap }) else { return nil }

        let outward = choice.reversesLine ? Array(line.reversed()) : line
        let anchor = choice.atFinish ? finish : start
        guard let result = try await match(outward, toleranceMeters: toleranceMeters, fixedStart: anchor.coordinate),
              result.waypoints.count > 1 else {
            return nil
        }

        var combined: [CLLocation]
        if choice.atFinish {
            store(result, reversed: false)
            combined = route + result.waypoints.dropFirst()
        } else {
            store(result, reversed: true)
            combined = Array(result.waypoints.dropFirst().reversed()) + route
        }

        // Coming back near the start makes it a loop again.
        if combined.count > 2,
           let first = combined.first,
           let last = combined.last,
           first.distance(from: last) < 60 {
            combined[combined.count - 1] = first
        }
        return combined
    }

    /// Remembers each leg, so the map draws the route at once without asking MapKit again.
    /// `reversed` stores them for running the route the other way.
    static func store(_ result: Result, reversed: Bool) {
        let service = WalkingRouteService.shared
        for (index, leg) in result.legs.enumerated() where result.waypoints.indices.contains(index + 1) {
            let source = result.waypoints[index].coordinate
            let destination = result.waypoints[index + 1].coordinate
            if reversed {
                service.storeLeg(leg.reversed(), from: destination, to: source)
            } else {
                service.storeLeg(leg, from: source, to: destination)
            }
        }
    }

    // MARK: - Legs

    private struct Pair: Hashable {
        let low: Int
        let high: Int

        init(_ low: Int, _ high: Int) {
            self.low = low
            self.high = high
        }
    }

    /// Walking legs between each pair of points, asking MapKit a few at a time for the ones
    /// that aren't known yet. A leg MapKit can't route comes back as a straight line.
    private static func walkingLegs(
        between points: [PlanePoint],
        projection: PlaneProjection,
        known: inout [String: [PlanePoint]?]
    ) async throws -> [Leg] {
        let service = WalkingRouteService.shared
        let coordinates = points.map(projection.coordinate)
        let keys = zip(coordinates, coordinates.dropFirst()).map { WalkingRouteService.legKey(from: $0.0, to: $0.1) }

        var missing: [Int] = []
        for index in keys.indices where known[keys[index]] == nil {
            if let cached = service.cachedLeg(from: coordinates[index], to: coordinates[index + 1]) {
                known[keys[index]] = .some(cached.map { projection.point($0.coordinate) })
            } else {
                missing.append(index)
            }
        }

        if !missing.isEmpty {
            var fetched: [(Int, [PlanePoint]?)] = []
            try await withThrowingTaskGroup(of: (Int, [PlanePoint]?).self) { group in
                var queue = missing.makeIterator()
                func start(_ index: Int) {
                    let source = CLLocation(latitude: coordinates[index].latitude, longitude: coordinates[index].longitude)
                    let destination = CLLocation(latitude: coordinates[index + 1].latitude, longitude: coordinates[index + 1].longitude)
                    group.addTask { @MainActor in
                        let route = try await WalkingRouteService.shared.route(through: [source, destination], attemptsPerLeg: 2)
                        guard route.straightLegCount == 0, let leg = route.legs.first else { return (index, nil) }
                        return (index, leg.map { projection.point($0.coordinate) })
                    }
                }
                for _ in 0..<4 {
                    if let index = queue.next() { start(index) }
                }
                while let answer = try await group.next() {
                    fetched.append(answer)
                    if let index = queue.next() { start(index) }
                }
            }
            for (index, leg) in fetched {
                known[keys[index]] = .some(leg)
            }
        }

        return keys.indices.map { index in
            if let leg = known[keys[index]] ?? nil, leg.count > 1 {
                return Leg(points: leg, followsPaths: true)
            }
            return Leg(points: [points[index], points[index + 1]], followsPaths: false)
        }
    }

    /// Cuts off detours where the route runs up a side path to a point and straight back,
    /// unless the drawing itself turns back there.
    private static func trimmed(
        _ legs: [Leg],
        sketch: [PlanePoint],
        anchors: [Int],
        tolerance: Double,
        isLoop: Bool
    ) -> [Leg] {
        var legs = legs
        let maximumLength = max(600, tolerance * 6)

        func cut(_ incomingIndex: Int, _ outgoingIndex: Int, clearing between: [Int]) {
            guard legs[incomingIndex].followsPaths, legs[outgoingIndex].followsPaths,
                  let trim = RouteSketch.spurCut(
                    incoming: legs[incomingIndex].points,
                    outgoing: legs[outgoingIndex].points,
                    tolerance: spurTolerance,
                    maximumLength: maximumLength
                  ) else {
                return
            }
            let junction = legs[outgoingIndex].points[trim.outgoingStart]
            var incoming = Array(legs[incomingIndex].points[...trim.incomingEnd])
            if let last = incoming.last, last.distance(to: junction) > 0.5 {
                incoming.append(junction)
            }
            legs[incomingIndex].points = incoming
            for index in between {
                legs[index].points = [junction]
            }
            legs[outgoingIndex].points = Array(legs[outgoingIndex].points[trim.outgoingStart...])
        }

        if legs.count > 1 {
            for k in 1..<legs.count {
                guard RouteSketch.turnAngle(sketch, at: anchors[k], reach: turnReach) <= 150 else {
                    continue // The drawing turns back here on purpose.
                }
                // A leg trimmed away to nothing hands the check on to the one before it.
                var incoming = k - 1
                while incoming > 0, RouteSketch.length(of: legs[incoming].points) < 1 {
                    incoming -= 1
                }
                cut(incoming, k, clearing: Array((incoming + 1)..<k))
            }
        }

        // A loop's start is a point on the route too.
        if isLoop, legs.count > 1, RouteSketch.loopStartTurn(sketch, reach: turnReach) <= 150 {
            cut(legs.count - 1, 0, clearing: [])
        }
        return legs
    }

    /// Joins points that ended up on top of each other and turns the legs into the result.
    private static func finished(
        _ legs: [Leg],
        projection: PlaneProjection,
        fixedStart: CLLocationCoordinate2D?,
        isLoop: Bool
    ) -> Result? {
        var legs = legs.filter { !$0.points.isEmpty }
        guard !legs.isEmpty else { return nil }

        // A straight join between two close points isn't on a path: join the neighbours instead.
        for index in legs.indices where legs[index].points.count == 2
            && legs[index].points[0].distance(to: legs[index].points[1]) < mergeGap {
            if index > 0, let end = legs[index - 1].points.last {
                legs[index].points[0] = end
            }
            if index + 1 < legs.count, let next = legs[index + 1].points.first {
                legs[index].points[1] = next
            }
        }

        var index = 1
        while index < legs.count {
            if RouteSketch.length(of: legs[index - 1].points) < mergeGap {
                legs[index - 1].points += legs[index].points.dropFirst()
                legs[index - 1].followsPaths = legs[index - 1].followsPaths && legs[index].followsPaths
                legs.remove(at: index)
            } else {
                index += 1
            }
        }
        if legs.count > 1, RouteSketch.length(of: legs[legs.count - 1].points) < mergeGap {
            let last = legs.removeLast()
            legs[legs.count - 1].points += last.points.dropFirst()
            legs[legs.count - 1].followsPaths = legs[legs.count - 1].followsPaths && last.followsPaths
        }

        guard legs.reduce(0, { $0 + RouteSketch.length(of: $1.points) }) >= 30,
              let finish = legs.last?.points.last else {
            return nil
        }

        func location(_ point: PlanePoint) -> CLLocation {
            let coordinate = projection.coordinate(point)
            return CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        }

        var waypoints = legs.compactMap { $0.points.first.map(location) } + [location(finish)]
        if let fixedStart {
            waypoints[0] = CLLocation(latitude: fixedStart.latitude, longitude: fixedStart.longitude)
        }
        if isLoop, waypoints.count > 2 {
            waypoints[waypoints.count - 1] = waypoints[0]
        }

        // Only legs on paths are kept; a straight one is worked out again by the map.
        let routedLegs = legs.map { leg -> [CLLocation] in
            leg.followsPaths ? leg.points.map(location) : []
        }
        return Result(waypoints: waypoints, legs: routedLegs)
    }
}
