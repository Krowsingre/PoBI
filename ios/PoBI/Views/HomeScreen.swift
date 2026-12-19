import CoreLocation
import SwiftUI

/// The first tab: quick actions, unfinished ratings, the month's standings, and what to do nearby.
struct HomeScreen: View {
    @EnvironmentObject private var store: GameStore
    @EnvironmentObject private var location: LocationManager
    @EnvironmentObject private var router: AppRouter

    @State private var path = NavigationPath()
    @State private var query = ""
    @State private var results: [Place] = []
    @State private var friendsPlated: [ServerClient.FriendsPlated] = []
    @State private var mostPlated: [ServerClient.PlatedPlace] = []
    /// Where the home lists were last worked out from. They refresh after you move about 200 m.
    @State private var listedFrom: CLLocation?
    @State private var difference: [HomeLogic.Item] = []

    // Check In and Rate a Meal
    @State private var checkInChoices: CheckInChoices?
    @State private var choosingMeal = false
    @State private var locating = false
    @State private var mealPicked: Place?
    @State private var ratePlace: Place?
    @State private var message: String?

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    if query.trimmingCharacters(in: .whitespaces).isEmpty {
                        tiles
                        FinishRatingCard(ratePlace: $ratePlace)
                        HStack(alignment: .top, spacing: 12) {
                            TeamMonthCard()
                            YourMonthCard()
                        }
                        differenceCard
                        eatNextCard
                    } else {
                        searchResults
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .background(Color(.systemGroupedBackground))
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Place.self) { PlaceDetailView(place: $0) }
            .navigationDestination(for: HomeRoute.self) { route in
                switch route {
                case .nearMe: NearMeView()
                case .mostPlated: MostPlatedView()
                case .cuisines: CuisinesView()
                }
            }
            .refreshable {
                await store.refreshOwners(force: true)
                await loadServerLists(force: true)
            }
            .task {
                await store.refreshOwners()
                await loadServerLists(force: false)
            }
            .task(id: query) {
                if !query.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
                guard !Task.isCancelled else { return }
                results = store.catalog.search(query, near: here.coordinate, limit: 60)
            }
            .onChange(of: location.location) { _, new in
                guard let new else { return }
                if let listedFrom, new.distance(from: listedFrom) < 200 { return }
                recompute()
                Task { await loadServerLists(force: true) }
            }
            .onChange(of: store.catalogLoaded) { recompute() }
            .onChange(of: store.areaStandings) { recompute() }
            .onChange(of: store.ratings) { recompute() }
            .onAppear { recompute() }
            .sheet(item: $checkInChoices) { choices in
                CheckInSheet(places: choices.places)
            }
            .sheet(isPresented: $choosingMeal, onDismiss: {
                // Open the rating once the chooser has gone.
                if let mealPicked { ratePlace = mealPicked }
                mealPicked = nil
            }) {
                RateMealSheet(picked: $mealPicked)
            }
            .sheet(item: $ratePlace) { place in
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

    private var here: CLLocation {
        location.location ?? CLLocation(latitude: GameStore.defaultCenter.latitude, longitude: GameStore.defaultCenter.longitude)
    }

    // MARK: Header, search and tiles

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label {
                Text("Plate or Break It").font(.title.bold())
            } icon: {
                Image(systemName: "fork.knife").foregroundStyle(.orange)
            }
            .padding(.top, 8)
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search places, food or towns", text: $query)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(10)
                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
                NavigationLink(value: HomeRoute.nearMe) {
                    Label("Near Me", systemImage: "location")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 10))
                        .foregroundStyle(.white)
                }
            }
        }
    }

    private var tiles: some View {
        HStack(spacing: 8) {
            Tile(title: locating ? "Locating…" : "Check In", symbol: "mappin.and.ellipse", color: .teal) { startCheckIn() }
            Tile(title: "Rate a Meal", symbol: "fork.knife", color: .orange) { choosingMeal = true }
            NavigationLink(value: HomeRoute.mostPlated) {
                TileLabel(title: "Most Plated", symbol: "hand.thumbsup", color: .green)
            }
            .buttonStyle(.plain)
            NavigationLink(value: HomeRoute.cuisines) {
                TileLabel(title: "Cuisines", symbol: "takeoutbag.and.cup.and.straw", color: .red)
            }
            .buttonStyle(.plain)
        }
    }

    /// Places within check-in reach, nearest first. With just one you can check into, it goes straight in.
    private func startCheckIn() {
        guard !locating else { return }
        locating = true
        Task {
            // Wait for a new fix so the list isn't built from the last store you were at.
            let here = await location.freshLocation()
            locating = false
            showCheckInChoices(from: here)
        }
    }

    private func showCheckInChoices(from here: CLLocation?) {
        guard let here else {
            message = CheckInStatus.noLocation.hint
            return
        }
        let places = store.catalog.nearest(to: here.coordinate, limit: 30)
            .filter { here.distance(from: $0.location) <= GameStore.checkInReach }
        if places.count == 1, let place = places.first, store.checkInStatus(for: place, from: here) == .allowed {
            do {
                try store.checkIn(at: place, from: here)
                message = "Checked in at \(place.name)."
            } catch {
                message = error.localizedDescription
            }
            return
        }
        checkInChoices = CheckInChoices(places: places)
    }

    private var searchResults: some View {
        HomeCard {
            if results.isEmpty {
                Text(store.catalogLoaded ? "No places match \u{201C}\(query)\u{201D}." : "Loading places…")
                    .foregroundStyle(.secondary)
            }
            ForEach(results) { place in
                NavigationLink(value: place) {
                    HStack {
                        PlaceRow(place: place)
                        Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if place.id != results.last?.id { Divider() }
            }
        }
    }

    // MARK: Make a Difference Nearby

    private var differenceCard: some View {
        HomeCard {
            CardTitle("Make a Difference Nearby", symbol: "megaphone", color: .red)
            if location.location == nil {
                Text("Turn on location to see what your team can win nearby.").foregroundStyle(.secondary)
            } else if difference.isEmpty {
                Text("Nothing close to winning nearby right now. Rate places to start claiming areas.")
                    .foregroundStyle(.secondary)
            }
            ForEach(difference) { item in
                Button {
                    switch item.target {
                    case .place(let place): path.append(place)
                    case .area(let center): router.showOnMap(center)
                    }
                } label: {
                    HomeRow(title: item.title, detail: item.detail)
                }
                .buttonStyle(.plain)
                if item.id != difference.last?.id { Divider() }
            }
        }
    }

    // MARK: Where to Eat Next

    private struct Suggestion: Identifiable {
        let place: Place
        let reason: String
        var id: String { place.id }
    }

    /// Places friends Plated and you haven't tried, then places on your own Plate It list.
    /// With neither nearby, the most Plated places around you.
    private var suggestions: [Suggestion] {
        let reach: CLLocationDistance = 8000
        var out: [Suggestion] = []
        var seen = Set<String>()
        func near(_ place: Place) -> Bool { here.distance(from: place.location) <= reach }
        let byDistance: (Suggestion, Suggestion) -> Bool = {
            here.distance(from: $0.place.location) < here.distance(from: $1.place.location)
        }

        var friends: [(Suggestion, Int)] = []
        for row in friendsPlated {
            guard let place = store.place(id: row.place_id), near(place), store.rating(for: place) == nil else { continue }
            let who = row.friends == 1 ? "1 friend Plated it" : "\(row.friends) friends Plated it"
            friends.append((Suggestion(place: place, reason: "\(distanceText(place)) · \(who)"), row.friends))
        }
        for (suggestion, _) in friends.sorted(by: { $0.1 != $1.1 ? $0.1 > $1.1 : byDistance($0.0, $1.0) }).prefix(3) {
            out.append(suggestion)
            seen.insert(suggestion.id)
        }

        let liked = store.ratings
            .filter { $0.verdict == .plateIt }
            .compactMap { rating in store.place(id: rating.placeID).map { (rating, $0) } }
            .filter { near($0.1) && !seen.contains($0.1.id) }
            .sorted { $0.0.stars != $1.0.stars ? $0.0.stars > $1.0.stars : here.distance(from: $0.1.location) < here.distance(from: $1.1.location) }
        for (_, place) in liked.prefix(4 - out.count) {
            out.append(Suggestion(place: place, reason: "\(distanceText(place)) · on your Plate It list"))
            seen.insert(place.id)
        }

        if out.isEmpty {
            for row in mostPlated {
                guard out.count < 3, let place = store.place(id: row.place_id), store.rating(for: place) == nil else { continue }
                let share = Int((Double(row.plate) / Double(max(row.total, 1)) * 100).rounded())
                out.append(Suggestion(place: place, reason: "\(distanceText(place)) · \(share)% Plated of \(row.total)"))
            }
        }
        return out
    }

    private func distanceText(_ place: Place) -> String {
        let miles = here.distance(from: place.location) / 1609.344
        return miles < 0.1 ? "nearby" : String(format: "%.1f mi", miles)
    }

    private var eatNextCard: some View {
        let list = suggestions
        return HomeCard {
            CardTitle("Where to Eat Next", symbol: "fork.knife", color: .orange)
            if list.isEmpty {
                Text("Plate places you love and add friends to get suggestions here.")
                    .foregroundStyle(.secondary)
            }
            ForEach(list) { suggestion in
                NavigationLink(value: suggestion.place) {
                    HomeRow(title: suggestion.place.name, detail: suggestion.reason)
                }
                .buttonStyle(.plain)
                if suggestion.id != list.last?.id { Divider() }
            }
        }
    }

    // MARK: Data

    private func recompute() {
        guard store.catalogLoaded, let here = location.location else {
            difference = []
            return
        }
        listedFrom = here
        difference = HomeLogic.differenceItems(store: store, here: here)
    }

    private func loadServerLists(force: Bool) async {
        guard ServerClient.shared.isConfigured, store.team != nil else { return }
        if let rows = try? await ServerClient.shared.friendsPlated() { friendsPlated = rows }
        let center = here.coordinate
        if let rows = try? await ServerClient.shared.mostPlated(latitude: center.latitude, longitude: center.longitude) {
            mostPlated = rows
        }
        recompute()
    }
}

enum HomeRoute: Hashable {
    case nearMe, mostPlated, cuisines
}

struct CheckInChoices: Identifiable {
    let id = UUID()
    let places: [Place]
}

// MARK: Cards

/// Unfinished ratings: photos taken but not rated yet, and ratings waiting to count. Hidden when empty.
struct FinishRatingCard: View {
    @EnvironmentObject private var store: GameStore
    @Binding var ratePlace: Place?

    private struct Entry: Identifiable {
        let place: Place
        let detail: String
        let draft: Bool
        var id: String { place.id }
    }

    private var entries: [Entry] {
        var out: [Entry] = []
        for placeID in store.drafts.keys.sorted() {
            guard let place = store.place(id: placeID), store.rating(for: place) == nil,
                  let draft = store.draft(for: place) else { continue }
            let last = GameStore.calendar.date(byAdding: .day, value: ReceiptReader.maxAgeDays, to: draft.takenAt) ?? draft.takenAt
            out.append(Entry(place: place, detail: "Photo taken · finish by \(last.formatted(.dateTime.month().day()))", draft: true))
        }
        for rating in store.ratings.sorted(by: { $0.date > $1.date }) where rating.isPending && rating.rejected != true {
            guard let place = store.place(id: rating.placeID) else { continue }
            let reasons = rating.pending ?? []
            var detail = "Pending · in review"
            if reasons == [.noFoodPhoto], Date.now < rating.revisitDeadline {
                let day = rating.revisitDeadline.addingTimeInterval(-1).formatted(.dateTime.month().day())
                detail = "Pending · check in by \(day)"
            }
            out.append(Entry(place: place, detail: detail, draft: false))
        }
        return out
    }

    var body: some View {
        let list = entries
        if !list.isEmpty {
            HomeCard {
                CardTitle("Finish Rating (\(list.count))", symbol: "star", color: .red)
                ForEach(list) { entry in
                    Group {
                        if entry.draft {
                            Button { ratePlace = entry.place } label: {
                                HomeRow(title: entry.place.name, detail: entry.detail)
                            }
                        } else {
                            NavigationLink(value: entry.place) {
                                HomeRow(title: entry.place.name, detail: entry.detail)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    if entry.id != list.last?.id { Divider() }
                }
            }
        }
    }
}

struct TeamMonthCard: View {
    @EnvironmentObject private var store: GameStore

    private var daysLeft: Int {
        let calendar = GameStore.calendar
        let today = calendar.startOfDay(for: .now)
        guard let month = calendar.dateInterval(of: .month, for: today) else { return 0 }
        return calendar.dateComponents([.day], from: today, to: month.end).day ?? 0
    }

    var body: some View {
        HomeCard {
            if let team = store.team {
                HStack(spacing: 8) {
                    Circle().fill(team.color).frame(width: 14, height: 14)
                    Text(team.name).font(.headline)
                }
                Text("\(Date.now.formatted(.dateTime.month(.wide))) · \(daysLeft == 1 ? "1 day left" : "\(daysLeft) days left")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Divider()
            Text("Team this month").font(.subheadline.weight(.semibold))
            let ranked = store.teamStandings
                .compactMap { row in Team(rawValue: row.team).map { (team: $0, row: row) } }
                .sorted { $0.row.ratings != $1.row.ratings ? $0.row.ratings > $1.row.ratings : $0.row.areas > $1.row.areas }
            if ranked.isEmpty {
                Text("Standings show after the next game update.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(ranked.enumerated()), id: \.offset) { index, entry in
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text("\(index + 1).").monospacedDigit()
                    Circle().fill(entry.team.color).frame(width: 8, height: 8)
                    Text(entry.team.name).fontWeight(entry.team == store.team ? .semibold : .regular)
                }
                .font(.subheadline)
                Text("\(entry.row.ratings) ratings · \(entry.row.areas) areas")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 18)
            }
        }
    }
}

struct YourMonthCard: View {
    @EnvironmentObject private var store: GameStore

    private func thisMonth(_ date: Date) -> Bool {
        GameStore.calendar.isDate(date, equalTo: .now, toGranularity: .month)
    }

    /// Places your team holds that you've rated or checked in at.
    private var placesHeld: Int {
        guard let team = store.team else { return 0 }
        let visited = Set(store.ratings.map(\.placeID) + store.checkIns.map(\.placeID))
        return visited.filter { store.placeOwners[$0] == team }.count
    }

    var body: some View {
        HomeCard {
            CardTitle("Your month", symbol: "chart.bar.fill", color: .yellow)
            stat("star", "\(store.ratings.filter { thisMonth($0.date) }.count) ratings")
            Divider()
            stat("mappin.and.ellipse", "\(store.checkIns.filter { thisMonth($0.date) }.count) check-ins")
            Divider()
            stat("storefront", "\(placesHeld) places held")
        }
    }

    private func stat(_ symbol: String, _ text: String) -> some View {
        Label(text, systemImage: symbol).font(.subheadline)
    }
}

// MARK: Building blocks

struct HomeCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }
}

struct CardTitle: View {
    let title: String
    let symbol: String
    let color: Color

    init(_ title: String, symbol: String, color: Color) {
        self.title = title
        self.symbol = symbol
        self.color = color
    }

    var body: some View {
        Label {
            Text(title).font(.headline)
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
    }
}

struct HomeRow: View {
    let title: String
    let detail: String

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }
}

struct TileLabel: View {
    let title: String
    let symbol: String
    let color: Color

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.title3).foregroundStyle(color)
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, minHeight: 64)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
    }
}

struct Tile: View {
    let title: String
    let symbol: String
    let color: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            TileLabel(title: title, symbol: symbol, color: color)
        }
        .buttonStyle(.plain)
    }
}
