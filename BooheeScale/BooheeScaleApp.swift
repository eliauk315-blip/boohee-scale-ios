import SwiftUI

@main
struct BooheeScaleApp: App {
    @StateObject private var bluetooth = BluetoothManager()
    @StateObject private var health = HealthKitManager()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(bluetooth)
                .environmentObject(health)
        }
    }
}
