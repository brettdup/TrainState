import Foundation
import CoreLocation
import CoreGraphics

/// Turns a rough line drawn with a finger into a few route points, so walking directions
/// between them follow real paths close to the drawing.
enum RouteSketch {
    /// Lines shorter than this are treated as a slip of the finger.
    static let minimumLengthMeters: Double = 100
    /// Keeps the number of markers and direction requests reasonable. MapKit limits how many
    /// directions an app can ask for each minute, so fewer points also means a faster route.
    static let maximumPoints = 16

    /// Returns nil when the line is too short to be a route. With `closesLoops`, a line that
    /// ends near where it started becomes a loop.
    static func waypoints(
        from line: [CLLocationCoordinate2D],
        minimumLength: Double = minimumLengthMeters,
        closesLoops: Bool = true
    ) -> [CLLocation]? {
        guard line.count > 1, let origin = line.first else { return nil }

        let metersPerDegreeLongitude = max(111_320 * cos(origin.latitude * .pi / 180), 1)
        let metersPerDegreeLatitude = 110_540.0
        let projected = line.map {
            CGPoint(
                x: ($0.longitude - origin.longitude) * metersPerDegreeLongitude,
                y: ($0.latitude - origin.latitude) * metersPerDegreeLatitude
            )
        }
        let length = Self.length(of: projected)
        guard length >= minimumLength else { return nil }

        // Straight stretches get extra points so directions don't take a different road
        // between two far-apart points.
        let spacing = max(500, length / 12)
        var tolerance = max(20, length * 0.01)
        var points: [CGPoint] = []
        for _ in 0..<10 {
            let simplified = simplify(projected, tolerance: tolerance)
            points = thinned(densified(simplified, spacing: spacing), minimumGap: 60)
            if points.count <= maximumPoints { break }
            tolerance *= 1.6
        }
        guard points.count > 1 else { return nil }

        // A line that ends where it started is a loop, so make the finish match the start exactly.
        if closesLoops,
           points.count > 2,
           let first = points.first,
           let last = points.last,
           hypot(first.x - last.x, first.y - last.y) < max(60, length * 0.08) {
            points[points.count - 1] = first
        }

        return points.map {
            CLLocation(
                latitude: origin.latitude + Double($0.y) / metersPerDegreeLatitude,
                longitude: origin.longitude + Double($0.x) / metersPerDegreeLongitude
            )
        }
    }

    /// Adds a rough line to an existing route. The line joins whichever end of the route it
    /// was drawn from (the finish, or the start of a route that isn't a loop), in whichever
    /// direction it was drawn. Returns nil when the line is too short to add anything.
    static func extend(_ route: [CLLocation], with line: [CLLocationCoordinate2D]) -> [CLLocation]? {
        guard let sketch = waypoints(from: line, minimumLength: 50, closesLoops: false),
              let sketchStart = sketch.first,
              let sketchEnd = sketch.last else {
            return nil
        }
        guard let start = route.first, let finish = route.last else { return sketch }

        let reversedSketch = Array(sketch.reversed())
        let reversedRoute = Array(route.reversed())
        var options: [(gap: CLLocationDistance, points: [CLLocation]?)] = [
            (finish.distance(from: sketchStart), joined(route, sketch)),
            (finish.distance(from: sketchEnd), joined(route, reversedSketch))
        ]
        if route.count > 1, !route.isClosedLoop {
            options.append((start.distance(from: sketchEnd), joined(reversedRoute, reversedSketch).map { Array($0.reversed()) }))
            options.append((start.distance(from: sketchStart), joined(reversedRoute, sketch).map { Array($0.reversed()) }))
        }

        guard var result = options.min(by: { $0.gap < $1.gap })?.points else { return nil }

        // Coming back near the start makes it a loop again.
        if result.count > 2,
           let first = result.first,
           let last = result.last,
           first.distance(from: last) < 60 {
            result[result.count - 1] = first
        }
        return result
    }

    /// The route with the extra points after it, leaving out any that crowd its last point.
    private static func joined(_ route: [CLLocation], _ extra: [CLLocation]) -> [CLLocation]? {
        guard let anchor = route.last else { return extra }
        let added = Array(extra.drop { $0.distance(from: anchor) < 40 })
        return added.isEmpty ? nil : route + added
    }

    // MARK: - Geometry

    private static func length(of points: [CGPoint]) -> Double {
        zip(points, points.dropFirst()).reduce(0) { total, pair in
            total + Double(hypot(pair.1.x - pair.0.x, pair.1.y - pair.0.y))
        }
    }

    /// Ramer–Douglas–Peucker: keeps the points that matter to the shape, within `tolerance` metres.
    private static func simplify(_ points: [CGPoint], tolerance: Double) -> [CGPoint] {
        guard points.count > 2 else { return points }
        var keep = Array(repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true

        var ranges = [(0, points.count - 1)]
        while let (start, end) = ranges.popLast() {
            guard end > start + 1 else { continue }
            var farthestIndex = start
            var farthestDistance = 0.0
            for index in (start + 1)..<end {
                let distance = Double(points[index].distance(toSegmentFrom: points[start], to: points[end]))
                if distance > farthestDistance {
                    farthestDistance = distance
                    farthestIndex = index
                }
            }
            if farthestDistance > tolerance {
                keep[farthestIndex] = true
                ranges.append((start, farthestIndex))
                ranges.append((farthestIndex, end))
            }
        }

        return points.indices.filter { keep[$0] }.map { points[$0] }
    }

    private static func densified(_ points: [CGPoint], spacing: Double) -> [CGPoint] {
        guard let first = points.first else { return [] }
        var result = [first]
        for (a, b) in zip(points, points.dropFirst()) {
            let distance = Double(hypot(b.x - a.x, b.y - a.y))
            let pieces = Int((distance / spacing).rounded(.up))
            if pieces > 1 {
                for step in 1..<pieces {
                    let t = CGFloat(Double(step) / Double(pieces))
                    result.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
                }
            }
            result.append(b)
        }
        return result
    }

    /// Drops points closer than `minimumGap` metres to the last one kept; the end always stays.
    private static func thinned(_ points: [CGPoint], minimumGap: Double) -> [CGPoint] {
        guard let first = points.first, let last = points.last, points.count > 2 else { return points }
        var result = [first]
        for point in points.dropFirst().dropLast() {
            guard let previous = result.last else { continue }
            if Double(hypot(point.x - previous.x, point.y - previous.y)) >= minimumGap {
                result.append(point)
            }
        }
        if let previous = result.last,
           result.count > 1,
           Double(hypot(last.x - previous.x, last.y - previous.y)) < minimumGap {
            result.removeLast()
        }
        result.append(last)
        return result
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
