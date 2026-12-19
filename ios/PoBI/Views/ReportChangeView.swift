import CoreLocation
import SwiftUI

/// Report that a place closed, or that a different business is there now (D23). You have to be
/// at the place and take a storefront photo in the app. The change shows on everyone's map once
/// a reviewer, or a second player reporting the same thing, confirms it.
struct ReportChangeView: View {
    @EnvironmentObject private var store: GameStore
    @EnvironmentObject private var location: LocationManager
    @Environment(\.dismiss) private var dismiss
    let place: Place

    enum Kind: String, CaseIterable, Identifiable {
        case closed, replaced
        var id: String { rawValue }
        var label: String { self == .closed ? "Closed" : "Now a different place" }
    }

    @State private var kind: Kind = .replaced
    @State private var newName = ""
    @State private var newCategory = Self.categories[0]
    @State private var photo: UIImage?
    @State private var shooting = false
    @State private var sending = false
    @State private var message: String?
    @State private var sent = false

    static let categories = [
        "Restaurant", "Pizza restaurant", "Fast food restaurant", "Cafe", "Coffee shop", "Bakery", "Deli",
        "Bar", "Ice cream shop", "Mexican restaurant", "Chinese restaurant", "Italian restaurant",
        "Japanese restaurant", "Indian restaurant", "Diner", "Food truck", "Convenience store",
    ]

    private var trimmedName: String { newName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var presence: CheckInStatus { store.presence(at: place, from: location.location) }
    private var ready: Bool {
        photo != nil && !sending && (kind == .closed || trimmedName.count >= 2)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("What changed", selection: $kind) {
                        ForEach(Kind.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text(place.name)
                }

                if kind == .replaced {
                    Section("What's there now") {
                        TextField("Business name", text: $newName)
                            .textInputAutocapitalization(.words)
                        Picker("Type", selection: $newCategory) {
                            ForEach(Self.categories, id: \.self) { Text($0).tag($0) }
                        }
                    }
                }

                Section {
                    if let photo {
                        Image(uiImage: photo).resizable().scaledToFit().frame(maxHeight: 220)
                    }
                    Button {
                        shooting = true
                    } label: {
                        Label(photo == nil ? "Take storefront photo" : "Retake photo", systemImage: "camera")
                    }
                    .disabled(!CameraPicker.isAvailable || presence != .allowed)
                } header: {
                    Text("Storefront photo")
                } footer: {
                    if let hint = presence.hint {
                        Text(hint)
                    } else {
                        Text("Show the sign or the empty storefront. Only reviewers see it, and it's deleted 30 days after the report is decided.")
                    }
                }

                Section {
                    Button {
                        send()
                    } label: {
                        if sending {
                            HStack { ProgressView(); Text("Checking your location…") }
                        } else {
                            Text("Send report")
                        }
                    }
                    .disabled(!ready)
                } footer: {
                    Text("The map changes once a reviewer or a second player confirms it. The old place's ratings stay in History, and the new place starts unclaimed.")
                }
            }
            .navigationTitle("Report a change")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .fullScreenCover(isPresented: $shooting) {
                CameraPicker { image in photo = image }
                    .ignoresSafeArea()
            }
            .alert(message ?? "", isPresented: Binding(
                get: { message != nil },
                set: { if !$0 { message = nil; if sent { dismiss() } } }
            )) {
                Button("OK", role: .cancel) {}
            }
        }
    }

    private func send() {
        guard let photo else { return }
        sending = true
        Task {
            let here = await location.freshLocation()
            do {
                try await store.reportChange(
                    at: place,
                    newName: kind == .replaced ? trimmedName : nil,
                    newCategory: kind == .replaced ? newCategory : nil,
                    photo: photo, from: here
                )
                sent = true
                message = store.isClosed(place)
                    ? "Thanks! Another player reported this too, so the map is updated."
                    : "Thanks! The map changes once a reviewer or another player confirms it."
            } catch {
                message = error.localizedDescription
            }
            sending = false
        }
    }
}
