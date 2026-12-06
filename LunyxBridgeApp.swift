import SwiftUI

@main
struct LunyxBridgeApp: App {
    @StateObject private var bridge = Bridge()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(bridge)
                .onChange(of: phase) { newPhase in
                    if newPhase == .active { bridge.resume() }
                }
        }
    }
}
