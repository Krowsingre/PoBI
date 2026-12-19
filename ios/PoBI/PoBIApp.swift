import CoreLocation
import SwiftUI

@main
struct PoBIApp: App {
    @StateObject private var store = GameStore()
    @StateObject private var location = LocationManager()
    @StateObject private var allergies = AllergyStore()
    @StateObject private var router = AppRouter()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environmentObject(location)
                .environmentObject(allergies)
                .environmentObject(router)
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var store: GameStore
    @EnvironmentObject private var location: LocationManager
    @EnvironmentObject private var router: AppRouter
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if store.team == nil {
                TeamPickerView()
            } else {
                TabView(selection: $router.tab) {
                    HomeScreen()
                        .tabItem { Label("Home", systemImage: "house") }
                        .tag(AppRouter.Tab.home)
                    MapScreen()
                        .tabItem { Label("Map", systemImage: "map") }
                        .tag(AppRouter.Tab.map)
                    PlacesScreen()
                        .tabItem { Label("Places", systemImage: "list.bullet") }
                        .tag(AppRouter.Tab.places)
                    HistoryScreen()
                        .tabItem { Label("History", systemImage: "clock") }
                        .tag(AppRouter.Tab.history)
                    ProfileScreen()
                        .tabItem { Label("Profile", systemImage: "person.crop.circle") }
                        .tag(AppRouter.Tab.profile)
                }
            }
        }
        .onAppear { location.start() }
        // A receipt shared from Mail, Files, a delivery app or a screenshot.
        .onOpenURL { url in
            if url.isFileURL { store.receiveSharedReceipt(url) }
        }
        .sheet(isPresented: Binding(
            get: { store.sharedReceipt != nil && store.team != nil },
            set: { if !$0 { store.clearSharedReceipt() } }
        )) {
            if let url = store.sharedReceipt {
                SharedReceiptView(url: url)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                location.start()
                Task { await store.sync() }
                Task { await store.refreshPlaceChanges() }
            } else if phase == .background {
                location.stop()
            }
        }
    }
}

/// Which tab is showing, and where the map should jump to when another tab sends you there.
@MainActor
final class AppRouter: ObservableObject {
    enum Tab: Hashable { case home, map, places, history, profile }

    struct MapFocus: Equatable {
        let id = UUID()
        let latitude: Double
        let longitude: Double
        var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }
    }

    @Published var tab: Tab = .home
    @Published var mapFocus: MapFocus?

    func showOnMap(_ coordinate: CLLocationCoordinate2D) {
        mapFocus = MapFocus(latitude: coordinate.latitude, longitude: coordinate.longitude)
        tab = .map
    }
}
