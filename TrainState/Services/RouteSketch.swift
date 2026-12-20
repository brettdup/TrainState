import Foundation
import CoreLocation

/// A point on a flat map, in metres east (x) and north (y) of an origin.
struct PlanePoint: Equatable, Sendable {
    var x: Double
    var y: Double

    func distance(to other: PlanePoint) -> Double {
        hypot(x - other.x, y - other.y)
    }
}

/// Converts between coordinates and flat metres around an origin. Accurate enough over the
/// few kilometres a drawn route covers.
struct PlaneProjection: Sendable {
    let origin: CLLocationCoordinate2D
    private let metersPerDegreeLatitude = 110_540.0
    private let metersPerDegreeLongitude: Double

    init(origin: CLLocationCoordinate2D) {
        self.origin = origin
        metersPerDegreeLongitude = max(111_320 * cos(origin.latitude * .pi / 180), 1)
    }

    func point(_ coordinate: CLLocationCoordinate2D) -> PlanePoint {
        PlanePoint(
            x: (coordinate.longitude - origin.longitude) * metersPerDegreeLongitude,
            y: (coordinate.latitude - origin.latitude) * metersPerDegreeLatitude
        )
    }

    func coordinate(_ point: PlanePoint) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(
            latitude: origin.latitude + point.y / metersPerDegreeLatitude,
            longitude: origin.longitude + point.x / metersPerDegreeLongitude
        )
    }
}

/// The geometry behind turning a finger-drawn line into a route on real paths. Everything
/// here is plain maths on flat points, so it can be checked without MapKit.
enum RouteSketch {
    // MARK: - Lines

    static func length(of points: [PlanePoint]) -> Double {
        zip(points, points.dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) }
    }

    /// The distance along the line to each point.
    static func cumulativeLengths(of points: [PlanePoint]) -> [Double] {
        var result: [Double] = []
        result.reserveCapacity(points.count)
        var total = 0.0
        for (index, point) in points.enumerated() {
            if index > 0 {
                total += points[index - 1].distance(to: point)
            }
            result.append(total)
        }
        return result
    }

    /// Drops points closer than `gap` metres to the one before; the end always stays.
    static func removingNearDuplicates(_ points: [PlanePoint], gap: Double = 2) -> [PlanePoint] {
        guard var last = points.first else { return [] }
        var result = [last]
        for point in points.dropFirst() where point.distance(to: last) >= gap {
            result.append(point)
            last = point
        }
        if let end = points.last, points.count > 1, result.last != end {
            if result.count > 1 {
                result[result.count - 1] = end
            } else {
                result.append(end)
            }
        }
        return result
    }

    static func distance(from point: PlanePoint, toSegment start: PlanePoint, _ end: PlanePoint) -> Double {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else { return point.distance(to: start) }
        let t = max(0, min(1, ((point.x - start.x) * dx + (point.y - start.y) * dy) / lengthSquared))
        return hypot(point.x - (start.x + t * dx), point.y - (start.y + t * dy))
    }

    static func distance(from point: PlanePoint, to line: [PlanePoint]) -> Double {
        guard let first = line.first else { return .infinity }
        guard line.count > 1 else { return point.distance(to: first) }
        var best = Double.infinity
        for index in 0..<(line.count - 1) {
            best = min(best, distance(from: point, toSegment: line[index], line[index + 1]))
        }
        return best
    }

    /// Where the nearest point of the line to `point` lies, as a distance along the line,
    /// and how far away it is.
    static func projection(of point: PlanePoint, onto line: [PlanePoint], cumulative: [Double]) -> (along: Double, distance: Double) {
        guard line.count > 1 else {
            return (0, line.first.map { point.distance(to: $0) } ?? .infinity)
        }
        var best: (along: Double, distance: Double) = (0, .infinity)
        for index in 0..<(line.count - 1) {
            let a = line[index]
            let b = line[index + 1]
            let dx = b.x - a.x
            let dy = b.y - a.y
            let lengthSquared = dx * dx + dy * dy
            let t = lengthSquared == 0 ? 0 : max(0, min(1, ((point.x - a.x) * dx + (point.y - a.y) * dy) / lengthSquared))
            let nearest = PlanePoint(x: a.x + t * dx, y: a.y + t * dy)
            let offset = point.distance(to: nearest)
            if offset < best.distance {
                best = (cumulative[index] + t * lengthSquared.squareRoot(), offset)
            }
        }
        return best
    }

    /// Ramer–Douglas–Peucker: the indices of the points that matter to the shape, within
    /// `tolerance` metres.
    static func simplifiedIndices(_ points: [PlanePoint], tolerance: Double) -> [Int] {
        guard points.count > 2 else { return Array(points.indices) }
        var keep = Array(repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true

        var ranges = [(0, points.count - 1)]
        while let (start, end) = ranges.popLast() {
            guard end > start + 1 else { continue }
            var farthestIndex = start
            var farthestDistance = 0.0
            for index in (start + 1)..<end {
                let offset = distance(from: points[index], toSegment: points[start], points[end])
                if offset > farthestDistance {
                    farthestDistance = offset
                    farthestIndex = index
                }
            }
            if farthestDistance > tolerance {
                keep[farthestIndex] = true
                ranges.append((start, farthestIndex))
                ranges.append((farthestIndex, end))
            }
        }
        return points.indices.filter { keep[$0] }
    }

    // MARK: - Anchors

    /// The first points to route through: the corners of the sketch, plus extra points on
    /// long stretches, at most `maximumCount`, and none within `minimumGap` metres along the
    /// line (or 20 m in a straight line) of the one before.
    static func initialAnchors(
        _ points: [PlanePoint],
        tolerance: Double,
        maximumSpacing: Double,
        maximumCount: Int,
        minimumGap: Double
    ) -> [Int] {
        guard points.count > 1 else { return Array(points.indices) }
        let cumulative = cumulativeLengths(of: points)
        var tolerance = tolerance
        var spacing = maximumSpacing
        var result = [0, points.count - 1]

        for _ in 0..<12 {
            let corners = simplifiedIndices(points, tolerance: tolerance)
            var anchors = [corners[0]]
            for (a, b) in zip(corners, corners.dropFirst()) {
                let span = cumulative[b] - cumulative[a]
                let pieces = Int((span / spacing).rounded(.up))
                if pieces > 1 {
                    for piece in 1..<pieces {
                        let target = cumulative[a] + span * Double(piece) / Double(pieces)
                        let nearest = (a...b).min { abs(cumulative[$0] - target) < abs(cumulative[$1] - target) } ?? a
                        if nearest > a, nearest < b {
                            anchors.append(nearest)
                        }
                    }
                }
                anchors.append(b)
            }

            // Leave out points that crowd the one before; the end always stays.
            let last = points.count - 1
            var spaced = [anchors[0]]
            for index in anchors.dropFirst().dropLast() {
                guard let previous = spaced.last else { continue }
                if cumulative[index] - cumulative[previous] >= minimumGap,
                   points[index].distance(to: points[previous]) >= 20 {
                    spaced.append(index)
                }
            }
            if spaced.count > 1,
               let previous = spaced.last,
               cumulative[last] - cumulative[previous] < minimumGap || points[last].distance(to: points[previous]) < 20 {
                spaced.removeLast()
            }
            spaced.append(last)
            result = spaced

            if result.count <= maximumCount { break }
            tolerance *= 1.5
            spacing *= 1.3
        }
        return result
    }

    // MARK: - Comparing a route with the sketch

    /// How far a leg strays from its stretch of sketch, measured both ways, and which point of
    /// the sketch (an index into `section`, one of `allowed`) to route through to pull it closer.
    static func worstDeviation(
        section: [PlanePoint],
        leg: [PlanePoint],
        allowed: [Int]
    ) -> (meters: Double, index: Int?) {
        let allowedSet = Set(allowed)
        var sketchWorst = 0.0
        var bestAllowed: (index: Int, distance: Double)?
        if section.count > 2 {
            for index in 1..<(section.count - 1) {
                let offset = distance(from: section[index], to: leg)
                sketchWorst = max(sketchWorst, offset)
                if allowedSet.contains(index), offset > (bestAllowed?.distance ?? -1) {
                    bestAllowed = (index, offset)
                }
            }
        }

        var routeWorst = 0.0
        var routeWorstPoint: PlanePoint?
        for point in leg {
            let offset = distance(from: point, to: section)
            if offset > routeWorst {
                routeWorst = offset
                routeWorstPoint = point
            }
        }

        let deviation = max(sketchWorst, routeWorst)
        guard let bestAllowed else { return (deviation, nil) }
        guard let target = routeWorstPoint, bestAllowed.distance < deviation * 0.5 else {
            return (deviation, bestAllowed.index)
        }
        // The route wanders away from the sketch: pin it to the sketch point nearest that part.
        let nearest = allowed.min { section[$0].distance(to: target) < section[$1].distance(to: target) }
        return (deviation, nearest)
    }

    // MARK: - Turns and spurs

    /// The first point at least `reach` metres from `points[start]` along the line, going
    /// forward or back.
    static func point(along points: [PlanePoint], from start: Int, reach: Double, forward: Bool) -> PlanePoint {
        var index = start
        var travelled = 0.0
        while true {
            let next = forward ? index + 1 : index - 1
            guard points.indices.contains(next) else { return points[index] }
            travelled += points[index].distance(to: points[next])
            index = next
            if travelled >= reach { return points[index] }
        }
    }

    /// The angle in degrees between two headings: 0 straight on, 180 a full turnaround.
    static func turn(from before: PlanePoint, through here: PlanePoint, to after: PlanePoint) -> Double {
        guard before.distance(to: here) >= 1, after.distance(to: here) >= 1 else { return 0 }
        let first = atan2(here.y - before.y, here.x - before.x)
        let second = atan2(after.y - here.y, after.x - here.x)
        var degrees = abs((second - first) * 180 / .pi).truncatingRemainder(dividingBy: 360)
        if degrees > 180 { degrees = 360 - degrees }
        return degrees
    }

    /// How sharply the line turns at `index`, judged over `reach` metres either side.
    static func turnAngle(_ points: [PlanePoint], at index: Int, reach: Double) -> Double {
        turn(
            from: point(along: points, from: index, reach: reach, forward: false),
            through: points[index],
            to: point(along: points, from: index, reach: reach, forward: true)
        )
    }

    /// How sharply a loop turns at its start, where the end of the line meets its beginning.
    static func loopStartTurn(_ points: [PlanePoint], reach: Double) -> Double {
        guard let first = points.first else { return 0 }
        return turn(
            from: point(along: points, from: points.count - 1, reach: reach, forward: false),
            through: first,
            to: point(along: points, from: 0, reach: reach, forward: true)
        )
    }

    /// Finds where a route runs up a side path to a point and straight back: the outgoing leg
    /// starts by retracing the end of the incoming one. Returns where to cut both legs (keep
    /// `incoming[...incomingEnd]`, then `outgoing[outgoingStart...]`, which meet at
    /// `outgoing[outgoingStart]`), or nil when there's no spur or it's too long to be a slip.
    static func spurCut(
        incoming: [PlanePoint],
        outgoing: [PlanePoint],
        tolerance: Double,
        maximumLength: Double,
        minimumLength: Double = 1
    ) -> (incomingEnd: Int, outgoingStart: Int)? {
        guard incoming.count > 1, outgoing.count > 1 else { return nil }
        let cumulative = cumulativeLengths(of: incoming)
        let total = cumulative[cumulative.count - 1]

        var outgoingStart = 0
        var junction = total
        while outgoingStart + 1 < outgoing.count {
            let projected = projection(of: outgoing[outgoingStart + 1], onto: incoming, cumulative: cumulative)
            guard projected.distance <= tolerance else { break }
            outgoingStart += 1
            junction = min(junction, projected.along)
        }

        let spur = total - junction
        guard outgoingStart > 0, spur >= minimumLength, spur <= maximumLength else { return nil }

        var incomingEnd = 0
        while incomingEnd + 1 < incoming.count, cumulative[incomingEnd + 1] < junction - 0.5 {
            incomingEnd += 1
        }
        return (incomingEnd, outgoingStart)
    }
}
