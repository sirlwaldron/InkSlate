import SwiftUI
import MapKit
import CoreData
import CoreLocation
import Combine
import os
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

fileprivate let placesMapLog = Logger(subsystem: "com.lucas.InkSlateNew", category: "PlacesMap")

// MARK: - Place Coordinate Helpers

extension Place {
    /// 0,0 (the Core Data default) means "no coordinate captured yet"
    var hasCoordinate: Bool {
        !(latitude == 0 && longitude == 0) && CLLocationCoordinate2DIsValid(coordinate)
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

// MARK: - Map Annotation Clustering Models

private struct PlaceMapCluster: Identifiable {
    let id: String
    let coordinate: CLLocationCoordinate2D
    let places: [Place]
}

private enum MapDisplayItem: Identifiable {
    case single(Place)
    case cluster(PlaceMapCluster)

    var id: String {
        switch self {
        case .single(let place):
            return "place-\(place.objectID.uriRepresentation().absoluteString)"
        case .cluster(let cluster):
            return "cluster-\(cluster.id)"
        }
    }
}

// MARK: - Places Map View

struct PlacesMapView: View {
    @Environment(\.managedObjectContext) private var viewContext
    @Environment(\.dismiss) private var dismiss

    @FetchRequest private var allPlaces: FetchedResults<Place>
    @FetchRequest(
        entity: PlaceCategory.entity(),
        sortDescriptors: [NSSortDescriptor(keyPath: \PlaceCategory.name, ascending: true)]
    ) private var allCategories: FetchedResults<PlaceCategory>

    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var selectedPlace: Place?
    @State private var detailPlace: Place?
    @State private var editingPrefill: PlaceEditorPrefill?
    #if os(iOS)
    @State private var selectedFeature: MapFeature?
    @State private var resolveTask: Task<Void, Never>?
    #endif
    @State private var resolvedItem: MKMapItem?
    @State private var isResolvingFeature = false
    @State private var dismissedLocationBanner = false
    @StateObject private var locationManager = LocationManager.shared

    @AppStorage("hasSeenLocationOnboarding") private var hasSeenLocationOnboarding = false
    @State private var showLocationOnboarding = false

    @State private var visibleRegion: MKCoordinateRegion?

    private static let clusterThreshold = 80

    init() {
        let request = NSFetchRequest<Place>(entityName: "Place")
        request.sortDescriptors = [NSSortDescriptor(keyPath: \Place.name, ascending: true)]
        request.predicate = NSPredicate(format: "latitude != 0 OR longitude != 0")
        _allPlaces = FetchRequest(fetchRequest: request, animation: .default)
    }

    private var mappablePlaces: [Place] {
        allPlaces.filter { !$0.isDeleted && $0.managedObjectContext != nil && $0.hasCoordinate }
    }

    private var displayedAnnotations: [MapDisplayItem] {
        let all = mappablePlaces
        guard all.count > Self.clusterThreshold else {
            return all.map { .single($0) }
        }

        let activeRegion = visibleRegion ?? fallbackRegion()

        // Viewport filter with generous padding so pins don't pop in abruptly while panning.
        let filtered: [Place]
        if activeRegion.span.longitudeDelta < 180 {
            let latHalf = activeRegion.span.latitudeDelta * 0.75
            let lonHalf = activeRegion.span.longitudeDelta * 0.75
            let minLat = activeRegion.center.latitude - latHalf
            let maxLat = activeRegion.center.latitude + latHalf
            let minLon = activeRegion.center.longitude - lonHalf
            let maxLon = activeRegion.center.longitude + lonHalf
            let selectedID = selectedPlace?.objectID

            filtered = all.filter { place in
                if place.objectID == selectedID { return true }
                return place.latitude >= minLat && place.latitude <= maxLat
                    && place.longitude >= minLon && place.longitude <= maxLon
            }
        } else {
            filtered = all
        }

        guard filtered.count > Self.clusterThreshold else {
            return filtered.map { .single($0) }
        }

        // Grid-cluster into an 8×8 grid over the active viewport so MapKit stays responsive.
        let gridDivisions = 8.0
        let cellLat = max(activeRegion.span.latitudeDelta / gridDivisions, 0.0005)
        let cellLon = max(activeRegion.span.longitudeDelta / gridDivisions, 0.0005)

        var buckets: [String: [Place]] = [:]
        var items: [MapDisplayItem] = []
        let selectedID = selectedPlace?.objectID

        for place in filtered {
            if place.objectID == selectedID {
                items.append(.single(place))
                continue
            }
            let latIndex = Int(floor((place.latitude + 90.0) / cellLat))
            let lonIndex = Int(floor((place.longitude + 180.0) / cellLon))
            let key = "\(latIndex)_\(lonIndex)"
            buckets[key, default: []].append(place)
        }

        for (key, group) in buckets {
            if group.count == 1, let single = group.first {
                items.append(.single(single))
            } else if !group.isEmpty {
                let avgLat = group.reduce(0.0) { $0 + $1.latitude } / Double(group.count)
                let avgLon = group.reduce(0.0) { $0 + $1.longitude } / Double(group.count)
                let cluster = PlaceMapCluster(
                    id: "\(key)-\(group.count)",
                    coordinate: CLLocationCoordinate2D(latitude: avgLat, longitude: avgLon),
                    places: group
                )
                items.append(.cluster(cluster))
            }
        }

        return items
    }

    private func categories(for type: PlaceType) -> [PlaceCategory] {
        allCategories.filter { category in
            if let categoryType = category.type, !categoryType.isEmpty {
                return categoryType == type.rawValue
            }
            return inferredPlaceType(for: category) == type
        }
    }

    @MapContentBuilder
    private var mapContent: some MapContent {
        UserAnnotation()
        ForEach(displayedAnnotations) { item in
            switch item {
            case .single(let place):
                Annotation(place.name ?? "Untitled Place", coordinate: place.coordinate) {
                    PlaceMapPin(place: place, isSelected: selectedPlace?.objectID == place.objectID)
                        .onTapGesture {
                            lightHaptic()
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                                #if os(iOS)
                                selectedFeature = nil
                                #endif
                                resolvedItem = nil
                                selectedPlace = place
                            }
                        }
                }
                .annotationTitles(.automatic)
            case .cluster(let cluster):
                Annotation("\(cluster.places.count) places", coordinate: cluster.coordinate) {
                    PlaceMapClusterPin(count: cluster.places.count)
                        .onTapGesture {
                            lightHaptic()
                            zoomIntoCluster(cluster)
                        }
                }
                .annotationTitles(.hidden)
            }
        }
    }

    @ViewBuilder
    private var mapView: some View {
        #if os(iOS)
        Map(position: $cameraPosition, selection: $selectedFeature) {
            mapContent
        }
        #else
        Map(position: $cameraPosition) {
            mapContent
        }
        #endif
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            mapView
                .mapStyle(.standard(pointsOfInterest: .all))
                .mapControls {
                    MapCompass()
                    MapScaleView()
                    #if os(iOS)
                    MapUserLocationButton()
                    #endif
                }
                .onMapCameraChange { context in
                    visibleRegion = context.region
                }
                #if os(iOS)
                .onChange(of: selectedFeature) {
                    resolveTask?.cancel()
                    resolveTask = nil
                    if let feature = selectedFeature {
                        isResolvingFeature = true
                        resolvedItem = nil
                        selectedPlace = nil
                        resolveTask = Task {
                            let req = MKMapItemRequest(feature: feature)
                            let item = try? await req.mapItem
                            guard !Task.isCancelled else { return }
                            await MainActor.run {
                                guard !Task.isCancelled else { return }
                                resolvedItem = item
                                isResolvingFeature = false
                            }
                        }
                    } else {
                        resolvedItem = nil
                        isResolvingFeature = false
                    }
                }
                #endif
                .onAppear {
                    if visibleRegion == nil {
                        visibleRegion = fallbackRegion()
                    }
                    if !hasSeenLocationOnboarding {
                        showLocationOnboarding = true
                    } else {
                        locationManager.requestAuthorizationIfNeededOrRefresh()
                    }
                }
                .onDisappear {
                    #if os(iOS)
                    resolveTask?.cancel()
                    resolveTask = nil
                    #endif
                    locationManager.stopUpdatingLocation()
                }
                .inkSlateSheet(isPresented: $showLocationOnboarding) {
                    LocationOnboardingView {
                        hasSeenLocationOnboarding = true
                        showLocationOnboarding = false
                        locationManager.requestAuthorizationIfNeededOrRefresh()
                    }
                }

            if let place = selectedPlace, !place.isDeleted, place.managedObjectContext != nil, place.hasCoordinate {
                PlaceMapCallout(place: place) {
                    detailPlace = place
                } onDismiss: {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        selectedPlace = nil
                    }
                }
                .padding(.horizontal, DesignSystem.Spacing.lg)
                .padding(.bottom, DesignSystem.Spacing.lg)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if mappablePlaces.isEmpty && resolvedItem == nil && selectedPlace == nil && !isResolvingFeature {
                emptyOverlay
            }

            if isResolvingFeature && resolvedItem == nil {
                HStack(spacing: DesignSystem.Spacing.sm) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading place details…")
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                }
                .padding(.horizontal, DesignSystem.Spacing.lg)
                .padding(.vertical, DesignSystem.Spacing.md)
                .background(DesignSystem.Colors.surface)
                .cornerRadius(DesignSystem.CornerRadius.lg)
                .overlay(
                    RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg)
                        .stroke(DesignSystem.Colors.border, lineWidth: 0.5)
                )
                .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
                .padding(.bottom, DesignSystem.Spacing.lg)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if let item = resolvedItem {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.name ?? "Unknown Place")
                                .font(.headline)
                            if let category = item.pointOfInterestCategory?.rawValue {
                                Text(category.replacingOccurrences(of: "MKPOICategory", with: ""))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if let phone = item.phoneNumber, !phone.isEmpty {
                                Text(phone)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button {
                            withAnimation {
                                #if os(iOS)
                                selectedFeature = nil
                                #endif
                                resolvedItem = nil
                            }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.secondary)
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Dismiss place card")
                    }
                    Menu {
                        ForEach(PlaceType.allCases) { placeType in
                            let group = categories(for: placeType)
                            if !group.isEmpty {
                                Section(placeType.rawValue) {
                                    ForEach(group) { category in
                                        Button {
                                            saveAndEditPlace(item: item, category: category)
                                        } label: {
                                            Label(category.name ?? "Unnamed", systemImage: category.icon ?? placeType.icon)
                                        }
                                    }
                                }
                            }
                        }
                        Divider()
                        Button {
                            saveAndEditPlace(item: item, category: nil)
                        } label: {
                            Label("No Category", systemImage: "tray")
                        }
                    } label: {
                        Text("Add to Places")
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DesignSystem.Colors.accent)
                    .accessibilityLabel("Add \(item.name ?? "place") to Places")
                }
                .padding()
                .background(DesignSystem.Colors.surface)
                .cornerRadius(DesignSystem.CornerRadius.md)
                .shadow(radius: 5)
                .padding()
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .navigationTitle("Map")
        .inlineNavigationTitle()
        .navigationBarBackButtonHidden(true)
        .overlay(alignment: .top) {
            if locationManager.isDeniedOrRestricted && !dismissedLocationBanner {
                locationPermissionBanner
                    .padding(.horizontal, 68)
                    .padding(.top, DesignSystem.Spacing.md)
            }
        }
        .overlay(alignment: .topLeading) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(DesignSystem.Colors.textPrimary)
                    .frame(width: 44, height: 44)
                    .background(DesignSystem.Colors.surface)
                    .clipShape(Circle())
                    .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close map")
            .padding(.leading, DesignSystem.Spacing.md)
            .padding(.top, DesignSystem.Spacing.md)
        }
        .overlay(alignment: .trailing) {
            VStack(spacing: 12) {
                Button { zoom(by: 0.5) } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.primary)
                        .frame(width: 36, height: 36)
                        .background(.ultraThinMaterial)
                        .clipShape(Circle())
                        .shadow(color: .black.opacity(0.1), radius: 2, y: 1)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Zoom in")

                Button { zoom(by: 2.0) } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.primary)
                        .frame(width: 36, height: 36)
                        .background(.ultraThinMaterial)
                        .clipShape(Circle())
                        .shadow(color: .black.opacity(0.1), radius: 2, y: 1)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Zoom out")
            }
            .padding(.trailing, DesignSystem.Spacing.md)
        }
        .inkSlateSheet(item: $detailPlace) { place in
            PlaceDetailView(place: place)
        }
        .onChange(of: detailPlace) { _, newValue in
            if newValue == nil, let place = selectedPlace,
               place.isDeleted || place.managedObjectContext == nil || !place.hasCoordinate {
                selectedPlace = nil
            }
        }
        .onChange(of: mappablePlaces.map(\.objectID)) { _, validIDs in
            if let place = selectedPlace,
               place.isDeleted || place.managedObjectContext == nil || !place.hasCoordinate || !validIDs.contains(place.objectID) {
                selectedPlace = nil
            }
        }
        .inkSlateSheet(item: $editingPrefill) { prefill in
            PlaceEditorView(category: prefill.category, place: nil, type: prefill.type, prefill: prefill)
        }
    }

    private var locationPermissionBanner: some View {
        HStack(spacing: DesignSystem.Spacing.sm) {
            Image(systemName: "location.slash.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(DesignSystem.Colors.warning)

            Text("Location access is off.")
                .font(DesignSystem.Typography.caption)
                .foregroundColor(DesignSystem.Colors.textPrimary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Button("Settings") {
                openLocationSettings()
            }
            .font(DesignSystem.Typography.caption)
            .fontWeight(.semibold)
            .foregroundColor(DesignSystem.Colors.accent)
            .buttonStyle(.plain)
            .accessibilityLabel("Open Location Settings")

            Button {
                withAnimation(.easeOut(duration: 0.2)) {
                    dismissedLocationBanner = true
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(DesignSystem.Colors.textTertiary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss location notice")
        }
        .padding(.horizontal, DesignSystem.Spacing.md)
        .padding(.vertical, DesignSystem.Spacing.sm)
        .background(DesignSystem.Colors.surface.opacity(0.96))
        .cornerRadius(DesignSystem.CornerRadius.md)
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                .stroke(DesignSystem.Colors.border, lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
    }

    private func openLocationSettings() {
        #if os(iOS)
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
        #elseif os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
            NSWorkspace.shared.open(url)
        }
        #endif
    }

    private func fallbackRegion() -> MKCoordinateRegion {
        let places = mappablePlaces
        if let first = places.first {
            if places.count == 1 {
                return MKCoordinateRegion(
                    center: first.coordinate,
                    span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)
                )
            }
            var minLat = first.latitude
            var maxLat = first.latitude
            var minLon = first.longitude
            var maxLon = first.longitude
            for place in places.dropFirst() {
                minLat = min(minLat, place.latitude)
                maxLat = max(maxLat, place.latitude)
                minLon = min(minLon, place.longitude)
                maxLon = max(maxLon, place.longitude)
            }
            let center = CLLocationCoordinate2D(
                latitude: (minLat + maxLat) / 2.0,
                longitude: (minLon + maxLon) / 2.0
            )
            let latDelta = min(max((maxLat - minLat) * 1.4, 0.02), 140.0)
            let lonDelta = min(max((maxLon - minLon) * 1.4, 0.02), 260.0)
            return MKCoordinateRegion(
                center: center,
                span: MKCoordinateSpan(latitudeDelta: latDelta, longitudeDelta: lonDelta)
            )
        }

        if let userLocation = locationManager.userLocation, CLLocationCoordinate2DIsValid(userLocation) {
            return MKCoordinateRegion(
                center: userLocation,
                span: MKCoordinateSpan(latitudeDelta: 0.08, longitudeDelta: 0.08)
            )
        }

        if let home = SavedLocationManager.shared.activeLocation, CLLocationCoordinate2DIsValid(home.coordinate) {
            return MKCoordinateRegion(
                center: home.coordinate,
                span: MKCoordinateSpan(latitudeDelta: 0.1, longitudeDelta: 0.1)
            )
        }

        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194),
            span: MKCoordinateSpan(latitudeDelta: 0.2, longitudeDelta: 0.2)
        )
    }

    private func zoom(by factor: Double) {
        let region = visibleRegion ?? fallbackRegion()
        let safeCenterLat = min(max(region.center.latitude, -89.999), 89.999)
        let maxLatDelta = max(0.0005, min(180.0, 2.0 * (90.0 - abs(safeCenterLat))))
        let latDelta = min(max(region.span.latitudeDelta * factor, 0.0005), maxLatDelta)
        let lonDelta = min(max(region.span.longitudeDelta * factor, 0.0005), 360.0)
        let newRegion = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: safeCenterLat, longitude: region.center.longitude),
            span: MKCoordinateSpan(
                latitudeDelta: latDelta,
                longitudeDelta: lonDelta
            )
        )
        visibleRegion = newRegion
        withAnimation {
            cameraPosition = .region(newRegion)
        }
    }

    private func zoomIntoCluster(_ cluster: PlaceMapCluster) {
        let lats = cluster.places.map(\.latitude)
        let lons = cluster.places.map(\.longitude)
        guard let minLat = lats.min(), let maxLat = lats.max(),
              let minLon = lons.min(), let maxLon = lons.max() else {
            zoom(by: 0.4)
            return
        }
        let currentSpan = (visibleRegion ?? fallbackRegion()).span
        let spanLat = max((maxLat - minLat) * 1.5, min(currentSpan.latitudeDelta * 0.4, 0.01))
        let spanLon = max((maxLon - minLon) * 1.5, min(currentSpan.longitudeDelta * 0.4, 0.01))
        let targetRegion = MKCoordinateRegion(
            center: cluster.coordinate,
            span: MKCoordinateSpan(
                latitudeDelta: min(max(spanLat, 0.002), 140.0),
                longitudeDelta: min(max(spanLon, 0.002), 260.0)
            )
        )
        visibleRegion = targetRegion
        withAnimation(.easeInOut(duration: 0.35)) {
            cameraPosition = .region(targetRegion)
        }
    }

    private func saveAndEditPlace(item: MKMapItem, category: PlaceCategory?) {
        let inferredType: PlaceType = category.map { inferredPlaceType(for: $0) } ?? .place
        let prefill = PlaceEditorPrefill(
            name: item.name ?? "New Place",
            address: item.placemark.title ?? "",
            city: item.placemark.locality ?? "",
            latitude: item.placemark.coordinate.latitude,
            longitude: item.placemark.coordinate.longitude,
            category: category,
            type: inferredType,
            preferUncategorized: category == nil,
            phoneNumber: item.phoneNumber,
            websiteURL: item.url?.absoluteString
        )

        #if os(iOS)
        selectedFeature = nil
        #endif
        resolvedItem = nil

        DispatchQueue.main.async {
            editingPrefill = prefill
        }
    }

    private var emptyOverlay: some View {
        VStack(spacing: DesignSystem.Spacing.sm) {
            Image(systemName: "mappin.slash")
                .font(.system(size: 28))
                .foregroundColor(DesignSystem.Colors.textTertiary)

            Text("No places on the map yet")
                .font(DesignSystem.Typography.headline)
                .foregroundColor(DesignSystem.Colors.textSecondary)

            Text("Places appear here once they have a location. Add an address when creating or editing a place — existing addresses are located automatically in the background.")
                .font(DesignSystem.Typography.caption)
                .foregroundColor(DesignSystem.Colors.textTertiary)
                .multilineTextAlignment(.center)
        }
        .padding(DesignSystem.Spacing.xl)
        .background(DesignSystem.Colors.surface.opacity(0.95))
        .cornerRadius(DesignSystem.CornerRadius.lg)
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg)
                .stroke(DesignSystem.Colors.border, lineWidth: 0.5)
        )
        .padding(DesignSystem.Spacing.xl)
        .frame(maxHeight: .infinity, alignment: .center)
        .allowsHitTesting(false)
    }
}

// MARK: - Map Pin

struct PlaceMapPin: View {
    @ObservedObject var place: Place
    let isSelected: Bool

    private var pinColor: Color {
        Color(hex: place.category?.color ?? "") ?? DesignSystem.Colors.accent
    }

    private var pinIcon: String {
        place.category?.icon ?? "mappin"
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ZStack {
                Circle()
                    .fill(place.isVisited ? pinColor : pinColor.opacity(0.55))

                Image(systemName: pinIcon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
            }
            .frame(width: 32, height: 32)
            .overlay(
                Circle().stroke(.white, lineWidth: 2)
            )
            .shadow(color: .black.opacity(0.25), radius: 3, y: 2)

            if place.isFavorite {
                Image(systemName: "star.fill")
                    .font(.system(size: 9))
                    .foregroundColor(.white)
                    .padding(2.5)
                    .background(DesignSystem.Colors.warning)
                    .clipShape(Circle())
                    .offset(x: 5, y: -5)
            }
        }
        .scaleEffect(isSelected ? 1.25 : 1)
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: isSelected)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(place.name ?? "Untitled Place")
        .accessibilityHint("Shows place details callout")
    }
}

// MARK: - Cluster Pin

private struct PlaceMapClusterPin: View {
    let count: Int

    var body: some View {
        ZStack {
            Circle()
                .fill(DesignSystem.Colors.accent)
                .frame(width: 36, height: 36)
                .overlay(
                    Circle().stroke(.white, lineWidth: 2)
                )
                .shadow(color: .black.opacity(0.25), radius: 3, y: 2)

            Text(count > 99 ? "99+" : "\(count)")
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundColor(.white)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(count) places")
        .accessibilityHint("Zooms in to show individual places")
    }
}

// MARK: - Map Callout Card

struct PlaceMapCallout: View {
    @ObservedObject var place: Place
    let onDetails: () -> Void
    let onDismiss: () -> Void

    private var subtitle: String {
        var parts: [String] = []
        if let categoryName = place.category?.name, !categoryName.isEmpty {
            parts.append(categoryName)
        }
        if let city = place.city, !city.isEmpty {
            parts.append(city)
        }
        return parts.joined(separator: " · ")
    }

    private var effectiveRating: Int16 {
        place.overallRating > 0 ? place.overallRating : place.rating
    }

    var body: some View {
        HStack(spacing: DesignSystem.Spacing.md) {
            VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                HStack(spacing: DesignSystem.Spacing.xs) {
                    Text(place.name ?? "Untitled Place")
                        .font(DesignSystem.Typography.headline)
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                        .lineLimit(1)

                    if place.isFavorite {
                        Image(systemName: "star.fill")
                            .font(.system(size: 11))
                            .foregroundColor(DesignSystem.Colors.warning)
                    }
                }

                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                        .lineLimit(1)
                }

                HStack(spacing: DesignSystem.Spacing.xs) {
                    if place.isVisited {
                        Label(effectiveRating > 0 ? "\(effectiveRating)/10" : "Visited", systemImage: "checkmark.circle.fill")
                            .font(DesignSystem.Typography.caption)
                            .foregroundColor(DesignSystem.Colors.success)
                    } else {
                        Label("Wishlist", systemImage: "star")
                            .font(DesignSystem.Typography.caption)
                            .foregroundColor(DesignSystem.Colors.warning)
                    }
                }
            }

            Spacer()

            Button(action: onDetails) {
                Text("Details")
                    .font(DesignSystem.Typography.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(DesignSystem.Colors.textInverse)
                    .padding(.horizontal, DesignSystem.Spacing.md)
                    .padding(.vertical, DesignSystem.Spacing.sm)
                    .background(DesignSystem.Colors.accent)
                    .cornerRadius(DesignSystem.CornerRadius.md)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("View details for \(place.name ?? "place")")

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(DesignSystem.Colors.textTertiary)
                    .frame(width: 26, height: 26)
                    .background(DesignSystem.Colors.backgroundSecondary)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss callout")
        }
        .padding(DesignSystem.Spacing.md)
        .background(DesignSystem.Colors.surface)
        .cornerRadius(DesignSystem.CornerRadius.lg)
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg)
                .stroke(DesignSystem.Colors.border, lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
    }
}

// MARK: - Address Autocomplete

/// What the autocomplete field searches for and fills its text with.
enum PlaceSearchMode {
    /// Search street addresses; picking fills the field with the formatted address.
    case address
    /// Google-style: search businesses and points of interest by name; picking fills
    /// the field with the place's name and reports its address alongside.
    case placeName
}

/// Result of the user picking a suggestion: the place details plus coordinate.
struct ResolvedPlaceAddress {
    let name: String?
    let address: String
    let city: String?
    let coordinate: CLLocationCoordinate2D
}

/// Wraps MKLocalSearchCompleter for SwiftUI with active search cancellation and error reporting.
@MainActor
final class PlaceAddressCompleter: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published var results: [MKLocalSearchCompletion] = []
    @Published var errorMessage: String?

    private let completer = MKLocalSearchCompleter()
    private var activeSearch: MKLocalSearch?

    init(mode: PlaceSearchMode) {
        super.init()
        completer.delegate = self
        switch mode {
        case .address:
            completer.resultTypes = [.address, .pointOfInterest]
        case .placeName:
            completer.resultTypes = [.pointOfInterest, .query]
        }
    }

    func search(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        errorMessage = nil
        guard trimmed.count >= 2 else {
            completer.cancel()
            results = []
            return
        }
        completer.queryFragment = trimmed
    }

    func clear() {
        completer.cancel()
        results = []
        errorMessage = nil
    }

    func cancelResolve() {
        activeSearch?.cancel()
        activeSearch = nil
    }

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let updated = completer.results
        Task { @MainActor [weak self] in
            self?.results = updated
            self?.errorMessage = nil
        }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        let nsError = error as NSError
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.results = []
            // Ignore cancellation/empty-query errors; surface offline/network failures inline.
            if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
                return
            }
            if nsError.domain == NSURLErrorDomain,
               nsError.code == NSURLErrorNotConnectedToInternet || nsError.code == NSURLErrorNetworkConnectionLost {
                self.errorMessage = "Address suggestions unavailable offline. You can enter it manually."
            } else if let mkError = error as? MKError, mkError.code == .serverFailure || mkError.code == .loadingThrottled {
                self.errorMessage = "Address suggestions temporarily unavailable. Enter manually or try again."
            } else {
                placesMapLog.debug("Address completer error: \(error.localizedDescription)")
            }
        }
    }

    /// Resolves a suggestion to a concrete coordinate + formatted address via MKLocalSearch.
    func resolve(_ completion: MKLocalSearchCompletion) async -> ResolvedPlaceAddress? {
        activeSearch?.cancel()
        let request = MKLocalSearch.Request(completion: completion)
        let search = MKLocalSearch(request: request)
        activeSearch = search
        defer {
            if activeSearch === search {
                activeSearch = nil
            }
        }

        do {
            let response = try await search.start()
            guard !Task.isCancelled else { return nil }
            guard let item = response.mapItems.first else {
                errorMessage = "Couldn't locate that address. You can enter it manually."
                return nil
            }
            let placemark = item.placemark

            var addressParts: [String] = []
            if let street = [placemark.subThoroughfare, placemark.thoroughfare]
                .compactMap({ $0 })
                .joined(separator: " ")
                .nilIfEmpty {
                addressParts.append(street)
            }
            if let locality = placemark.locality { addressParts.append(locality) }
            if let state = placemark.administrativeArea { addressParts.append(state) }
            if let postal = placemark.postalCode { addressParts.append(postal) }
            let formatted = addressParts.isEmpty
                ? [completion.title, completion.subtitle].filter { !$0.isEmpty }.joined(separator: ", ")
                : addressParts.joined(separator: ", ")

            errorMessage = nil
            return ResolvedPlaceAddress(
                name: item.name,
                address: formatted,
                city: placemark.locality,
                coordinate: placemark.coordinate
            )
        } catch is CancellationError {
            return nil
        } catch {
            if Task.isCancelled { return nil }
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
                return nil
            }
            placesMapLog.error("Address resolve failed: \(error.localizedDescription)")
            errorMessage = "Couldn't resolve that address offline. You can type it manually."
            return nil
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// Text field with Apple Maps suggestions. Picking a suggestion fills the field
/// (address or place name depending on mode) and reports the full resolved place;
/// typing manually reports plain edits so the caller can invalidate stale coordinates.
struct AddressAutocompleteField: View {
    let title: String
    let placeholder: String
    @Binding var text: String
    var mode: PlaceSearchMode = .address
    var autoFocus: Bool = false
    /// Called when the user picks a suggestion (coordinates captured).
    let onResolved: (ResolvedPlaceAddress) -> Void
    /// Called when the user edits the text manually.
    let onManualEdit: () -> Void

    @StateObject private var completer: PlaceAddressCompleter
    @FocusState private var isFocused: Bool
    @State private var suppressSearchForNextChange = false
    @State private var isResolving = false
    @State private var resolveTask: Task<Void, Never>?
    @State private var focusBlurTask: Task<Void, Never>?

    init(
        title: String,
        placeholder: String,
        text: Binding<String>,
        mode: PlaceSearchMode = .address,
        autoFocus: Bool = false,
        onResolved: @escaping (ResolvedPlaceAddress) -> Void,
        onManualEdit: @escaping () -> Void
    ) {
        self.title = title
        self.placeholder = placeholder
        self._text = text
        self.mode = mode
        self.autoFocus = autoFocus
        self.onResolved = onResolved
        self.onManualEdit = onManualEdit
        self._completer = StateObject(wrappedValue: PlaceAddressCompleter(mode: mode))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
            Text(title)
                .font(DesignSystem.Typography.caption)
                .foregroundColor(DesignSystem.Colors.textSecondary)

            HStack(spacing: DesignSystem.Spacing.sm) {
                TextField(placeholder, text: $text)
                    .font(DesignSystem.Typography.body)
                    .focused($isFocused)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()

                if isResolving {
                    ProgressView()
                        .scaleEffect(0.7)
                }
            }
            .padding(DesignSystem.Spacing.sm)
            .background(DesignSystem.Colors.backgroundSecondary)
            .cornerRadius(DesignSystem.CornerRadius.sm)

            if let errorMessage = completer.errorMessage, !errorMessage.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 11))
                    Text(errorMessage)
                        .font(DesignSystem.Typography.caption)
                }
                .foregroundColor(DesignSystem.Colors.warning)
                .padding(.top, 2)
            }

            if !completer.results.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(completer.results.prefix(4).enumerated()), id: \.offset) { index, result in
                        Button {
                            pick(result)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(result.title)
                                    .font(DesignSystem.Typography.caption)
                                    .fontWeight(.medium)
                                    .foregroundColor(DesignSystem.Colors.textPrimary)
                                    .lineLimit(1)

                                if !result.subtitle.isEmpty {
                                    Text(result.subtitle)
                                        .font(DesignSystem.Typography.caption)
                                        .foregroundColor(DesignSystem.Colors.textTertiary)
                                        .lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, DesignSystem.Spacing.sm)
                            .padding(.vertical, DesignSystem.Spacing.xs)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if index < min(completer.results.count, 4) - 1 {
                            Divider()
                        }
                    }
                }
                .padding(.vertical, DesignSystem.Spacing.xs)
                .background(DesignSystem.Colors.surface)
                .cornerRadius(DesignSystem.CornerRadius.sm)
                .overlay(
                    RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.sm)
                        .stroke(DesignSystem.Colors.border, lineWidth: 0.5)
                )
            }
        }
        .onChange(of: text) { _, newValue in
            if suppressSearchForNextChange {
                suppressSearchForNextChange = false
                return
            }
            guard isFocused else { return }
            resolveTask?.cancel()
            resolveTask = nil
            completer.cancelResolve()
            isResolving = false
            onManualEdit()
            completer.search(newValue)
        }
        .onChange(of: isFocused) { _, focused in
            focusBlurTask?.cancel()
            focusBlurTask = nil
            if !focused {
                // Delay briefly so macOS mouse clicks on a dropdown suggestion fire before results clear.
                focusBlurTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 220_000_000)
                    guard !Task.isCancelled, !isFocused, !isResolving else { return }
                    completer.clear()
                }
            }
        }
        .onAppear {
            if autoFocus {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    isFocused = true
                }
            }
        }
        .onDisappear {
            focusBlurTask?.cancel()
            focusBlurTask = nil
            resolveTask?.cancel()
            resolveTask = nil
            completer.cancelResolve()
            completer.clear()
        }
    }

    private func pick(_ result: MKLocalSearchCompletion) {
        lightHaptic()
        focusBlurTask?.cancel()
        focusBlurTask = nil
        resolveTask?.cancel()
        completer.cancelResolve()
        isResolving = true
        completer.clear()

        resolveTask = Task { @MainActor in
            defer {
                isResolving = false
                resolveTask = nil
            }
            if let resolved = await completer.resolve(result) {
                guard !Task.isCancelled else { return }
                let newValue: String
                switch mode {
                case .address:
                    newValue = resolved.address
                case .placeName:
                    newValue = resolved.name ?? result.title
                }
                if newValue != text {
                    suppressSearchForNextChange = true
                    text = newValue
                }
                onResolved(resolved)
            }
            isFocused = false
        }
    }
}

// MARK: - Coordinate Backfill for Existing Places

/// One-at-a-time CLGeocoder backfill for places saved before coordinates were captured,
/// plus targeted single-place geocoding immediately after manual address edits.
enum PlaceGeocodingBackfill {
    private static let failCountsKey = "places.geocode.failCounts"
    private static let maxFailuresPerPlace = 3
    private static let maxPlacesPerRun = 25
    private static let delayBetweenRequests: UInt64 = 1_500_000_000  // 1.5s

    @MainActor private static var isRunning = false

    @MainActor
    static func run(container: NSPersistentContainer) {
        guard !isRunning else { return }
        isRunning = true

        Task.detached(priority: .utility) {
            await backfill(container: container)
            await MainActor.run { isRunning = false }
        }
    }

    /// Geocodes a single manually edited place immediately on a background context so it appears on the map.
    static func geocodePlace(objectID: NSManagedObjectID, container: NSPersistentContainer) {
        Task.detached(priority: .userInitiated) {
            let context = container.newBackgroundContext()
            context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy

            let payload: (query: String, keyPrefix: String)? = await context.perform {
                guard let place = try? context.existingObject(with: objectID) as? Place,
                      !place.isDeleted,
                      place.latitude == 0 && place.longitude == 0 else {
                    return nil
                }
                let parts = [place.address, place.city, place.state, place.country]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                guard !parts.isEmpty else { return nil }
                let placeID = place.id?.uuidString ?? place.objectID.uriRepresentation().absoluteString
                return (parts.joined(separator: ", "), "\(placeID)|")
            }

            guard let payload else { return }
            let geocoder = CLGeocoder()
            do {
                let placemarks = try await geocoder.geocodeAddressString(payload.query)
                guard let location = placemarks.first?.location else { return }

                await context.perform {
                    guard let place = try? context.existingObject(with: objectID) as? Place,
                          !place.isDeleted,
                          place.latitude == 0 && place.longitude == 0 else {
                        return
                    }
                    place.latitude = location.coordinate.latitude
                    place.longitude = location.coordinate.longitude
                    place.modifiedDate = Date()
                    try? context.save()
                }

                var failCounts = UserDefaults.standard.dictionary(forKey: failCountsKey) as? [String: Int] ?? [:]
                let staleKeys = failCounts.keys.filter { $0.hasPrefix(payload.keyPrefix) }
                if !staleKeys.isEmpty {
                    for key in staleKeys {
                        failCounts.removeValue(forKey: key)
                    }
                    UserDefaults.standard.set(failCounts, forKey: failCountsKey)
                }
            } catch {
                placesMapLog.info("Targeted geocode failed: \(error.localizedDescription)")
            }
        }
    }

    private static func backfill(container: NSPersistentContainer) async {
        let context = container.newBackgroundContext()
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy

        struct Candidate {
            let objectID: NSManagedObjectID
            let key: String
            let query: String
        }

        var failCounts = UserDefaults.standard.dictionary(forKey: failCountsKey) as? [String: Int] ?? [:]

        let (candidates, validPlaceIDs): ([Candidate], Set<String>) = await context.perform {
            // Collect existing place IDs so deleted places are pruned from failCounts.
            let idRequest = NSFetchRequest<Place>(entityName: "Place")
            idRequest.propertiesToFetch = ["id"]
            let allExisting = (try? context.fetch(idRequest)) ?? []
            let existingIDs = Set(allExisting.map {
                $0.id?.uuidString ?? $0.objectID.uriRepresentation().absoluteString
            })

            let request = NSFetchRequest<Place>(entityName: "Place")
            request.predicate = NSPredicate(format: "latitude == 0 AND longitude == 0 AND address != nil AND address != ''")
            request.fetchLimit = 200
            let places = (try? context.fetch(request)) ?? []

            let resolvedCandidates: [Candidate] = places.compactMap { place in
                let parts = [place.address, place.city, place.state, place.country]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                guard !parts.isEmpty else { return nil }
                let query = parts.joined(separator: ", ")
                let placeID = place.id?.uuidString ?? place.objectID.uriRepresentation().absoluteString
                let normalizedAddress = query.lowercased()
                let key = "\(placeID)|\(normalizedAddress)"
                guard (failCounts[key] ?? 0) < maxFailuresPerPlace else { return nil }
                return Candidate(objectID: place.objectID, key: key, query: query)
            }
            return (resolvedCandidates, existingIDs)
        }

        // Prune stale failCounts entries whose Place UUID no longer exists.
        let prunedFailCounts = failCounts.filter { key, _ in
            guard let placeIDPrefix = key.split(separator: "|", maxSplits: 1).first else { return false }
            return validPlaceIDs.contains(String(placeIDPrefix))
        }
        if prunedFailCounts.count != failCounts.count {
            failCounts = prunedFailCounts
            UserDefaults.standard.set(failCounts, forKey: failCountsKey)
        }

        guard !candidates.isEmpty else { return }
        placesMapLog.info("Geocode backfill: \(candidates.count) place(s) missing coordinates")

        let geocoder = CLGeocoder()

        for candidate in candidates.prefix(maxPlacesPerRun) {
            do {
                let placemarks = try await geocoder.geocodeAddressString(candidate.query)
                if let location = placemarks.first?.location {
                    await context.perform {
                        guard let place = try? context.existingObject(with: candidate.objectID) as? Place,
                              !place.isDeleted else { return }
                        // Don't clobber a coordinate that synced in from another device meanwhile.
                        guard place.latitude == 0 && place.longitude == 0 else { return }
                        place.latitude = location.coordinate.latitude
                        place.longitude = location.coordinate.longitude
                        place.modifiedDate = Date()
                        try? context.save()
                    }
                    failCounts.removeValue(forKey: candidate.key)
                } else {
                    failCounts[candidate.key, default: 0] += 1
                }
            } catch {
                let clError = error as? CLError
                if clError?.code == .network || clError?.code == .denied {
                    // Offline or throttled — stop and retry on a future launch without penalizing places.
                    placesMapLog.info("Geocode backfill paused: \(error.localizedDescription)")
                    break
                }
                failCounts[candidate.key, default: 0] += 1
            }

            // Always throttle between every geocode request (including empty placemark results).
            try? await Task.sleep(nanoseconds: delayBetweenRequests)
        }

        UserDefaults.standard.set(failCounts, forKey: failCountsKey)
    }
}

// MARK: - Location Manager

class LocationManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = LocationManager()

    private let manager: CLLocationManager

    @Published var userLocation: CLLocationCoordinate2D?
    @Published var authorizationStatus: CLAuthorizationStatus
    @Published var isAuthorized: Bool

    var isDeniedOrRestricted: Bool {
        authorizationStatus == .denied || authorizationStatus == .restricted
    }

    override init() {
        let locationManager = CLLocationManager()
        let initialStatus = locationManager.authorizationStatus
        self.manager = locationManager
        self.authorizationStatus = initialStatus
        self.isAuthorized = Self.isStatusAuthorized(initialStatus)
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = 100
    }

    private static func isStatusAuthorized(_ status: CLAuthorizationStatus) -> Bool {
        #if os(macOS)
        return status == .authorized || status == .authorizedAlways
        #else
        return status == .authorizedWhenInUse || status == .authorizedAlways
        #endif
    }

    func requestAuthorization() {
        requestAuthorizationIfNeededOrRefresh()
    }

    func requestAuthorizationIfNeededOrRefresh() {
        let status = manager.authorizationStatus
        DispatchQueue.main.async {
            self.authorizationStatus = status
            self.isAuthorized = Self.isStatusAuthorized(status)
        }

        switch status {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            manager.stopUpdatingLocation()
        default:
            if Self.isStatusAuthorized(status) {
                requestOneShotLocation()
            }
        }
    }

    func requestOneShotLocation() {
        guard Self.isStatusAuthorized(manager.authorizationStatus) else { return }
        manager.requestLocation()
    }

    func stopUpdatingLocation() {
        manager.stopUpdatingLocation()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        if let location = locations.last {
            DispatchQueue.main.async {
                self.userLocation = location.coordinate
            }
            manager.stopUpdatingLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        manager.stopUpdatingLocation()
        placesMapLog.info("Location update failed: \(error.localizedDescription)")
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        let authorized = Self.isStatusAuthorized(status)
        DispatchQueue.main.async {
            self.authorizationStatus = status
            self.isAuthorized = authorized
        }
        if authorized {
            requestOneShotLocation()
        } else {
            manager.stopUpdatingLocation()
        }
    }
}

// MARK: - Location Onboarding View

struct LocationOnboardingView: View {
    var onContinue: () -> Void

    var body: some View {
        VStack(spacing: DesignSystem.Spacing.xxl) {
            Spacer(minLength: 0)

            ZStack {
                Circle()
                    .fill(DesignSystem.Colors.accent.opacity(0.10))
                    .frame(width: 132, height: 132)
                Circle()
                    .stroke(DesignSystem.Colors.accent.opacity(0.18), lineWidth: 0.5)
                    .frame(width: 132, height: 132)
                Image(systemName: "location.fill")
                    .font(.system(size: 48, weight: .light))
                    .foregroundColor(DesignSystem.Colors.accent)
                    .accessibilityHidden(true)
            }

            VStack(spacing: DesignSystem.Spacing.lg) {
                Text("Explore Nearby")
                    .font(.system(size: 26, weight: .semibold, design: .rounded))
                    .foregroundColor(DesignSystem.Colors.textPrimary)
                    .multilineTextAlignment(.center)

                Text("InkSlate uses your location to show you on the map, helping you find and save nearby restaurants, parks, and activities directly to your lists.")
                    .font(DesignSystem.Typography.body)
                    .foregroundColor(DesignSystem.Colors.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, DesignSystem.Spacing.md)
            }

            Spacer(minLength: 0)

            VStack(spacing: DesignSystem.Spacing.lg) {
                Button {
                    onContinue()
                } label: {
                    Text("Continue")
                        .font(DesignSystem.Typography.button)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, DesignSystem.Spacing.lg)
                }
                .minimalistButton(variant: .primary, size: .large)
                .accessibilityLabel("Continue to allow location access")
            }
        }
        .padding(DesignSystem.Spacing.xxl)
        .background(DesignSystem.Colors.background.ignoresSafeArea())
        #if os(macOS)
        .frame(width: 400, height: 500)
        #endif
    }
}
