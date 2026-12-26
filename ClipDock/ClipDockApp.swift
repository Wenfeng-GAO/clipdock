import SwiftUI

@main
struct ClipDockApp: App {
    @UIApplicationDelegateAdaptor(ClipDockDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            HomeView()
        }
        .onChange(of: scenePhase) { _, phase in
            WiFiBackup.shared.foreground(phase == .active)
        }
    }
}
