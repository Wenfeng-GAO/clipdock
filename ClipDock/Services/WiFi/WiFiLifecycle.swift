import AppIntents
import BackgroundTasks
import UIKit

@MainActor
final class ClipDockDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let backup = WiFiBackup.shared
        BGTaskScheduler.shared.register(forTaskWithIdentifier: WiFiBackup.processingID, using: .main) { task in
            let pass = Task { @MainActor in
                let success = await backup.processWhileCharging()
                task.setTaskCompleted(success: success)
            }
            task.expirationHandler = {
                pass.cancel()
                Task { @MainActor in backup.expire() }
            }
        }
        backup.restore()
        return true
    }

    func application(
        _ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        WiFiBackup.shared.registerEvents(for: identifier, completion: completionHandler)
    }
}

/// Optional charger automation in Shortcuts. It observes the same opt-in,
/// power, Wi-Fi, and pause settings as the scheduled processing task.
struct StartWiFiBackupIntent: AppIntent {
    static let title: LocalizedStringResource = "Start charging backup"
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let backup = WiFiBackup.shared
        backup.restore()
        guard backup.state.automatic, !backup.state.paused else {
            return .result(dialog: "Enable automatic Wi-Fi backup in ClipDock first.")
        }
        await backup.backgroundPass()
        if let error = backup.problem ?? backup.state.lastError {
            return .result(dialog: "\(error)")
        }
        guard backup.wifi && backup.powered else {
            return .result(dialog: "Connect to Wi-Fi and power to start backup.")
        }
        return .result(dialog: "Checked the Wi-Fi backup queue.")
    }
}
