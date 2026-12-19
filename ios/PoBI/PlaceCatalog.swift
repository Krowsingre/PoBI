import CoreLocation
import Foundation
import MapKit

/// The New Jersey food and drink catalogue bundled with the app
/// (Overture Maps Places, built by data/build_nj_places.py).
/// Places are bucketed into a grid of roughly 1 km cells so the map and the
/// list only touch the places near what's on screen.
struct PlaceCatalog: Sendable {
    let places: [Place]
    /// Closed places (D23): still found by ID (for History and review), but left off the map,
    /// search, nearby lists and check-ins.
    let hidden: Set<String>
    private let byID: [String: Int]
    private let cells: [Cell: [Int]]
    private let searchKeys: [String]
    private let byPhone: [String: [Int]]

    /// Grid cells are 0.01° tall and wide (about 1.1 km by 0.85 km in New Jersey).
    private static let cellSize = 0.01

    private struct Cell: Hashable, Sendable {
        let row: Int
        let column: Int

        init(row: Int, column: Int) {
            self.row = row
            self.column = column
        }

        init(latitude: Double, longitude: Double) {
            row = Int((latitude / PlaceCatalog.cellSize).rounded(.down))
            column = Int((longitude / PlaceCatalog.cellSize).rounded(.down))
        }
    }

    static let empty = PlaceCatalog(places: [])

    init(places: [Place], hidden: Set<String> = []) {
        self.places = places
        self.hidden = hidden
        var byID: [String: Int] = [:]
        var cells: [Cell: [Int]] = [:]
        byID.reserveCapacity(places.count)
        for (index, place) in places.enumerated() {
            byID[place.id] = index
            guard !hidden.contains(place.id) else { continue }
            cells[Cell(latitude: place.latitude, longitude: place.longitude), default: []].append(index)
        }
        self.byID = byID
        self.cells = cells
        // A hidden place gets an empty key, which no search matches.
        searchKeys = places.map { place in
            hidden.contains(place.id) ? "" :
                "\(place.name) \(place.category) \(place.town) \(place.address)".folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
        var byPhone: [String: [Int]] = [:]
        for (index, place) in places.enumerated() where !place.phone.isEmpty && !hidden.contains(place.id) {
            byPhone[place.phone, default: []].append(index)
        }
        self.byPhone = byPhone
    }

    /// Reads the bundled tab-separated file: id, name, category, town, latitude, longitude.
    static func loadBundled() -> PlaceCatalog {
        PlaceCatalog(places: loadBundledPlaces())
    }

    static func loadBundledPlaces() -> [Place] {
        guard let url = Bundle.main.url(forResource: "nj_places", withExtension: "tsv"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return []
        }
        var places: [Place] = []
        places.reserveCapacity(50_000)
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count >= 6,
                  let latitude = Double(fields[4]),
                  let longitude = Double(fields[5]) else { continue }
            places.append(Place(
                id: String(fields[0]),
                name: String(fields[1]),
                category: String(fields[2]),
                town: String(fields[3]),
                latitude: latitude,
                longitude: longitude,
                address: fields.count > 6 ? String(fields[6]) : "",
                phone: fields.count > 7 ? String(fields[7]) : "",
                brand: fields.count > 8 ? String(fields[8]) : ""
            ))
        }
        return places
    }

    /// The bundled catalogue with the server's place changes (D23) applied: closed places are
    /// hidden, and places players added (a new business where an old one closed) are included.
    /// `remembered`: places this player rated or checked into. One that a newer catalogue no
    /// longer lists (Overture dropped it) is kept, hidden, so History can still name it.
    static func applying(_ changes: [PlaceChange], to bundled: [Place], remembered: [Place] = []) -> PlaceCatalog {
        var places = bundled
        var index: [String: Int] = [:]
        index.reserveCapacity(places.count)
        for (i, place) in places.enumerated() { index[place.id] = i }
        var hidden = Set<String>()
        for place in remembered where index[place.id] == nil {
            index[place.id] = places.count
            places.append(place)
            hidden.insert(place.id)
        }
        // Where a replacement came from, so it inherits the old place's town and street.
        var replaced: [String: Place] = [:]
        for change in changes {
            if change.closed { hidden.insert(change.id) }
            if let new = change.replaced_by, let i = index[change.id] { replaced[new] = places[i] }
        }
        for change in changes where !change.closed {
            guard let name = change.name, index[change.id] == nil else { continue }
            let old = replaced[change.id]
            let added = Place(
                id: change.id, name: name, category: change.category ?? "Restaurant",
                town: old?.town ?? "", latitude: change.latitude, longitude: change.longitude,
                address: old?.address ?? ""
            )
            index[added.id] = places.count
            places.append(added)
            // Once Overture lists the same business under its own ID, show only one of them.
            let key = ReceiptMatcher.normalize(name)
            let nearby = CLLocation(latitude: change.latitude, longitude: change.longitude)
            for other in bundled where abs(other.latitude - change.latitude) < 0.001 && abs(other.longitude - change.longitude) < 0.0013 {
                if ReceiptMatcher.normalize(other.name) == key, other.location.distance(from: nearby) <= 40 {
                    hidden.insert(other.id)
                }
            }
        }
        return PlaceCatalog(places: places, hidden: hidden)
    }

    func isClosed(_ id: String) -> Bool {
        hidden.contains(id)
    }

    func place(id: String) -> Place? {
        byID[id].map { places[$0] }
    }

    /// Places inside the region, closest to its center first.
    func places(in region: MKCoordinateRegion, limit: Int) -> [Place] {
        let center = region.center
        let minLat = center.latitude - region.span.latitudeDelta / 2
        let maxLat = center.latitude + region.span.latitudeDelta / 2
        let minLon = center.longitude - region.span.longitudeDelta / 2
        let maxLon = center.longitude + region.span.longitudeDelta / 2
        let low = Cell(latitude: minLat, longitude: minLon)
        let high = Cell(latitude: maxLat, longitude: maxLon)
        var found: [Int] = []
        for row in low.row...high.row {
            for column in low.column...high.column {
                guard let indices = cells[Cell(row: row, column: column)] else { continue }
                for index in indices {
                    let place = places[index]
                    if place.latitude >= minLat, place.latitude <= maxLat,
                       place.longitude >= minLon, place.longitude <= maxLon {
                        found.append(index)
                    }
                }
            }
        }
        return closest(found, to: center, limit: limit)
    }

    /// The nearest places to a point, searching outward ring by ring.
    func nearest(to coordinate: CLLocationCoordinate2D, limit: Int) -> [Place] {
        let origin = Cell(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let scale = cos(coordinate.latitude * .pi / 180)
        var found: [Int] = []
        for radius in 0...60 {
            for row in (origin.row - radius)...(origin.row + radius) {
                for column in (origin.column - radius)...(origin.column + radius) {
                    let onRing = abs(row - origin.row) == radius || abs(column - origin.column) == radius
                    guard onRing, let indices = cells[Cell(row: row, column: column)] else { continue }
                    found.append(contentsOf: indices)
                }
            }
            guard found.count >= limit else { continue }
            // Every place closer than `covered` sits in a cell already searched, so once the
            // limit-th closest place is within it, no unsearched cell can hold a closer one.
            let covered = Double(radius) * Self.cellSize * min(1, scale)
            let distances = found.map { squaredDistance($0, from: coordinate, scale: scale) }.sorted()
            if distances[limit - 1] <= covered * covered { break }
        }
        return closest(found, to: coordinate, limit: limit)
    }

    /// Places listed with this 10-digit phone number.
    func places(withPhone phone: String) -> [Place] {
        (byPhone[phone] ?? []).map { places[$0] }
    }

    /// Other places with the same name or brand, such as other branches of a chain.
    func branches(of place: Place) -> [Place] {
        let key = ReceiptMatcher.normalize(place.brand.isEmpty ? place.name : place.brand)
        guard key.count >= 3 else { return [] }
        return places.filter { other in
            other.id != place.id && !hidden.contains(other.id)
                && (ReceiptMatcher.normalize(other.name) == key || ReceiptMatcher.normalize(other.brand) == key)
        }
    }

    /// Places whose name, food, town or street contains the query, closest first.
    func search(_ query: String, near coordinate: CLLocationCoordinate2D, limit: Int) -> [Place] {
        let needle = query.trimmingCharacters(in: .whitespaces)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        guard !needle.isEmpty else { return nearest(to: coordinate, limit: limit) }
        let matches = searchKeys.indices.filter { searchKeys[$0].contains(needle) }
        return closest(matches, to: coordinate, limit: limit)
    }

    private func closest(_ indices: [Int], to coordinate: CLLocationCoordinate2D, limit: Int) -> [Place] {
        // Squared degree distance, with longitude scaled for latitude, is enough for ordering.
        let scale = cos(coordinate.latitude * .pi / 180)
        return indices
            .map { (index: $0, distance: squaredDistance($0, from: coordinate, scale: scale)) }
            .sorted { $0.distance < $1.distance }
            .prefix(limit)
            .map { places[$0.index] }
    }

    /// Squared degree distance with longitude scaled for latitude. Enough for ordering nearby places.
    private func squaredDistance(_ index: Int, from coordinate: CLLocationCoordinate2D, scale: Double) -> Double {
        let place = places[index]
        let dLat = place.latitude - coordinate.latitude
        let dLon = (place.longitude - coordinate.longitude) * scale
        return dLat * dLat + dLon * dLon
    }
}
