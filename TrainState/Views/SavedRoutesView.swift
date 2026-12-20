import SwiftData
import SwiftUI
import UIKit
import CoreLocation

struct SavedRoutesView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(
        filter: #Predicate<WorkoutRoute> { route in
            route.workout == nil
        },
        sort: \WorkoutRoute.updatedAt,
        order: .reverse
    ) private var routes: [WorkoutRoute]
    @State private var showingCreateRoute = false
    @State private var editingRoute: WorkoutRoute?
    @State private var routeToDelete: WorkoutRoute?
    @State private var showingDeleteConfirmation = false
    @State private var playingRoute: WorkoutRoute?

    private var savedRoutes: [WorkoutRoute] {
        routes.filter { !($0.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        showingCreateRoute = true
                    } label: {
                        HStack(spacing: 14) {
                            WorkoutTypeBadge(systemImage: "map.fill", tint: .green, size: 44)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Plan a New Route")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text("Draw an area or drop points on the map")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                if savedRoutes.isEmpty {
                    ContentUnavailableView(
                        "No Saved Routes",
                        systemImage: "map",
                        description: Text("Create reusable running and cycling routes from the map.")
                    )
                } else {
                    Section("Saved Routes") {
                    ForEach(savedRoutes) { route in
                        Button {
                            editingRoute = route
                        } label: {
                            routeRow(route)
                        }
                        .buttonStyle(.plain)
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            if (route.decodedRoute?.count ?? 0) > 1 {
                                Button {
                                    playingRoute = route
                                } label: {
                                    Label("Play", systemImage: "play.fill")
                                }
                                .tint(.green)
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                routeToDelete = route
                                showingDeleteConfirmation = true
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Routes")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showingCreateRoute = true
                    } label: {
                        Label("New Route", systemImage: "plus")
                            .labelStyle(.iconOnly)
                            .fontWeight(.semibold)
                    }
                    .nativeProminentCircleButton()
                    .accessibilityLabel("New Route")
                }
            }
            .sheet(isPresented: $showingCreateRoute) {
                SavedRouteEditorSheet(route: nil)
            }
            .sheet(item: $editingRoute) { route in
                SavedRouteEditorSheet(route: route)
            }
            .fullScreenCover(item: $playingRoute) { route in
                RoutePlaybackView(
                    route: route.decodedRoute ?? [],
                    title: route.name ?? "Route",
                    tint: .green
                )
            }
            .confirmationDialog("Delete Route", isPresented: $showingDeleteConfirmation, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    deleteSelectedRoute()
                }
                Button("Cancel", role: .cancel) {
                    routeToDelete = nil
                }
            } message: {
                Text("This saved route will be permanently deleted.")
            }
        }
    }

    private func routeRow(_ route: WorkoutRoute) -> some View {
        HStack(spacing: 14) {
            Group {
                if let locations = route.decodedRoute, locations.count > 1 {
                    RouteMapThumbnail(
                        locations: locations,
                        cacheKey: "\(route.id.uuidString)-\(route.updatedAt.timeIntervalSince1970)-\(locations.count)"
                    )
                } else {
                    Color(.tertiarySystemFill)
                        .overlay {
                            Image(systemName: "map")
                                .foregroundStyle(.secondary)
                        }
                }
            }
            .frame(width: 72, height: 72)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                Text(route.name ?? "Untitled Route")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let locations = route.decodedRoute, locations.count > 1 {
                    Text("\(String(format: "%.2f", locations.routeDistanceKilometers)) km")
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else {
                    Text("No route points saved.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Text("Updated \(route.updatedAt.formatted(date: .abbreviated, time: .omitted))")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }

            Spacer(minLength: 8)

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private func deleteSelectedRoute() {
        guard let routeToDelete else { return }
        modelContext.delete(routeToDelete)
        try? modelContext.save()
        self.routeToDelete = nil
    }
}

struct SavedRoutePickerView: View {
    @Environment(\.dismiss) private var dismiss
    let routes: [WorkoutRoute]
    let tintColor: Color
    let onSelect: (WorkoutRoute) -> Void

    var body: some View {
        NavigationStack {
            List {
                ForEach(routes) { route in
                    Button {
                        onSelect(route)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(route.name ?? "Untitled Route")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.primary)

                            if let locations = route.decodedRoute {
                                HStack {
                                    Label("\(String(format: "%.2f", locations.routeDistanceKilometers)) km", systemImage: "ruler")
                                    Text("\(locations.count) points")
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                }
            }
            .navigationTitle("Choose Route")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .tint(tintColor)
        }
    }
}

private struct SavedRouteEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    let route: WorkoutRoute?

    @State private var name: String
    @State private var draftRoute: [CLLocation]
    @State private var draftWaypoints: [CLLocation]
    @State private var waypointHistory: [[CLLocation]] = []
    @State private var showingFullScreenRoutePlanner = false
    @State private var showingRoutePlayback = false

    init(route: WorkoutRoute?) {
        self.route = route
        _name = State(initialValue: route?.name ?? "New Route")
        _draftRoute = State(initialValue: route?.decodedRoute ?? [])
        _draftWaypoints = State(initialValue: route?.decodedWaypoints ?? route?.decodedRoute ?? [])
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Route Name") {
                    TextField("Route name", text: $name)
                }

                Section {
                    Button {
                        showingFullScreenRoutePlanner = true
                    } label: {
                        Label(draftWaypoints.isEmpty ? "Create Route on Map" : "Edit Route on Map", systemImage: "map")
                    }

                    HStack {
                        Label("\(String(format: "%.2f", draftRoute.routeDistanceKilometers)) km", systemImage: "ruler")
                        Spacer()
                        Text("\(draftWaypoints.count) points")
                            .foregroundStyle(.secondary)
                    }
                    .font(.subheadline.weight(.semibold))

                    HStack {
                        Button {
                            undoLastPoint()
                        } label: {
                            Label("Undo", systemImage: "arrow.uturn.backward")
                        }
                        .disabled(!canUndo)

                        Spacer()

                        Button(role: .destructive) {
                            storeUndoState(draftWaypoints)
                            draftRoute.removeAll()
                            draftWaypoints.removeAll()
                        } label: {
                            Label("Clear", systemImage: "trash")
                        }
                        .disabled(draftWaypoints.isEmpty)
                    }
                    .buttonStyle(.borderless)

                    if draftRoute.count > 1 {
                        RouteMapView(route: draftRoute)
                            .frame(height: 220)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .allowsHitTesting(false)

                        Button {
                            showingRoutePlayback = true
                        } label: {
                            Label("Play Through Route", systemImage: "play.fill")
                        }
                    }
                } header: {
                    Text("Map")
                } footer: {
                    Text("Open the full-screen map to add and move points, or generate a loop or a start-to-finish route for a set distance. Add at least a start and finish point.")
                }
            }
            .navigationTitle(route == nil ? "New Route" : "Edit Route")
            .navigationBarTitleDisplayMode(.inline)
            .fullScreenCover(isPresented: $showingRoutePlayback) {
                RoutePlaybackView(
                    route: draftRoute,
                    title: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Route" : name,
                    tint: .green
                )
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saveRoute()
                    }
                    .disabled(!canSave)
                }
            }
            .fullScreenCover(isPresented: $showingFullScreenRoutePlanner) {
                RoutePlannerSheetView(
                    route: draftRoute,
                    waypoints: draftWaypoints,
                    tintColor: .blue
                ) { route, waypoints in
                    storeUndoState(draftWaypoints)
                    draftRoute = route
                    draftWaypoints = waypoints
                }
            }
        }
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && routeIsReady
    }

    private var routeIsReady: Bool {
        guard draftWaypoints.count > 1,
              draftRoute.count > 1,
              let firstWaypoint = draftWaypoints.first,
              let lastWaypoint = draftWaypoints.last,
              let firstRoutePoint = draftRoute.first,
              let lastRoutePoint = draftRoute.last else {
            return false
        }

        return firstRoutePoint.distance(from: firstWaypoint) < 50
            && lastRoutePoint.distance(from: lastWaypoint) < 50
    }

    private func undoLastPoint() {
        if let previousWaypoints = waypointHistory.popLast() {
            draftWaypoints = previousWaypoints
            draftRoute.removeAll()
        } else if !draftWaypoints.isEmpty {
            draftWaypoints.removeLast()
            draftRoute.removeAll()
        }
    }

    private var canUndo: Bool {
        !waypointHistory.isEmpty || !draftWaypoints.isEmpty
    }

    private func storeUndoState(_ waypoints: [CLLocation]) {
        guard !waypoints.isEmpty else { return }
        waypointHistory.append(waypoints)
    }

    private func saveRoute() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, draftRoute.count > 1, draftWaypoints.count > 1 else { return }

        let routeToSave = route ?? WorkoutRoute()
        routeToSave.name = trimmedName
        routeToSave.decodedRoute = draftRoute
        routeToSave.decodedWaypoints = draftWaypoints
        routeToSave.updatedAt = Date()

        if route == nil {
            routeToSave.createdAt = Date()
            modelContext.insert(routeToSave)
        }

        try? modelContext.save()
        dismiss()
    }
}

#Preview {
    SavedRoutesView()
        .modelContainer(for: [WorkoutRoute.self, Workout.self, WorkoutSubcategoryRating.self], inMemory: true)
}

/// A small map picture of the route, with the route drawn on top. Shows the route's shape
/// on its own until the map picture is ready, or if it can't be made.
private struct RouteMapThumbnail: View {
    let locations: [CLLocation]
    let cacheKey: String
    var size = CGSize(width: 72, height: 72)

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?

    private var key: String {
        "\(cacheKey)-\(Int(size.width))x\(Int(size.height))@\(Int(displayScale))-\(colorScheme == .dark ? "dark" : "light")"
    }

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .transition(.opacity)
            } else {
                RouteShapeThumbnail(locations: locations)
            }
        }
        .frame(width: size.width, height: size.height)
        .animation(.easeOut(duration: 0.2), value: image != nil)
        .task(id: key) {
            let cache = RouteMapSnapshotCache.shared
            if let cached = cache.cachedImage(for: key, scale: displayScale) {
                image = cached
                return
            }
            image = nil
            let made = await cache.image(
                for: key,
                locations: locations,
                size: size,
                scale: displayScale,
                dark: colorScheme == .dark
            )
            if !Task.isCancelled, let made {
                image = made
            }
        }
        .accessibilityHidden(true)
    }
}

/// A lightweight drawing of a route's shape, shown while the map picture loads.
private struct RouteShapeThumbnail: View {
    let locations: [CLLocation]

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color.green.opacity(0.18), Color.blue.opacity(0.14)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            GeometryReader { geometry in
                let points = normalizedPoints(in: geometry.size, inset: 12)
                Path { path in
                    guard let first = points.first else { return }
                    path.move(to: first)
                    for point in points.dropFirst() {
                        path.addLine(to: point)
                    }
                }
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                if let start = points.first {
                    Circle()
                        .fill(Color.green)
                        .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
                        .frame(width: 8, height: 8)
                        .position(start)
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func normalizedPoints(in size: CGSize, inset: CGFloat) -> [CGPoint] {
        guard locations.count > 1 else { return [] }
        let latitudes = locations.map(\.coordinate.latitude)
        let meanLatitude = latitudes.reduce(0, +) / Double(latitudes.count)
        let scaleX = cos(meanLatitude * .pi / 180)
        let raw = locations.map { CGPoint(x: $0.coordinate.longitude * scaleX, y: -$0.coordinate.latitude) }
        guard let minX = raw.map(\.x).min(), let maxX = raw.map(\.x).max(),
              let minY = raw.map(\.y).min(), let maxY = raw.map(\.y).max() else { return [] }
        let width = max(maxX - minX, 0.000001)
        let height = max(maxY - minY, 0.000001)
        let available = CGSize(width: max(size.width - inset * 2, 1), height: max(size.height - inset * 2, 1))
        let scale = min(available.width / width, available.height / height)
        let offsetX = (size.width - width * scale) / 2
        let offsetY = (size.height - height * scale) / 2
        return raw.map { CGPoint(x: ($0.x - minX) * scale + offsetX, y: ($0.y - minY) * scale + offsetY) }
    }
}
