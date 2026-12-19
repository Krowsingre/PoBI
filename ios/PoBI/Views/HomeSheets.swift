import CoreLocation
import SwiftUI

/// Check In: the places within reach, nearest first. Ones you can't check into right now
/// are greyed out with the reason (D10: daily where you've rated, weekly in your team's areas).
struct CheckInSheet: View {
    @EnvironmentObject private var store: GameStore
    @EnvironmentObject private var location: LocationManager
    @Environment(\.dismiss) private var dismiss
    let places: [Place]
    @State private var message: String?
    @State private var locating = false

    var body: some View {
        NavigationStack {
            List {
                if places.isEmpty {
                    ContentUnavailableView(
                        "No places within \(GameStore.checkInReachText)",
                        systemImage: "mappin.slash",
                        description: Text("Check in when you're at a place. In a strip mall or food court, every place within reach shows here.")
                    )
                }
                ForEach(places) { place in
                    let status = store.checkInStatus(for: place, from: location.location)
                    Button {
                        locating = true
                        Task {
                            // Confirm you're still here with a new fix, not the one the list was built from.
                            let here = await location.freshLocation()
                            locating = false
                            do {
                                try store.checkIn(at: place, from: here)
                                message = "Checked in at \(place.name)."
                            } catch {
                                message = error.localizedDescription
                            }
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(place.name).font(.headline)
                                Spacer()
                                if let distance = location.distanceText(to: place) {
                                    Text(distance).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Text(place.category).font(.subheadline).foregroundStyle(.secondary)
                            if let hint = status.hint {
                                Text(hint).font(.caption).foregroundStyle(.secondary)
                            } else if store.rating(for: place) == nil {
                                Text("Weekly check-in: your team owns this area.").font(.caption).foregroundStyle(.teal)
                            }
                        }
                        .opacity(status == .allowed ? 1 : 0.45)
                    }
                    .disabled(status != .allowed || locating)
                }
            }
            .overlay {
                if locating { ProgressView("Checking your location…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)) }
            }
            .navigationTitle("Check In")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .alert(message ?? "", isPresented: Binding(
                get: { message != nil },
                set: { if !$0 { message = nil } }
            )) {
                Button("OK", role: .cancel) {}
            }
        }
    }
}

/// Rate a Meal: pick the place. Photos you've already taken come first, then places within
/// reach, then nearby places you haven't rated, or search all of New Jersey.
struct RateMealSheet: View {
    @EnvironmentObject private var store: GameStore
    @EnvironmentObject private var location: LocationManager
    @Environment(\.dismiss) private var dismiss
    @Binding var picked: Place?
    @State private var query = ""
    @State private var shown: [Place] = []

    private var center: CLLocationCoordinate2D {
        location.location?.coordinate ?? GameStore.defaultCenter
    }

    private var drafted: [Place] {
        store.drafts.keys.sorted().compactMap { id in
            store.place(id: id).flatMap { store.draft(for: $0) != nil && store.rating(for: $0) == nil ? $0 : nil }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if query.isEmpty && !drafted.isEmpty {
                    Section("Finish a rating") {
                        ForEach(drafted) { row($0) }
                    }
                }
                Section(query.isEmpty ? "Nearby places you haven't rated" : "Matches") {
                    ForEach(shown) { row($0) }
                }
            }
            .searchable(text: $query, prompt: "Name, food, town or street")
            .navigationTitle("Rate a Meal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task(id: query) {
                if !query.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
                guard !Task.isCancelled else { return }
                shown = store.catalog.search(query, near: center, limit: 60).filter { store.rating(for: $0) == nil }
            }
        }
    }

    private func row(_ place: Place) -> some View {
        Button {
            picked = place
            dismiss()
        } label: {
            PlaceRow(place: place)
        }
        .foregroundStyle(.primary)
    }
}

/// Near Me: every place around you, nearest first.
struct NearMeView: View {
    @EnvironmentObject private var store: GameStore
    @EnvironmentObject private var location: LocationManager

    var body: some View {
        let center = location.location?.coordinate ?? GameStore.defaultCenter
        let places = store.catalog.nearest(to: center, limit: 100)
        List(places) { place in
            NavigationLink(value: place) { PlaceRow(place: place) }
        }
        .navigationTitle("Near Me")
        .overlay {
            if location.location == nil {
                ContentUnavailableView("Location is off", systemImage: "location.slash",
                                       description: Text("Turn on location to see the places around you."))
            }
        }
    }
}

/// Most Plated: nearby places with the biggest share of Plate It ratings.
struct MostPlatedView: View {
    @EnvironmentObject private var store: GameStore
    @EnvironmentObject private var location: LocationManager
    @State private var rows: [ServerClient.PlatedPlace]?
    @State private var failed = false

    var body: some View {
        List {
            if let rows {
                ForEach(rows, id: \.place_id) { row in
                    if let place = store.place(id: row.place_id) {
                        NavigationLink(value: place) {
                            VStack(alignment: .leading, spacing: 2) {
                                PlaceRow(place: place)
                                let share = Int((Double(row.plate) / Double(max(row.total, 1)) * 100).rounded())
                                Text("\(share)% Plated · \(row.total) \(row.total == 1 ? "rating" : "ratings")")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.green)
                            }
                        }
                    }
                }
            }
        }
        .overlay {
            if rows == nil && !failed {
                ProgressView()
            } else if failed {
                ContentUnavailableView("Couldn't load", systemImage: "wifi.slash",
                                       description: Text("Check your connection and pull to refresh."))
            } else if rows?.isEmpty == true {
                ContentUnavailableView("No ratings nearby yet", systemImage: "hand.thumbsup",
                                       description: Text("Places show here once players near you Plate them."))
            }
        }
        .navigationTitle("Most Plated")
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        let center = location.location?.coordinate ?? GameStore.defaultCenter
        do {
            rows = try await ServerClient.shared.mostPlated(latitude: center.latitude, longitude: center.longitude)
            failed = false
        } catch {
            failed = rows == nil
        }
    }
}

/// Cuisines: the kinds of places around you, then the places of the kind you pick.
struct CuisinesView: View {
    @EnvironmentObject private var store: GameStore
    @EnvironmentObject private var location: LocationManager

    private var nearby: [Place] {
        store.catalog.nearest(to: location.location?.coordinate ?? GameStore.defaultCenter, limit: 600)
    }

    private struct CuisineGroup: Identifiable {
        let category: String
        let places: [Place]
        var id: String { category }
    }

    var body: some View {
        let groups = Dictionary(grouping: nearby, by: { $0.category })
            .map { CuisineGroup(category: $0.key, places: $0.value) }
            .filter { !$0.category.isEmpty }
            .sorted { $0.places.count != $1.places.count ? $0.places.count > $1.places.count : $0.category < $1.category }
        List(groups) { group in
            NavigationLink {
                List(group.places) { place in
                    NavigationLink(value: place) { PlaceRow(place: place) }
                }
                .navigationTitle(group.category)
            } label: {
                LabeledContent(group.category, value: "\(group.places.count)")
            }
        }
        .navigationTitle("Cuisines")
    }
}
