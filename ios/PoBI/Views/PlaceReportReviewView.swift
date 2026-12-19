import SwiftUI

/// Open reports that a place closed or became a different place (D23). Reviewers only;
/// the server checks that too. Confirming closes the old place and adds the new one.
struct PlaceReportReviewView: View {
    @EnvironmentObject private var store: GameStore
    @State private var items: [ServerClient.PlaceReportItem] = []
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        List {
            if let error {
                Text(error).foregroundStyle(.red)
            }
            ForEach(items) { item in
                NavigationLink {
                    PlaceReportDetailView(item: item) { decided in
                        // Confirming settles every open report for that place.
                        items.removeAll { $0.id == decided.id || (decided.confirmed && $0.place_id == item.place_id) }
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(store.place(id: item.place_id)?.name ?? item.place_id).font(.headline)
                        Text(PlaceReportDetailView.summary(item)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .overlay {
            if loading {
                ProgressView()
            } else if items.isEmpty && error == nil {
                ContentUnavailableView("Nothing to review", systemImage: "storefront",
                                       description: Text("Reports of closed or replaced places show up here."))
            }
        }
        .navigationTitle("Place changes")
        .refreshable { await load() }
        .task { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            items = try await ServerClient.shared.placeReportQueue()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct PlaceReportDetailView: View {
    @EnvironmentObject private var store: GameStore
    @Environment(\.dismiss) private var dismiss
    let item: ServerClient.PlaceReportItem
    let onDecided: ((id: UUID, confirmed: Bool)) -> Void

    @State private var image: UIImage?
    @State private var note = ""
    @State private var working = false
    @State private var error: String?

    static func summary(_ item: ServerClient.PlaceReportItem) -> String {
        let what = item.kind == "closed"
            ? "Closed"
            : "Now \(item.new_name ?? "a different place")\(item.new_category.map { " (\($0))" } ?? "")"
        return item.reports > 1 ? "\(what). \(item.reports) open reports." : what
    }

    var body: some View {
        let place = store.place(id: item.place_id)
        Form {
            Section("Place") {
                Text(place?.name ?? item.place_id)
                if let place {
                    Text([place.address, place.town].filter { !$0.isEmpty }.joined(separator: ", ")).foregroundStyle(.secondary)
                }
            }
            Section("Reported") {
                Text(Self.summary(item))
            }
            Section("Storefront photo") {
                if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                } else if item.photo_path == nil {
                    Text("Not uploaded.").foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }
            Section {
                TextField("Note (optional)", text: $note, axis: .vertical)
                Button(item.kind == "closed" ? "Confirm: it's closed" : "Confirm: replace the place") { decide(true) }
                    .disabled(working)
                Button("Reject the report", role: .destructive) { decide(false) }
                    .disabled(working)
                if let error { Text(error).foregroundStyle(.red) }
            } footer: {
                Text("Confirming takes the old place off the map and its owner loses it. The photo is deleted 30 days after your decision.")
            }
        }
        .navigationTitle("Place change")
        .task {
            guard let path = item.photo_path,
                  let data = try? await ServerClient.shared.placePhoto(at: path) else { return }
            image = UIImage(data: data)
        }
    }

    private func decide(_ approve: Bool) {
        working = true
        error = nil
        Task {
            do {
                let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
                try await ServerClient.shared.reviewPlaceReport(item.id, approve: approve, note: trimmed.isEmpty ? nil : trimmed)
                if approve { await store.refreshPlaceChanges(force: true) }
                onDecided((id: item.id, confirmed: approve))
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
            working = false
        }
    }
}
