import SwiftUI

struct PlaceDetailView: View {
    @EnvironmentObject private var store: GameStore
    @EnvironmentObject private var location: LocationManager
    let place: Place

    @State private var showRate = false
    @State private var message: String?
    @State private var locating = false
    @State private var reporting = false

    var body: some View {
        let rating = store.rating(for: place)
        let status = store.checkInStatus(for: place, from: location.location)

        List {
            Section {
                LabeledContent("Category", value: place.category)
                if !place.address.isEmpty {
                    LabeledContent("Address", value: place.address)
                }
                LabeledContent("Town", value: place.town)
                if let owner = store.placeOwners[place.id] {
                    LabeledContent("Held by") {
                        HStack(spacing: 6) {
                            Circle().fill(owner.color).frame(width: 10, height: 10)
                            Text(owner.name)
                        }
                    }
                }
                if let distance = location.distanceText(to: place) {
                    LabeledContent("Distance", value: distance)
                }
                if LocationManager.testingAllowed {
                    Button {
                        location.setTestLocation(at: place)
                    } label: {
                        Label(
                            location.testLocation?.name == place.name ? "Test: pretending you're here" : "Test: pretend I'm here",
                            systemImage: "location.viewfinder"
                        )
                    }
                    .tint(.orange)
                }
                NavigationLink {
                    DirectionsView(place: place)
                } label: {
                    Label("Directions", systemImage: "arrow.triangle.turn.up.right.diamond")
                }
            }

            AllergyReminder()

            Section("Your visit") {
                if let rating {
                    HStack {
                        VerdictBadge(verdict: rating.verdict, stars: rating.stars)
                        Spacer()
                        Text(rating.date, format: .dateTime.month().day().year())
                            .foregroundStyle(.secondary)
                    }
                    if rating.delivery == true {
                        Label("Delivery order: shows in ratings, doesn't count toward territory", systemImage: "bag")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if let pending = rating.pendingText() {
                        Label(pending, systemImage: "hourglass")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    if let photo = store.dishPhoto(for: rating) {
                        Image(uiImage: photo)
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 220)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                } else {
                    Text("Not rated yet").foregroundStyle(.secondary)
                }
                LabeledContent("Your check-ins", value: "\(store.checkIns(for: place).count)")
            }

            PlaceRatingsSection(place: place)

            if store.isClosed(place) {
                Section {
                    Label("This place has closed. Your rating stays in History, but it can't be checked into or owned.", systemImage: "xmark.octagon")
                        .foregroundStyle(.secondary)
                }
            } else {
            Section {
                if rating == nil {
                    Button {
                        showRate = true
                    } label: {
                        Label(store.draft(for: place) == nil ? "Rate it" : "Finish your rating", systemImage: "fork.knife")
                    }
                }
                Button {
                    locating = true
                    Task {
                        // A new fix taken now, so a position from the last place you visited can't count.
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
                    if locating {
                        Label("Checking your location…", systemImage: "location.circle")
                    } else {
                        Label("Check in", systemImage: "mappin.and.ellipse")
                    }
                }
                .disabled(status != .allowed || locating)
            } footer: {
                if let hint = status.hint {
                    Text(hint)
                }
            }

            Section {
                Button {
                    reporting = true
                } label: {
                    Label("Report a change", systemImage: "exclamationmark.bubble")
                }
            } footer: {
                Text("Closed, or a different business here now? Report it while you're at the place.")
            }
            }
        }
        .navigationTitle(place.name)
        .sheet(isPresented: $reporting) {
            ReportChangeView(place: place)
        }
        .sheet(isPresented: $showRate) {
            RateView(place: place)
        }
        .alert(message ?? "", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("OK", role: .cancel) {}
        }
    }
}
