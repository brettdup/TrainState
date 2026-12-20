import SwiftUI
import MapKit
import CoreLocation

/// Animated play-through of a route. A marker travels the path, the part already
/// covered is drawn in colour, and the camera can follow it in 3D or show the whole route.
/// Works for recorded workout routes (with a live clock and pace) and planned routes
/// (distance only, since their timestamps are placeholders).
struct RoutePlaybackView: View {
    @Environment(\.dismiss) private var dismiss

    let title: String
    let tint: Color
    let autoplay: Bool

    private let coordinates: [CLLocationCoordinate2D]
    private let cumulativeMeters: [Double]
    private let timestamps: [Date]
    private let hasRecordedTimes: Bool

    @State private var progress: Double = 0
    @State private var isPlaying = false
    @State private var speed: Double = 1
    @State private var followsMarker = true
    @State private var isScrubbing = false
    @State private var smoothedHeading: Double = 0
    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var showsSatellite = false

    init(route: [CLLocation], title: String = "Route", tint: Color = .blue, autoplay: Bool = true) {
        self.title = title
        self.tint = tint
        self.autoplay = autoplay

        let cleaned = route.filter { CLLocationCoordinate2DIsValid($0.coordinate) }
        coordinates = cleaned.map(\.coordinate)

        var running: [Double] = []
        running.reserveCapacity(cleaned.count)
        var total = 0.0
        for index in cleaned.indices {
            if index > 0 {
                total += cleaned[index].distance(from: cleaned[index - 1])
            }
            running.append(total)
        }
        cumulativeMeters = running
        timestamps = cleaned.map(\.timestamp)

        if let first = cleaned.first?.timestamp, let last = cleaned.last?.timestamp, cleaned.count > 1 {
            let span = last.timeIntervalSince(first)
            let increasing = zip(cleaned, cleaned.dropFirst()).allSatisfy { pair in
                pair.1.timestamp >= pair.0.timestamp
            }
            hasRecordedTimes = span > 30 && increasing
        } else {
            hasRecordedTimes = false
        }
    }

    // MARK: - Derived values

    private var totalMeters: Double { cumulativeMeters.last ?? 0 }

    /// Seconds a full play-through takes at 1×, scaled a little with route length.
    private var baseDuration: Double {
        min(max(12 + totalMeters / 1000 * 2.5, 15), 60)
    }

    private var current: PlaybackPoint { point(at: progress) }

    private var travelledCoordinates: [CLLocationCoordinate2D] {
        guard coordinates.count > 1 else { return coordinates }
        let here = current
        var result = Array(coordinates[0...here.segmentStart])
        result.append(here.coordinate)
        return result
    }

    private var interactionModes: MapInteractionModes {
        followsMarker && isPlaying ? [] : .all
    }

    // MARK: - Body

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                map
                    .ignoresSafeArea(edges: .bottom)

                controlPanel
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        isPlaying = false
                        dismiss()
                    } label: {
                        Label("Close", systemImage: "xmark")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showsSatellite.toggle()
                    } label: {
                        Label(showsSatellite ? "Standard Map" : "Satellite Map",
                              systemImage: showsSatellite ? "map" : "globe.europe.africa.fill")
                    }
                }
            }
        }
        .onAppear {
            smoothedHeading = targetHeading(at: 0)
            updateCamera(snap: true)
        }
        .task {
            guard autoplay else { return }
            try? await Task.sleep(for: .milliseconds(700))
            if progress == 0 && !isPlaying {
                isPlaying = true
            }
        }
        .task(id: isPlaying) {
            guard isPlaying else { return }
            var last = Date()
            while !Task.isCancelled && isPlaying {
                try? await Task.sleep(for: .milliseconds(33))
                let now = Date()
                let delta = now.timeIntervalSince(last)
                last = now
                guard !isScrubbing else { continue }
                progress = min(1, progress + delta * speed / baseDuration)
                updateCamera(snap: false)
                if progress >= 1 {
                    isPlaying = false
                }
            }
        }
        .onChange(of: progress) { _, _ in
            if !isPlaying {
                updateCamera(snap: true)
            }
        }
    }

    private var map: some View {
        Map(position: $cameraPosition, interactionModes: interactionModes) {
            MapPolyline(coordinates: coordinates)
                .stroke(Color.gray.opacity(0.55), style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))

            if travelledCoordinates.count > 1 {
                MapPolyline(coordinates: travelledCoordinates)
                    .stroke(tint, style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
            }

            if let start = coordinates.first {
                Marker("Start", systemImage: "flag.fill", coordinate: start)
                    .tint(.green)
            }

            if coordinates.count > 1, let finish = coordinates.last {
                Marker("Finish", systemImage: "flag.checkered", coordinate: finish)
                    .tint(.red)
            }

            if !coordinates.isEmpty {
                Annotation("Position", coordinate: current.coordinate, anchor: .center) {
                    Circle()
                        .fill(tint)
                        .frame(width: 18, height: 18)
                        .overlay(Circle().stroke(Color.white, lineWidth: 3))
                        .shadow(color: .black.opacity(0.3), radius: 4, y: 1)
                }
                .annotationTitles(.hidden)
            }
        }
        .mapStyle(showsSatellite ? .hybrid(elevation: .realistic) : .standard(elevation: .realistic))
        .mapControls {
            MapCompass()
            MapScaleView()
        }
    }

    // MARK: - Controls

    private var controlPanel: some View {
        VStack(spacing: 14) {
            HStack(spacing: 0) {
                statColumn("Distance", String(format: "%.2f km", current.meters / 1000))
                if hasRecordedTimes {
                    statColumn("Time", formattedClock(elapsedSeconds))
                    statColumn("Avg Pace", paceText)
                } else {
                    statColumn("Total", String(format: "%.2f km", totalMeters / 1000))
                }
            }

            Slider(value: $progress, in: 0...1, onEditingChanged: { editing in
                isScrubbing = editing
            })
            .tint(tint)
            .accessibilityLabel("Route position")
            .accessibilityValue("\(Int(progress * 100)) percent")

            HStack {
                Button {
                    speed = speed >= 4 ? 1 : speed * 2
                } label: {
                    Text("\(Int(speed))×")
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .frame(width: 44, height: 36)
                }
                .nativeSecondaryActionButton()
                .accessibilityLabel("Playback speed \(Int(speed)) times")

                Spacer()

                Button {
                    if progress >= 1 {
                        progress = 0
                    }
                    isPlaying.toggle()
                } label: {
                    Image(systemName: isPlaying ? "pause.fill" : (progress >= 1 ? "arrow.counterclockwise" : "play.fill"))
                        .font(.title2.weight(.semibold))
                        .frame(width: 44, height: 44)
                }
                .nativeProminentCircleButton()
                .tint(tint)
                .accessibilityLabel(isPlaying ? "Pause" : (progress >= 1 ? "Replay" : "Play"))

                Spacer()

                Button {
                    followsMarker.toggle()
                    updateCamera(snap: true)
                } label: {
                    Image(systemName: followsMarker ? "location.north.line.fill" : "map")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 44, height: 36)
                }
                .nativeSecondaryActionButton()
                .accessibilityLabel(followsMarker ? "Show whole route" : "Follow marker")
            }
        }
        .padding(18)
        .modifier(PlaybackPanelBackground())
    }

    private func statColumn(_ label: String, _ value: String) -> some View {
        VStack(spacing: 2) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.title3, design: .rounded, weight: .bold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Camera

    private func updateCamera(snap: Bool) {
        guard !coordinates.isEmpty else { return }
        guard followsMarker else {
            if snap {
                withAnimation(.easeInOut(duration: 0.6)) {
                    cameraPosition = .automatic
                }
            }
            return
        }

        let target = targetHeading(at: progress)
        if snap {
            smoothedHeading = target
        } else {
            let difference = (target - smoothedHeading + 540).truncatingRemainder(dividingBy: 360) - 180
            smoothedHeading = (smoothedHeading + difference * 0.08 + 360).truncatingRemainder(dividingBy: 360)
        }

        let camera = MapCamera(
            centerCoordinate: current.coordinate,
            distance: 900,
            heading: smoothedHeading,
            pitch: 55
        )
        cameraPosition = .camera(camera)
    }

    /// Direction of travel, looking a short way ahead so the camera doesn't twitch on GPS noise.
    private func targetHeading(at progress: Double) -> Double {
        guard totalMeters > 0 else { return 0 }
        let lookAhead = min(80 / totalMeters, 0.05)
        let here = point(at: progress).coordinate
        let ahead = point(at: min(1, progress + lookAhead)).coordinate
        if abs(here.latitude - ahead.latitude) < 1e-9 && abs(here.longitude - ahead.longitude) < 1e-9 {
            let behind = point(at: max(0, progress - lookAhead)).coordinate
            return bearing(from: behind, to: here)
        }
        return bearing(from: here, to: ahead)
    }

    private func bearing(from start: CLLocationCoordinate2D, to end: CLLocationCoordinate2D) -> Double {
        let lat1 = start.latitude * .pi / 180
        let lat2 = end.latitude * .pi / 180
        let deltaLon = (end.longitude - start.longitude) * .pi / 180
        let y = sin(deltaLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(deltaLon)
        let degrees = atan2(y, x) * 180 / .pi
        return (degrees + 360).truncatingRemainder(dividingBy: 360)
    }

    // MARK: - Position along the route

    private struct PlaybackPoint {
        let coordinate: CLLocationCoordinate2D
        let segmentStart: Int
        let fraction: Double
        let meters: Double
    }

    private func point(at progress: Double) -> PlaybackPoint {
        guard coordinates.count > 1, totalMeters > 0 else {
            return PlaybackPoint(
                coordinate: coordinates.first ?? CLLocationCoordinate2D(latitude: 0, longitude: 0),
                segmentStart: 0,
                fraction: 0,
                meters: 0
            )
        }

        let target = min(max(progress, 0), 1) * totalMeters
        var low = 1
        var high = coordinates.count - 1
        while low < high {
            let mid = (low + high) / 2
            if cumulativeMeters[mid] < target {
                low = mid + 1
            } else {
                high = mid
            }
        }

        let startMeters = cumulativeMeters[low - 1]
        let endMeters = cumulativeMeters[low]
        let fraction = endMeters > startMeters ? (target - startMeters) / (endMeters - startMeters) : 0
        let a = coordinates[low - 1]
        let b = coordinates[low]
        let coordinate = CLLocationCoordinate2D(
            latitude: a.latitude + (b.latitude - a.latitude) * fraction,
            longitude: a.longitude + (b.longitude - a.longitude) * fraction
        )
        return PlaybackPoint(coordinate: coordinate, segmentStart: low - 1, fraction: fraction, meters: target)
    }

    private var elapsedSeconds: TimeInterval {
        guard hasRecordedTimes, let first = timestamps.first else { return 0 }
        let here = current
        let next = min(here.segmentStart + 1, timestamps.count - 1)
        let segmentStartTime = timestamps[here.segmentStart]
        let segmentSeconds = timestamps[next].timeIntervalSince(segmentStartTime)
        let time = segmentStartTime.addingTimeInterval(segmentSeconds * here.fraction)
        return max(time.timeIntervalSince(first), 0)
    }

    private var paceText: String {
        let kilometers = current.meters / 1000
        guard kilometers > 0.05, elapsedSeconds > 0 else { return "--" }
        let secondsPerKilometer = Int(elapsedSeconds / kilometers)
        return String(format: "%d:%02d /km", secondsPerKilometer / 60, secondsPerKilometer % 60)
    }

    private func formattedClock(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}

/// Liquid Glass panel on iOS 26, thick material before it.
private struct PlaybackPanelBackground: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        } else {
            content
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        }
    }
}

#Preview {
    let start = Date()
    let route = (0..<60).map { index -> CLLocation in
        let angle = Double(index) / 60 * 2 * .pi
        return CLLocation(
            coordinate: CLLocationCoordinate2D(
                latitude: -33.92 + 0.006 * sin(angle),
                longitude: 18.42 + 0.009 * cos(angle)
            ),
            altitude: 0,
            horizontalAccuracy: 5,
            verticalAccuracy: 5,
            timestamp: start.addingTimeInterval(Double(index) * 20)
        )
    }
    return RoutePlaybackView(route: route, title: "Morning Run", tint: .blue)
}
