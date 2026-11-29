import CoreLocation
import Foundation

/// The Home tab's game math: what the player's team can steal, take, keep or win back
/// nearby, from the standings the game server publishes. The server's rules engine
/// decides what actually happens; this only points the player at the closest chances.
enum HomeLogic {
    /// Areas are taken at month end with 2x the holder's new ratings (decided 2026-11-21).
    static let areaMultiplier = 2.0
    /// A thief needs 3x the owner's check-ins over the last 30 days (D2).
    static let stealMultiplier = 3.0
    /// How far to look for places and areas to make a difference in, in metres.
    static let reach: CLLocationDistance = 3000

    /// Multiplier x the owner's count, rounded up. Against 0 it takes 1 (D6).
    static func bar(_ multiplier: Double, _ ownerCount: Int) -> Int {
        guard ownerCount > 0 else { return 1 }
        return max(1, Int((multiplier * Double(ownerCount) - 1e-9).rounded(.up)))
    }

    struct Item: Identifiable {
        enum Target {
            case place(Place)
            case area(CLLocationCoordinate2D)
        }

        let id: String
        let title: String
        let detail: String
        /// Ratings or check-ins it takes. Rows with the fewest come first.
        let actions: Int
        let distance: CLLocationDistance
        let target: Target
    }

    /// The nearby places and areas where the fewest actions change something, closest first on ties.
    @MainActor
    static func differenceItems(store: GameStore, here: CLLocation, limit: Int = 3) -> [Item] {
        guard let team = store.team else { return [] }
        var items: [Item] = []

        // Areas: taken, kept or won back with new ratings at month end.
        for standing in store.areaStandings {
            let center = CLLocation(latitude: standing.latitude, longitude: standing.longitude)
            let distance = here.distance(from: center)
            guard distance <= reach else { continue }
            if let item = areaItem(standing, team: team, distance: distance, store: store) {
                items.append(item)
            }
        }

        // Places: stolen with check-ins at any time.
        let nearby = store.catalog.nearest(to: here.coordinate, limit: 400)
            .filter { here.distance(from: $0.location) <= reach }
        for place in nearby {
            let rated = store.rating(for: place) != nil
            let distance = here.distance(from: place.location)
            if let hold = store.placeHolds[place.id], let owner = Team(rawValue: hold.team) {
                guard owner != team else { continue }
                let have = hold.challengers?[team.rawValue] ?? 0
                let need = bar(stealMultiplier, hold.defense ?? 0) - have
                guard need > 0 else { continue }
                let canCheckIn = rated || store.areaOwner(at: place.coordinate) == team
                let steps = need == 1 ? "1 check-in to steal" : "\(need) check-ins to steal"
                items.append(Item(
                    id: "place-\(place.id)", title: place.name,
                    detail: canCheckIn ? "\(owner.name) holds it · \(steps)" : "\(owner.name) holds it · rate it, then \(steps)",
                    actions: canCheckIn ? need : need + 1, distance: distance, target: .place(place)
                ))
            } else if rated && store.checkInStatus(for: place, from: nil) != .alreadyToday {
                items.append(Item(
                    id: "place-\(place.id)", title: place.name, detail: "Unclaimed · 1 check-in claims it",
                    actions: 1, distance: distance, target: .place(place)
                ))
            }
        }

        return Array(items.sorted { ($0.actions, $0.distance) < ($1.actions, $1.distance) }.prefix(limit))
    }

    @MainActor
    private static func areaItem(_ standing: ServerClient.AreaStanding, team: Team, distance: CLLocationDistance,
                                 store: GameStore) -> Item? {
        let center = CLLocationCoordinate2D(latitude: standing.latitude, longitude: standing.longitude)
        let title = areaName(center, store: store)
        let mine = standing.ratings[team.rawValue] ?? 0
        let counts = Team.allCases.map { ($0, standing.ratings[$0.rawValue] ?? 0) }
        func item(_ detail: String, _ actions: Int) -> Item {
            Item(id: "area-\(standing.area)", title: title, detail: detail, actions: actions,
                 distance: distance, target: .area(center))
        }
        func ratings(_ n: Int) -> String { n == 1 ? "1 more new rating" : "\(n) more new ratings" }

        if let battle = standing.counterplate?[team.rawValue], battle.status == "battle" {
            return item("Counterplate battle on · check in at places here", 1)
        }

        guard let ownerRaw = standing.owner, let owner = Team(rawValue: ownerRaw) else {
            // Unowned: the team with the most new ratings claims it. A tie leaves it unowned.
            let best = counts.filter { $0.0 != team }.map(\.1).max() ?? 0
            let need = best + 1 - mine
            guard need > 0 else { return nil }
            return item("Unclaimed · \(ratings(need)) by month end claims it", need)
        }

        // Each team's bar to take it from the holder; a Counterplate win lowers it (1x, 1.5x, 2x).
        func multiplier(_ t: Team) -> Double {
            if let cp = standing.counterplate?[t.rawValue], cp.status == "won" { return cp.multiplier }
            return areaMultiplier
        }

        if owner == team {
            // Keep it: no challenger may reach its bar against our count.
            var keep = mine
            for (t, count) in counts where t != team {
                while bar(multiplier(t), keep) <= count && keep < mine + 500 { keep += 1 }
            }
            var need = keep - mine
            var detail = need > 0 ? "Your team could lose it · \(ratings(need)) keeps it" : ""
            // Held by early turnover: keeping it past month end takes 1x the previous owner's new ratings.
            if let previousRaw = standing.previous_owner, let previous = Team(rawValue: previousRaw) {
                let hold = bar(1, standing.ratings[previous.rawValue] ?? 0) - mine
                if hold > need {
                    need = hold
                    detail = "Taken early · \(ratings(need)) keeps it past month end"
                }
            }
            return need > 0 ? item(detail, need) : nil
        }

        let ownerCount = standing.ratings[owner.rawValue] ?? 0
        var need = bar(multiplier(team), ownerCount) - mine
        // Another challenger that reaches its own bar wins with more new ratings (a tie goes to
        // whoever reached the bar first), so beat any qualifying rival outright.
        for (t, count) in counts where t != team && t != owner && count >= bar(multiplier(t), ownerCount) {
            need = max(need, count + 1 - mine)
        }
        guard need > 0 else { return nil }
        if let cp = standing.counterplate?[team.rawValue], cp.status == "won" {
            return item("Counterplate · \(ratings(need)) wins it back", need)
        }
        return item("\(owner.name) leads \(ownerCount)–\(mine) · \(ratings(need)) to take it", need)
    }

    /// Areas have no names, so they're named after the nearest place.
    @MainActor
    static func areaName(_ center: CLLocationCoordinate2D, store: GameStore) -> String {
        guard let place = store.catalog.nearest(to: center, limit: 1).first else { return "Area nearby" }
        return "Area by \(place.name), \(place.town)"
    }
}
