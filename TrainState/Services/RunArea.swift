import Foundation
import CoreLocation
import CoreGraphics

/// An area drawn on the map that generated routes should stay inside.
///
/// Geometry uses a flat projection around the area's first point, which is accurate
/// enough for the few kilometres a run covers.
struct RunArea: Equatable {
    let coordinates: [CLLocationCoordinate2D]
    private let projected: [CGPoint]
    private let origin: CLLocationCoordinate2D
    private let metersPerDegreeLongitude: Double
    private let metersPerDegreeLatitude: Double = 110_540

    /// Returns nil when the outline is too small or too short to be an area.
    init?(coordinates: [CLLocationCoordinate2D], minimumAreaSquareMeters: Double = 5_000) {
        guard coordinates.count >= 3, let first = coordinates.first else { return nil }
        let origin = first
        let metersPerDegreeLongitude = 111_320 * cos(origin.latitude * .pi / 180)
        let projected = coordinates.map {
            CGPoint(
                x: ($0.longitude - origin.longitude) * metersPerDegreeLongitude,
                y: ($0.latitude - origin.latitude) * 110_540
            )
        }
        guard abs(Self.signedArea(of: projected)) >= minimumAreaSquareMeters else { return nil }

        self.coordinates = coordinates
        self.projected = projected
        self.origin = origin
        self.metersPerDegreeLongitude = metersPerDegreeLongitude
    }

    static func == (lhs: RunArea, rhs: RunArea) -> Bool {
        lhs.coordinates.count == rhs.coordinates.count
            && zip(lhs.coordinates, rhs.coordinates).allSatisfy {
                $0.latitude == $1.latitude && $0.longitude == $1.longitude
            }
    }

    // MARK: - Measurements

    var perimeterMeters: Double {
        let locations = (coordinates + [coordinates[0]]).map {
            CLLocation(latitude: $0.latitude, longitude: $0.longitude)
        }
        return locations.routeDistanceMeters
    }

    /// A point well inside the area, used as the place routes head towards.
    var interiorPoint: CLLocationCoordinate2D {
        let centroid = coordinate(for: Self.centroid(of: projected))
        if contains(centroid) { return centroid }

        let average = CGPoint(
            x: projected.map(\.x).reduce(0, +) / CGFloat(projected.count),
            y: projected.map(\.y).reduce(0, +) / CGFloat(projected.count)
        )
        let averageCoordinate = coordinate(for: average)
        if contains(averageCoordinate) { return averageCoordinate }

        // An odd shape such as a crescent: pick the inside grid point nearest the centre.
        let xs = projected.map(\.x)
        let ys = projected.map(\.y)
        guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else {
            return coordinates[0]
        }
        var best: CGPoint?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        let steps = 16
        for i in 0...steps {
            for j in 0...steps {
                let point = CGPoint(
                    x: minX + (maxX - minX) * CGFloat(i) / CGFloat(steps),
                    y: minY + (maxY - minY) * CGFloat(j) / CGFloat(steps)
                )
                guard Self.polygon(projected, contains: point) else { continue }
                let distance = hypot(point.x - average.x, point.y - average.y)
                if distance < bestDistance {
                    bestDistance = distance
                    best = point
                }
            }
        }
        return best.map(coordinate(for:)) ?? coordinates[0]
    }

    func contains(_ coordinate: CLLocationCoordinate2D) -> Bool {
        Self.polygon(projected, contains: point(for: coordinate))
    }

    /// Moves `coordinate` towards `anchor` until it sits inside the area. `anchor` should be inside.
    func clamped(_ coordinate: CLLocationCoordinate2D, toward anchor: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        guard !contains(coordinate) else { return coordinate }
        let start = point(for: anchor)
        let end = point(for: coordinate)
        var inside: CGFloat = 0
        var outside: CGFloat = 1
        for _ in 0..<20 {
            let middle = (inside + outside) / 2
            let candidate = CGPoint(x: start.x + (end.x - start.x) * middle, y: start.y + (end.y - start.y) * middle)
            if Self.polygon(projected, contains: candidate) {
                inside = middle
            } else {
                outside = middle
            }
        }
        // Stay a little inside the edge so the walking path has room.
        let factor = inside * 0.92
        return self.coordinate(for: CGPoint(x: start.x + (end.x - start.x) * factor, y: start.y + (end.y - start.y) * factor))
    }

    /// The share of the route's length, from 0 to 1, that runs outside the area.
    func fractionOutside(_ route: [CLLocation]) -> Double {
        guard route.count > 1 else { return 0 }
        var total = 0.0
        var outside = 0.0
        for (a, b) in zip(route, route.dropFirst()) {
            let length = a.distance(from: b)
            total += length
            let middle = CLLocationCoordinate2D(
                latitude: (a.coordinate.latitude + b.coordinate.latitude) / 2,
                longitude: (a.coordinate.longitude + b.coordinate.longitude) / 2
            )
            if !contains(middle) {
                outside += length
            }
        }
        return total > 0 ? outside / total : 0
    }

    // MARK: - Projection

    private func point(for coordinate: CLLocationCoordinate2D) -> CGPoint {
        CGPoint(
            x: (coordinate.longitude - origin.longitude) * metersPerDegreeLongitude,
            y: (coordinate.latitude - origin.latitude) * metersPerDegreeLatitude
        )
    }

    private func coordinate(for point: CGPoint) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(
            latitude: origin.latitude + Double(point.y) / metersPerDegreeLatitude,
            longitude: origin.longitude + Double(point.x) / metersPerDegreeLongitude
        )
    }

    private static func polygon(_ polygon: [CGPoint], contains point: CGPoint) -> Bool {
        var isInside = false
        var j = polygon.count - 1
        for i in polygon.indices {
            let pi = polygon[i]
            let pj = polygon[j]
            if (pi.y > point.y) != (pj.y > point.y),
               point.x < (pj.x - pi.x) * (point.y - pi.y) / (pj.y - pi.y) + pi.x {
                isInside.toggle()
            }
            j = i
        }
        return isInside
    }

    private static func signedArea(of polygon: [CGPoint]) -> Double {
        var sum = 0.0
        for (index, point) in polygon.enumerated() {
            let next = polygon[(index + 1) % polygon.count]
            sum += Double(point.x * next.y - next.x * point.y)
        }
        return sum / 2
    }

    private static func centroid(of polygon: [CGPoint]) -> CGPoint {
        let area = signedArea(of: polygon)
        guard abs(area) > 0 else { return polygon.first ?? .zero }
        var cx = 0.0
        var cy = 0.0
        for (index, point) in polygon.enumerated() {
            let next = polygon[(index + 1) % polygon.count]
            let cross = Double(point.x * next.y - next.x * point.y)
            cx += Double(point.x + next.x) * cross
            cy += Double(point.y + next.y) * cross
        }
        return CGPoint(x: cx / (6 * area), y: cy / (6 * area))
    }
}
