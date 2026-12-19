import CoreLocation
import Foundation

final class LocationManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var location: CLLocation?
    @Published private(set) var authorization: CLAuthorizationStatus = .notDetermined
    /// Test builds only: a pretend position that replaces GPS for ratings, photos and check-ins.
    @Published private(set) var testLocation: TestLocation?

    struct TestLocation: Equatable {
        let name: String
        let coordinate: CLLocationCoordinate2D

        static func == (a: TestLocation, b: TestLocation) -> Bool {
            a.name == b.name && a.coordinate.latitude == b.coordinate.latitude && a.coordinate.longitude == b.coordinate.longitude
        }
    }

    /// TestFlight, debug and simulator builds can fake their location. App Store builds can't.
    static let testingAllowed: Bool = {
        #if DEBUG || targetEnvironment(simulator)
        return true
        #else
        return Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt"
        #endif
    }()

    private let manager = CLLocationManager()
    private var realLocation: CLLocation?
    private var refreshTimer: Timer?

    override init() {
        super.init()
        authorization = manager.authorizationStatus
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = kCLDistanceFilterNone
        // iOS otherwise stops sending updates when it decides you've stopped moving (for example,
        // parked outside a store), and the last position from the previous store sticks around.
        manager.pausesLocationUpdatesAutomatically = false
    }

    func start() {
        // Use the phone's last known position right away while a fresh fix comes in.
        if realLocation == nil, let cached = manager.location {
            realLocation = cached
            publish()
        }
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            restartUpdates()
        default:
            break
        }
    }

    /// Stops GPS while the app is in the background, so coming back always starts a fresh run.
    func stop() {
        manager.stopUpdatingLocation()
    }

    /// Stopping and starting again makes iOS deliver a new fix instead of carrying on from an old one.
    private func restartUpdates() {
        manager.stopUpdatingLocation()
        manager.startUpdatingLocation()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // Drop fixes with no accuracy, and never go back to an older fix than the one we have.
        guard let latest = locations.last(where: { $0.horizontalAccuracy >= 0 }) else { return }
        DispatchQueue.main.async {
            if let current = self.realLocation, latest.timestamp < current.timestamp { return }
            self.realLocation = latest
            self.publish()
            self.resolveWaiters(with: latest)
        }
    }

    // MARK: Fresh fix for check-ins

    /// How close a fix must be before a check-in uses it without waiting longer.
    static let goodAccuracy: CLLocationAccuracy = 30

    private struct Waiter {
        let id: UUID
        let since: Date
        let continuation: CheckedContinuation<CLLocation?, Never>
    }
    private var waiters: [Waiter] = []

    /// A position taken after this call, so a check-in never uses where you were a minute ago.
    /// Returns as soon as an accurate fix comes in. After `timeout`, returns the best new fix
    /// so far (the check-in rules then decide if it's good enough), or nil if none came.
    @MainActor
    func freshLocation(timeout: TimeInterval = 10) async -> CLLocation? {
        if testLocation != nil {
            publish()
            return location
        }
        guard manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways else {
            return nil
        }
        let since = Date.now
        let id = UUID()
        restartUpdates()
        return await withCheckedContinuation { continuation in
            waiters.append(Waiter(id: id, since: since, continuation: continuation))
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, let index = self.waiters.firstIndex(where: { $0.id == id }) else { return }
                let waiter = self.waiters.remove(at: index)
                let best = self.bestFix[id]
                self.bestFix[id] = nil
                waiter.continuation.resume(returning: best)
            }
        }
    }

    /// The most accurate new fix each waiter has seen, used if no good one arrives in time.
    private var bestFix: [UUID: CLLocation] = [:]

    private func resolveWaiters(with fix: CLLocation) {
        for waiter in waiters where fix.timestamp >= waiter.since {
            if let best = bestFix[waiter.id], best.horizontalAccuracy <= fix.horizontalAccuracy { continue }
            bestFix[waiter.id] = fix
        }
        let done = waiters.filter { fix.timestamp >= $0.since && fix.horizontalAccuracy <= Self.goodAccuracy }
        waiters.removeAll { waiter in done.contains { $0.id == waiter.id } }
        for waiter in done {
            bestFix[waiter.id] = nil
            waiter.continuation.resume(returning: fix)
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        DispatchQueue.main.async {
            self.authorization = status
            if status == .authorizedWhenInUse || status == .authorizedAlways {
                self.restartUpdates()
            } else {
                // Without permission, an old position must not count as where you are.
                self.realLocation = nil
                self.publish()
            }
        }
    }

    /// Pretends you're standing at a place. Only works in test builds.
    func setTestLocation(at place: Place) {
        guard Self.testingAllowed else { return }
        testLocation = TestLocation(name: place.name, coordinate: place.coordinate)
        publish()
        // Keep the pretend fix fresh, since check-ins ignore positions older than two minutes.
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.publish()
        }
    }

    func clearTestLocation() {
        testLocation = nil
        refreshTimer?.invalidate()
        refreshTimer = nil
        publish()
    }

    private func publish() {
        if let testLocation {
            location = CLLocation(
                coordinate: testLocation.coordinate, altitude: 0,
                horizontalAccuracy: 5, verticalAccuracy: -1, timestamp: .now
            )
        } else {
            location = realLocation
        }
    }

    func distanceText(to place: Place) -> String? {
        // An old fix would show distances from wherever you were before.
        guard let location, Date.now.timeIntervalSince(location.timestamp) <= 120 else { return nil }
        let meters = location.distance(from: place.location)
        let miles = meters / 1609.344
        if miles < 0.1 { return "\(Int(meters.rounded())) m away" }
        return String(format: "%.1f mi away", miles)
    }
}
