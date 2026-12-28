import SwiftUI

@main
struct BusNaviApp: App {
    @StateObject private var store = TripStore()
    @StateObject private var directory = StopDirectory()
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .environmentObject(directory)
        }
    }
}
