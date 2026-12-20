import CoreLocation
import MapKit
import UIKit

/// Makes small map pictures of a route, with the route drawn on top, and keeps them so a
/// list of routes doesn't ask MapKit for the same picture again. Pictures are kept in
/// memory and in the app's Caches folder, keyed by the route, the picture's size and
/// whether it's for light or dark mode.
@MainActor
final class RouteMapSnapshotCache {
    static let shared = RouteMapSnapshotCache()

    private let memory = NSCache<NSString, UIImage>()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    private let folder: URL?

    private init() {
        memory.countLimit = 200
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        folder = caches?.appendingPathComponent("RouteMapThumbnails", isDirectory: true)
        if let folder {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    /// The picture for this key, if it's already been made.
    func cachedImage(for key: String, scale: CGFloat) -> UIImage? {
        if let image = memory.object(forKey: key as NSString) {
            return image
        }
        guard let url = fileURL(for: key),
              let data = try? Data(contentsOf: url),
              let image = UIImage(data: data, scale: scale) else { return nil }
        memory.setObject(image, forKey: key as NSString)
        return image
    }

    /// The picture for this key, made now if it hasn't been. Returns nil if MapKit couldn't
    /// make one, for example with no network the first time.
    func image(
        for key: String,
        locations: [CLLocation],
        size: CGSize,
        scale: CGFloat,
        dark: Bool
    ) async -> UIImage? {
        if let image = cachedImage(for: key, scale: scale) {
            return image
        }
        if let task = inFlight[key] {
            return await task.value
        }
        let coordinates = locations.map(\.coordinate)
        let task = Task<UIImage?, Never> {
            await Self.render(coordinates: coordinates, size: size, scale: scale, dark: dark)
        }
        inFlight[key] = task
        let image = await task.value
        inFlight[key] = nil

        if let image {
            memory.setObject(image, forKey: key as NSString)
            if let url = fileURL(for: key), let data = image.pngData() {
                try? data.write(to: url, options: .atomic)
            }
        }
        return image
    }

    private func fileURL(for key: String) -> URL? {
        folder?.appendingPathComponent("\(Self.stableHash(key)).png")
    }

    /// A hash that stays the same between launches (Swift's own hasher doesn't).
    private static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    private static func render(
        coordinates: [CLLocationCoordinate2D],
        size: CGSize,
        scale: CGFloat,
        dark: Bool
    ) async -> UIImage? {
        guard coordinates.count > 1, size.width > 0, size.height > 0 else { return nil }

        let options = MKMapSnapshotter.Options()
        options.mapRect = fittedRect(for: coordinates, aspect: size.width / size.height)
        options.size = size
        options.scale = scale
        options.traitCollection = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
        let configuration = MKStandardMapConfiguration(emphasisStyle: .muted)
        configuration.pointOfInterestFilter = .excludingAll
        configuration.showsTraffic = false
        options.preferredConfiguration = configuration

        let snapshotter = MKMapSnapshotter(options: options)
        let snapshot: MKMapSnapshotter.Snapshot? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                snapshotter.start(with: .main) { snapshot, _ in
                    continuation.resume(returning: snapshot)
                }
            }
        } onCancel: {
            snapshotter.cancel()
        }
        guard let snapshot else { return nil }

        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { context in
            snapshot.image.draw(at: .zero)
            let points = coordinates.map { snapshot.point(for: $0) }
            let cg = context.cgContext

            let path = CGMutablePath()
            path.addLines(between: points)
            cg.setLineCap(.round)
            cg.setLineJoin(.round)

            // A pale edge under the line keeps it readable on busy map areas.
            cg.addPath(path)
            cg.setStrokeColor(UIColor.white.withAlphaComponent(dark ? 0.35 : 0.9).cgColor)
            cg.setLineWidth(5)
            cg.strokePath()

            cg.addPath(path)
            cg.setStrokeColor(UIColor.systemBlue.cgColor)
            cg.setLineWidth(3)
            cg.strokePath()

            if let start = points.first, let finish = points.last {
                let startCoordinate = CLLocation(latitude: coordinates[0].latitude, longitude: coordinates[0].longitude)
                let finishCoordinate = CLLocation(
                    latitude: coordinates[coordinates.count - 1].latitude,
                    longitude: coordinates[coordinates.count - 1].longitude
                )
                // A loop finishes where it starts, so it only gets the start dot.
                if finishCoordinate.distance(from: startCoordinate) > 40 {
                    drawDot(at: finish, color: .systemRed, in: cg)
                }
                drawDot(at: start, color: .systemGreen, in: cg)
            }
        }
    }

    private static func drawDot(at point: CGPoint, color: UIColor, in context: CGContext) {
        let radius: CGFloat = 4.5
        let rect = CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)
        context.setFillColor(color.cgColor)
        context.fillEllipse(in: rect)
        context.setStrokeColor(UIColor.white.cgColor)
        context.setLineWidth(1.5)
        context.strokeEllipse(in: rect)
    }

    /// The route's bounds with some room around it, at least a few hundred metres across,
    /// and shaped like the picture so the route sits in the middle.
    private static func fittedRect(for coordinates: [CLLocationCoordinate2D], aspect: CGFloat) -> MKMapRect {
        let points = coordinates.map(MKMapPoint.init)
        let minX = points.map(\.x).min() ?? 0
        let maxX = points.map(\.x).max() ?? 0
        let minY = points.map(\.y).min() ?? 0
        let maxY = points.map(\.y).max() ?? 0

        let perMeter = MKMapPointsPerMeterAtLatitude(coordinates[0].latitude)
        let minimum = 300 * perMeter
        var width = max(maxX - minX, minimum) * 1.35
        var height = max(maxY - minY, minimum) * 1.35
        let ratio = Double(max(aspect, 0.01))
        if width / height < ratio {
            width = height * ratio
        } else {
            height = width / ratio
        }
        let centerX = (minX + maxX) / 2
        let centerY = (minY + maxY) / 2
        return MKMapRect(x: centerX - width / 2, y: centerY - height / 2, width: width, height: height)
    }
}
