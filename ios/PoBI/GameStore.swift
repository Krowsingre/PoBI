import CoreLocation
import Foundation
import UIKit

/// Local game state for the first test builds. The real rules (ownership,
/// takeovers, Counterplate) run on the server; this only enforces the
/// player's own limits: one original rating per place, one check-in a day.
@MainActor
final class GameStore: ObservableObject {
    @Published var team: Team? {
        didSet {
            save()
            Task { await sync() }
        }
    }
    @Published private(set) var ratings: [Rating] = []
    @Published private(set) var checkIns: [CheckIn] = []
    /// Food or storefront photos taken at a place and not yet used in a rating, by place ID.
    @Published private(set) var drafts: [String: PhotoDraft] = [:]

    /// The bundled New Jersey catalogue. It loads in the background at launch.
    @Published private(set) var catalog: PlaceCatalog = .empty
    @Published private(set) var catalogLoaded = false
    /// The bundled places, kept so place changes can be applied again without re-reading the file.
    private var bundledPlaces: [Place] = []
    /// The server's place changes (D23), by place ID. Cached on the phone between launches.
    private var placeChanges: [String: PlaceChange] = [:]
    private var placeChangesFetchedAt: Date?
    /// Places this player rated or checked into, kept on the phone (see PlaceCatalog.applying).
    private var rememberedPlaces: [String: Place] = [:]

    /// Ratings and check-ins the server has accepted (or refused for good), by ID.
    @Published private(set) var synced: Set<UUID> = []
    @Published private(set) var syncState: SyncState = ServerClient.shared.isConfigured ? .idle : .notConfigured
    /// Check-ins the server refused, with its reason (for example, too far from the place).
    @Published private(set) var refused: [UUID: String] = [:]
    /// A receipt file shared into the app (PDF, email, screenshot), waiting to be used in a rating.
    @Published private(set) var sharedReceipt: URL?
    private var syncing = false

    /// Areas and places owned by a team, from the game server. Empty until fetched.
    @Published private(set) var areaOwners: [ServerClient.AreaOwner] = []
    @Published private(set) var placeOwners: [String: Team] = [:]
    /// What it takes to steal each owned place: the owner's defense and other teams' check-ins.
    @Published private(set) var placeHolds: [String: ServerClient.PlaceOwner] = [:]
    /// This month's team standings and each active area's standing, for the Home tab.
    @Published private(set) var teamStandings: [ServerClient.TeamStanding] = []
    @Published private(set) var areaStandings: [ServerClient.AreaStanding] = []
    private var ownersFetchedAt: Date?
    private var syncAgain = false
    /// Goes up on "Reset test data", so a sync that started before it drops its results.
    private var accountGeneration = 0
    /// The server account that `synced` refers to.
    private var syncedPlayerID: String?
    /// Guest, or signed in with Apple.
    @Published private(set) var account: ServerClient.Account = .guest

    /// Used when the phone's location isn't known yet: central New Jersey.
    static let defaultCenter = CLLocationCoordinate2D(latitude: 40.22, longitude: -74.55)

    /// Every game day, week and month runs on New Jersey time.
    nonisolated static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York") ?? .current
        // Weekly check-ins run Sunday to Saturday (D10).
        calendar.firstWeekday = 1
        return calendar
    }()

    private static let storageKey = "pobi.state.v1"

    private struct Saved: Codable {
        var team: Team?
        var ratings: [Rating]
        var checkIns: [CheckIn]
        var drafts: [String: PhotoDraft]?
        var synced: Set<UUID>?
        var refused: [UUID: String]?
        var syncedPlayerID: String?
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            team = saved.team
            ratings = saved.ratings
            checkIns = saved.checkIns
            drafts = saved.drafts ?? [:]
            synced = saved.synced ?? []
            refused = saved.refused ?? [:]
            syncedPlayerID = saved.syncedPlayerID
        }
        dropExpiredDrafts()
        Task {
            let changes = Self.loadPlaceChanges()
            let remembered = Self.loadRememberedPlaces()
            let (bundled, catalog) = await Task.detached(priority: .userInitiated) {
                let bundled = PlaceCatalog.loadBundledPlaces()
                return (bundled, PlaceCatalog.applying(Array(changes.values), to: bundled, remembered: Array(remembered.values)))
            }.value
            self.bundledPlaces = bundled
            self.placeChanges = changes
            self.rememberedPlaces = remembered
            self.catalog = catalog
            self.catalogLoaded = true
            self.rememberPlaces()
            await self.refreshPlaceChanges()
            self.account = await ServerClient.shared.account()
            await self.sync()
        }
    }

    // MARK: Queries

    func place(id: String) -> Place? {
        catalog.place(id: id)
    }

    func rating(for place: Place) -> Rating? {
        ratings.first { $0.placeID == place.id }
    }

    func checkIns(for place: Place) -> [CheckIn] {
        checkIns.filter { $0.placeID == place.id }
    }

    /// You can check in only within this distance of a place's pin, like Pokémon GO (D12).
    nonisolated static let checkInReach: CLLocationDistance = 80
    /// A GPS fix rougher than this can't tell whether you're at the place.
    static let worstUsableAccuracy: CLLocationAccuracy = 100

    nonisolated static var checkInReachText: String {
        Measurement(value: checkInReach, unit: UnitLength.meters)
            .formatted(.measurement(width: .abbreviated, usage: .road))
    }

    /// Daily at places you've rated. Once a week (Sunday to Saturday) at a place you haven't
    /// rated, but only in an area your team owns (D10).
    func checkInStatus(for place: Place, from here: CLLocation?, now: Date = .now) -> CheckInStatus {
        if rating(for: place) != nil {
            let today = checkIns(for: place).contains { Self.calendar.isDate($0.date, inSameDayAs: now) }
            if today { return .alreadyToday }
        } else {
            guard let team, areaOwner(at: place.coordinate) == team else { return .needsRating }
            let thisWeek = checkIns(for: place).contains {
                Self.calendar.isDate($0.date, equalTo: now, toGranularity: .weekOfYear)
            }
            if thisWeek { return .alreadyThisWeek }
        }
        return presence(at: place, from: here, now: now)
    }

    /// The team that owns the area (hexagon) around a point, from the game server's map.
    func areaOwner(at coordinate: CLLocationCoordinate2D) -> Team? {
        for owner in areaOwners where Self.contains(owner.boundary, coordinate) {
            return Team(rawValue: owner.team)
        }
        return nil
    }

    /// Whether a point is inside a polygon given as [latitude, longitude] corners (ray casting).
    nonisolated static func contains(_ corners: [[Double]], _ point: CLLocationCoordinate2D) -> Bool {
        let ring = corners.filter { $0.count == 2 }
        guard ring.count >= 3 else { return false }
        var inside = false
        var j = ring.count - 1
        for i in ring.indices {
            let (yi, xi) = (ring[i][0], ring[i][1])
            let (yj, xj) = (ring[j][0], ring[j][1])
            if (yi > point.latitude) != (yj > point.latitude),
               point.longitude < (xj - xi) * (point.latitude - yi) / (yj - yi) + xi {
                inside.toggle()
            }
            j = i
        }
        return inside
    }

    /// Whether you're at the place right now: a fresh, accurate fix within the check-in reach.
    /// Used for check-ins (D12) and for food and storefront photos (D17).
    func presence(at place: Place, from here: CLLocation?, now: Date = .now) -> CheckInStatus {
        // A fix older than two minutes may be from somewhere else (for example, location was turned off after).
        guard let here, now.timeIntervalSince(here.timestamp) <= 120 else { return .noLocation }
        guard here.horizontalAccuracy >= 0, here.horizontalAccuracy <= Self.worstUsableAccuracy else { return .roughLocation }
        let distance = here.distance(from: place.location)
        if distance > Self.checkInReach { return .tooFar(Int(distance.rounded())) }
        return .allowed
    }

    // MARK: Actions

    /// Saves a food or storefront photo taken at the place. It's kept for 7 days so you can
    /// finish the rating after you leave (D17).
    func savePhotoDraft(_ photo: UIImage, for place: Place, storefront: Bool, from here: CLLocation?, delivery: Bool = false) throws {
        // A delivery order's food photo is taken wherever it was delivered.
        if !delivery {
            guard presence(at: place, from: here) == .allowed, here != nil else { throw GameError.photoNotAtPlace }
        }
        guard let data = photo.jpegData(compressionQuality: 0.7) else { throw GameError.missingPhotos }
        try FileManager.default.createDirectory(at: Self.draftsDirectory, withIntermediateDirectories: true)
        try data.write(to: Self.draftURL(for: place.id))
        drafts[place.id] = PhotoDraft(
            placeID: place.id, takenAt: .now, storefront: storefront,
            distance: here.map { $0.distance(from: place.location) } ?? -1,
            delivery: delivery ? true : nil
        )
        save()
    }

    func draft(for place: Place, now: Date = .now) -> PhotoDraft? {
        guard let draft = drafts[place.id], !isExpired(draft, now: now) else { return nil }
        return draft
    }

    func draftPhoto(for place: Place) -> UIImage? {
        guard draft(for: place) != nil else { return nil }
        return UIImage(contentsOfFile: Self.draftURL(for: place.id).path(percentEncoded: false))
    }

    func discardDraft(for place: Place) {
        drafts[place.id] = nil
        try? FileManager.default.removeItem(at: Self.draftURL(for: place.id))
        save()
    }

    /// Saves a rating. Works from anywhere within 7 days of the visit.
    /// - Normally it uses the photo taken at the place (D17) and a receipt the app could read.
    /// - `typedReceipt`: the app couldn't read the receipt, so the player typed it in (D18).
    /// - `withoutPhoto`: the player left without taking the food photo (D19).
    /// Either makes the rating pending, and the receipt photo is kept for review.
    func rate(
        _ place: Place, verdict: Verdict, stars: Int,
        receiptPhoto: UIImage? = nil, typedReceipt: TypedReceipt? = nil, withoutPhoto: Bool = false,
        digitalReceipt: Bool = false, delivery: Bool = false,
        receiptPrintedAt: Date? = nil, receiptNumber: String? = nil, receiptDate: Date? = nil
    ) throws {
        guard rating(for: place) == nil else { throw GameError.alreadyRated }
        var reasons: [PendingReason] = []
        if typedReceipt != nil { reasons.append(.typedReceipt) }
        if digitalReceipt { reasons.append(.digitalReceipt) }
        var photoData: Data?
        var storefront = false
        if withoutPhoto {
            reasons.append(.noFoodPhoto)
        } else {
            guard let draft = draft(for: place), let photo = draftPhoto(for: place),
                  let data = photo.jpegData(compressionQuality: 0.7) else { throw GameError.missingPhotos }
            // A photo taken away from the place only works for a delivery rating (D17).
            if draft.delivery == true && !delivery { throw GameError.photoNotAtPlace }
            photoData = data
            storefront = draft.storefront
        }
        // The receipt photo stays on the phone until the server has the rating. It's uploaded
        // only if the rating needs a review (pending here, or flagged by the server), then deleted.
        let receiptData = receiptPhoto.flatMap {
            // A digital receipt can be several PDF pages tall, so it keeps more pixels to stay readable.
            ImageResizer.downscale($0, maxSide: digitalReceipt ? 3200 : 1600).jpegData(compressionQuality: 0.7)
        }
        if !reasons.isEmpty && receiptData == nil { throw GameError.missingReceipt }
        let rating = Rating(
            id: UUID(), placeID: place.id, verdict: verdict, stars: min(max(stars, 1), 3), date: .now,
            storefrontPhoto: storefront ? true : nil,
            pending: reasons.isEmpty ? nil : reasons,
            typedReceipt: typedReceipt,
            receiptPrintedAt: typedReceipt == nil ? receiptPrintedAt : nil,
            receiptNumber: typedReceipt == nil ? receiptNumber : nil,
            receiptDate: typedReceipt == nil ? receiptDate : nil,
            delivery: delivery ? true : nil
        )
        if let photoData {
            try FileManager.default.createDirectory(at: Self.photosDirectory, withIntermediateDirectories: true)
            try photoData.write(to: Self.photoURL(for: rating))
        }
        if let receiptData {
            try FileManager.default.createDirectory(at: Self.receiptsDirectory, withIntermediateDirectories: true)
            try receiptData.write(to: Self.receiptURL(for: rating))
        }
        ratings.append(rating)
        if photoData != nil {
            discardDraft(for: place)
        } else {
            save()
        }
        Task { await sync() }
    }

    private func isExpired(_ draft: PhotoDraft, now: Date) -> Bool {
        let calendar = Self.calendar
        guard let limit = calendar.date(byAdding: .day, value: ReceiptReader.maxAgeDays + 1,
                                        to: calendar.startOfDay(for: draft.takenAt)) else { return true }
        return now >= limit
    }

    private func dropExpiredDrafts() {
        for (placeID, draft) in drafts where isExpired(draft, now: .now) {
            drafts[placeID] = nil
            try? FileManager.default.removeItem(at: Self.draftURL(for: placeID))
        }
        save()
    }

    func checkIn(at place: Place, from here: CLLocation?) throws {
        switch checkInStatus(for: place, from: here) {
        case .needsRating: throw GameError.notRated
        case .alreadyToday: throw GameError.alreadyCheckedInToday
        case .alreadyThisWeek: throw GameError.alreadyCheckedInThisWeek
        case .noLocation, .roughLocation, .tooFar: throw GameError.notHere
        case .allowed: break
        }
        let now = Date.now
        checkIns.append(CheckIn(
            id: UUID(), placeID: place.id, date: now,
            latitude: here?.coordinate.latitude, longitude: here?.coordinate.longitude,
            accuracy: here?.horizontalAccuracy
        ))
        // Coming back within 30 days makes up for a missing food photo (D19).
        if let index = ratings.firstIndex(where: { $0.placeID == place.id }),
           var reasons = ratings[index].pending, reasons.contains(.noFoodPhoto),
           now < ratings[index].revisitDeadline {
            reasons.removeAll { $0 == .noFoodPhoto }
            ratings[index].pending = reasons.isEmpty ? nil : reasons
        }
        save()
        Task { await sync() }
    }

    func reset() {
        ratings = []
        checkIns = []
        drafts = [:]
        synced = []
        refused = [:]
        areaOwners = []
        placeOwners = [:]
        placeHolds = [:]
        teamStandings = []
        areaStandings = []
        ownersFetchedAt = nil
        syncedPlayerID = nil
        account = .guest
        accountGeneration += 1
        syncState = ServerClient.shared.isConfigured ? .idle : .notConfigured
        // A fresh guest account, so the server's copy of the old ratings doesn't block re-rating.
        Task { await ServerClient.shared.signOut() }
        try? FileManager.default.removeItem(at: Self.photosDirectory)
        try? FileManager.default.removeItem(at: Self.draftsDirectory)
        try? FileManager.default.removeItem(at: Self.receiptsDirectory)
        team = nil
    }

    // MARK: Account

    enum AppleSignInResult {
        /// The Apple ID now signs in to this phone's account; nothing changed on the phone.
        case linked
        /// This phone switched to the Apple ID's existing account and shows its ratings.
        case switched
        /// The Apple ID has (or may have) its own account; switching would replace this phone's progress.
        case needsConfirmation
    }

    /// Signs in with Apple. A guest's progress is kept by adding the Apple ID to the guest account.
    /// If the Apple ID already has an account (for example, from another iPhone), the phone switches
    /// to it, but only with `replaceThisPhone`, since this phone's own progress is then left behind.
    func signInWithApple(idToken: String, nonce: String, replaceThisPhone: Bool) async throws -> AppleSignInResult {
        let server = ServerClient.shared
        let lost = await server.account() == .appleSignInLost
        if !lost, try await server.linkApple(idToken: idToken, nonce: nonce) {
            account = .apple
            Task { await sync() }
            return .linked
        }
        if !lost && !replaceThisPhone && (!ratings.isEmpty || !checkIns.isEmpty) {
            return .needsConfirmation
        }
        // Nothing on the phone changes until the sign-in and the account's progress have both arrived.
        let (playerID, saved) = try await server.signInWithApple(idToken: idToken, nonce: nonce)
        accountGeneration += 1
        account = .apple
        if playerID == syncedPlayerID || saved.isEmpty {
            // The same account signed in again (the sign-in had run out), or a brand-new account,
            // which this phone's progress goes to (sync sends everything).
            await sync()
            return .linked
        }
        ratings = saved.ratings.compactMap(Self.rating(from:))
        checkIns = saved.checkIns.compactMap(Self.checkIn(from:))
        synced = Set(ratings.map(\.id) + checkIns.map(\.id))
        refused = [:]
        syncedPlayerID = playerID
        areaOwners = []
        placeOwners = [:]
        ownersFetchedAt = nil
        // Photos and receipts on this phone belonged to the other account.
        try? FileManager.default.removeItem(at: Self.photosDirectory)
        try? FileManager.default.removeItem(at: Self.receiptsDirectory)
        team = saved.team.flatMap(Team.init(rawValue:))
        return .switched
    }

    /// Deletes the account and everything on the server, then clears this phone.
    func deleteAccount() async throws {
        try await ServerClient.shared.deleteAccount()
        reset()
    }

    nonisolated private static func timestamp(_ text: String?) -> Date? {
        guard var text else { return nil }
        // Postgres sends microseconds ("...:56.123456+00:00"); the formatter needs whole seconds.
        text = text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return ISO8601DateFormatter().date(from: text)
    }

    nonisolated private static func day(_ text: String?) -> Date? {
        guard let text else { return nil }
        return try? Date(text, strategy: dayFormat)
    }

    nonisolated private static func rating(from saved: ServerClient.SavedRating) -> Rating? {
        guard let verdict = Verdict(rawValue: saved.verdict), let date = timestamp(saved.rated_at) else { return nil }
        let reasons = saved.pending.compactMap(PendingReason.init(rawValue:))
        let typed = saved.typed_business.flatMap { business in
            day(saved.typed_date).map { TypedReceipt(business: business, date: $0) }
        }
        var rating = Rating(
            id: saved.id, placeID: saved.place_id, verdict: verdict, stars: saved.stars, date: date,
            storefrontPhoto: saved.storefront_photo ? true : nil,
            pending: reasons.isEmpty ? nil : reasons,
            typedReceipt: typed,
            receiptPrintedAt: timestamp(saved.receipt_printed_at),
            receiptNumber: saved.receipt_number,
            receiptDate: day(saved.receipt_date),
            rejected: saved.rejected ? true : nil
        )
        rating.delivery = saved.delivery ? true : nil
        return rating
    }

    nonisolated private static func checkIn(from saved: ServerClient.SavedCheckIn) -> CheckIn? {
        guard let date = timestamp(saved.checked_at) else { return nil }
        return CheckIn(id: saved.id, placeID: saved.place_id, date: date,
                       latitude: saved.latitude, longitude: saved.longitude, accuracy: saved.accuracy)
    }

    // MARK: Game server

    var unsyncedCount: Int {
        ratings.filter { !synced.contains($0.id) }.count + checkIns.filter { !synced.contains($0.id) }.count
    }

    nonisolated private static let dayFormat: Date.ISO8601FormatStyle = {
        var style = Date.ISO8601FormatStyle(timeZone: calendar.timeZone)
        style = style.year().month().day()
        return style
    }()

    /// Sends the player's team, ratings and check-ins the server doesn't have yet.
    /// Safe to call often: a call made during a sync makes that sync run once more.
    func sync() async {
        guard ServerClient.shared.isConfigured, team != nil, catalogLoaded else { return }
        guard !syncing else {
            syncAgain = true
            return
        }
        syncing = true
        syncState = .syncing
        defer { syncing = false }
        repeat {
            syncAgain = false
            await syncOnce()
        } while syncAgain && syncState != .notConfigured
    }

    private func syncOnce() async {
        let server = ServerClient.shared
        let generation = accountGeneration
        do {
            let playerID = try await server.registerPlayer(team: team)
            guard generation == accountGeneration else { return }
            if playerID != syncedPlayerID {
                // A different server account (first sync, or the old one was lost):
                // everything has to go to this one.
                synced = []
                refused = [:]
                syncedPlayerID = playerID
                save()
            }
            // Ratings first: the server only accepts a check-in at a place you've rated.
            // Re-read the list each time, so ratings added during the sync go too.
            while let rating = ratings.first(where: { !synced.contains($0.id) && place(id: $0.placeID) != nil }),
                  let place = place(id: rating.placeID) {
                try await server.upload(ServerClient.RatingUpload(
                    id: rating.id, place_id: place.id,
                    latitude: place.latitude, longitude: place.longitude,
                    verdict: rating.verdict.rawValue, stars: rating.stars,
                    storefront_photo: rating.storefrontPhoto ?? false,
                    pending: (rating.pending ?? []).map(\.rawValue),
                    typed_business: rating.typedReceipt?.business,
                    typed_date: rating.typedReceipt.map { $0.date.formatted(Self.dayFormat) },
                    receipt_printed_at: rating.receiptPrintedAt,
                    receipt_number: rating.receiptNumber,
                    receipt_date: rating.receiptDate.map { $0.formatted(Self.dayFormat) },
                    delivery: rating.delivery ?? false
                ))
                guard generation == accountGeneration else { return }
                synced.insert(rating.id)
                save()
            }
            let unsentRatings = Set(ratings.filter { !synced.contains($0.id) }.map(\.placeID))
            for checkIn in checkIns where !synced.contains(checkIn.id) {
                // Wait for the place's rating to reach the server first. A weekly check-in at
                // a place you haven't rated goes straight away.
                guard !unsentRatings.contains(checkIn.placeID) else { continue }
                guard let latitude = checkIn.latitude, let longitude = checkIn.longitude,
                      let accuracy = checkIn.accuracy else {
                    // Made before this build recorded locations; the server can't check it.
                    synced.insert(checkIn.id)
                    continue
                }
                do {
                    try await server.upload(ServerClient.CheckInUpload(
                        id: checkIn.id, place_id: checkIn.placeID,
                        latitude: latitude, longitude: longitude, accuracy: accuracy
                    ))
                } catch ServerClient.ServerError.refused(let reason) {
                    guard generation == accountGeneration else { return }
                    refused[checkIn.id] = reason
                }
                guard generation == accountGeneration else { return }
                synced.insert(checkIn.id)
                save()
            }
            try await syncReviews(generation: generation)
            syncState = .synced(.now)
            await refreshOwners(force: true)
        } catch ServerClient.ServerError.accountReset {
            return
        } catch ServerClient.ServerError.signInAgain {
            guard generation == accountGeneration else { return }
            account = .appleSignInLost
            save()
            syncState = .failed(ServerClient.ServerError.signInAgain.localizedDescription)
        } catch {
            guard generation == accountGeneration else { return }
            save()
            syncState = .failed(error.localizedDescription)
        }
    }

    /// Brings pending ratings up to date with the server (a review, a look-alike flag, a
    /// revisit), uploads receipt photos the server needs for a review, and deletes the rest.
    private func syncReviews(generation: Int) async throws {
        let server = ServerClient.shared
        let fm = FileManager.default
        let watched = ratings.filter {
            synced.contains($0.id) && ($0.isPending || fm.fileExists(atPath: Self.receiptURL(for: $0).path(percentEncoded: false)))
        }
        let statuses = try await server.status(of: watched.map(\.id))
        guard generation == accountGeneration else { return }
        for status in statuses {
            guard let index = ratings.firstIndex(where: { $0.id == status.id }) else { continue }
            let reasons = status.pending.compactMap(PendingReason.init(rawValue:))
            ratings[index].pending = reasons.isEmpty ? nil : reasons
            ratings[index].rejected = status.rejected ? true : nil
            let receipt = Self.receiptURL(for: ratings[index])
            if !reasons.isEmpty && !status.rejected,
               let data = try? Data(contentsOf: receipt) {
                try await server.uploadReceipt(data, for: status.id)
                guard generation == accountGeneration else { return }
            }
            // Sent for review, or not needed: either way the phone's copy can go.
            try? fm.removeItem(at: receipt)
        }
        save()
    }

    // MARK: Place changes (D23)

    func isClosed(_ place: Place) -> Bool {
        catalog.isClosed(place.id)
    }

    /// Downloads place changes since the last time and applies them. Without `force`, at most every 10 minutes.
    func refreshPlaceChanges(force: Bool = false) async {
        guard ServerClient.shared.isConfigured, catalogLoaded else { return }
        if !force, let placeChangesFetchedAt, Date.now.timeIntervalSince(placeChangesFetchedAt) < 600 { return }
        placeChangesFetchedAt = .now
        let since = placeChanges.values.map(\.changed_at).max()
        guard let fresh = try? await ServerClient.shared.placeChanges(since: since), !fresh.isEmpty else { return }
        for change in fresh { placeChanges[change.id] = change }
        Self.savePlaceChanges(placeChanges)
        let changes = Array(placeChanges.values)
        let bundled = bundledPlaces
        let remembered = Array(rememberedPlaces.values)
        catalog = await Task.detached(priority: .userInitiated) {
            PlaceCatalog.applying(changes, to: bundled, remembered: remembered)
        }.value
        rememberPlaces()
    }

    /// Saves the places behind this player's ratings and check-ins, so a later catalogue that
    /// drops one can't take it out of History.
    func rememberPlaces() {
        guard catalogLoaded else { return }
        var changed = false
        for id in Set(ratings.map(\.placeID) + checkIns.map(\.placeID)) where rememberedPlaces[id] == nil {
            if let place = catalog.place(id: id) {
                rememberedPlaces[id] = place
                changed = true
            }
        }
        guard changed else { return }
        try? FileManager.default.createDirectory(at: URL.applicationSupportDirectory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(Array(rememberedPlaces.values))
            .write(to: URL.applicationSupportDirectory.appending(path: "my-places.json"))
    }

    nonisolated private static func loadRememberedPlaces() -> [String: Place] {
        guard let data = try? Data(contentsOf: URL.applicationSupportDirectory.appending(path: "my-places.json")),
              let list = try? JSONDecoder().decode([Place].self, from: data) else { return [:] }
        return Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
    }

    /// Reports that a place closed, or is now `newName`, with a storefront photo taken there.
    /// The server checks you're within 80 m. The change shows once a reviewer or a second player confirms it.
    func reportChange(at place: Place, newName: String?, newCategory: String?, photo: UIImage, from here: CLLocation?) async throws {
        guard presence(at: place, from: here) == .allowed, let here else { throw GameError.notHere }
        guard let jpeg = ImageResizer.downscale(photo, maxSide: 1200).jpegData(compressionQuality: 0.6) else { throw GameError.missingPhotos }
        let upload = ServerClient.PlaceReportUpload(
            id: UUID(), kind: newName == nil ? "closed" : "replaced", place_id: place.id,
            new_name: newName, new_category: newCategory,
            latitude: here.coordinate.latitude, longitude: here.coordinate.longitude,
            accuracy: here.horizontalAccuracy
        )
        try await ServerClient.shared.report(upload, photo: jpeg)
        // A second player's report confirms the change at once.
        await refreshPlaceChanges(force: true)
    }

    private static var placeChangesURL: URL {
        URL.applicationSupportDirectory.appending(path: "place-changes.json")
    }

    nonisolated private static func loadPlaceChanges() -> [String: PlaceChange] {
        guard let data = try? Data(contentsOf: URL.applicationSupportDirectory.appending(path: "place-changes.json")),
              let list = try? JSONDecoder().decode([PlaceChange].self, from: data) else { return [:] }
        return Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
    }

    private static func savePlaceChanges(_ changes: [String: PlaceChange]) {
        try? FileManager.default.createDirectory(at: URL.applicationSupportDirectory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(Array(changes.values)).write(to: placeChangesURL)
    }

    /// Fetches team ownership for the map. Without `force`, at most once a minute.
    func refreshOwners(force: Bool = false) async {
        guard ServerClient.shared.isConfigured, team != nil else { return }
        if !force, let ownersFetchedAt, Date.now.timeIntervalSince(ownersFetchedAt) < 60 { return }
        ownersFetchedAt = .now
        guard let owners = try? await ServerClient.shared.owners() else { return }
        areaOwners = owners.areas.filter { Team(rawValue: $0.team) != nil }
        placeOwners = Dictionary(
            owners.places.compactMap { row in Team(rawValue: row.team).map { (row.place_id, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        placeHolds = Dictionary(owners.places.map { ($0.place_id, $0) }, uniquingKeysWith: { first, _ in first })
        if let standings = try? await ServerClient.shared.standings() {
            teamStandings = standings.teams
            areaStandings = standings.areas
        }
    }

    // MARK: Photos

    static var photosDirectory: URL {
        URL.documentsDirectory.appending(path: "dish-photos", directoryHint: .isDirectory)
    }

    static var draftsDirectory: URL {
        URL.documentsDirectory.appending(path: "photo-drafts", directoryHint: .isDirectory)
    }

    /// Receipt photos kept only for pending ratings, until they're reviewed.
    /// Keeps a copy of a file shared into the app, replacing any earlier one.
    func receiveSharedReceipt(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let folder = URL.documentsDirectory.appending(path: "shared-receipt", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appending(path: url.lastPathComponent.isEmpty ? "receipt" : url.lastPathComponent)
        do {
            try FileManager.default.copyItem(at: url, to: copy)
            sharedReceipt = copy
        } catch {
            sharedReceipt = nil
        }
    }

    func clearSharedReceipt() {
        if let sharedReceipt { try? FileManager.default.removeItem(at: sharedReceipt.deletingLastPathComponent()) }
        sharedReceipt = nil
    }

    static var receiptsDirectory: URL {
        URL.documentsDirectory.appending(path: "receipts-for-review", directoryHint: .isDirectory)
    }

    static func receiptURL(for rating: Rating) -> URL {
        receiptsDirectory.appending(path: "\(rating.id.uuidString).jpg")
    }

    static func draftURL(for placeID: String) -> URL {
        draftsDirectory.appending(path: "\(placeID).jpg")
    }

    static func photoURL(for rating: Rating) -> URL {
        photosDirectory.appending(path: "\(rating.id.uuidString).jpg")
    }

    func dishPhoto(for rating: Rating) -> UIImage? {
        UIImage(contentsOfFile: Self.photoURL(for: rating).path(percentEncoded: false))
    }

    // MARK: Storage

    private func save() {
        rememberPlaces()
        let saved = Saved(team: team, ratings: ratings, checkIns: checkIns, drafts: drafts,
                          synced: synced, refused: refused, syncedPlayerID: syncedPlayerID)
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}

enum ImageResizer {
    /// Shrinks a photo so its longest side is at most `maxSide` points (about 150 KB as JPEG).
    static func downscale(_ image: UIImage, maxSide: CGFloat = 1080) -> UIImage {
        let longest = max(image.size.width, image.size.height)
        guard longest > maxSide else { return image }
        let scale = maxSide / longest
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}
