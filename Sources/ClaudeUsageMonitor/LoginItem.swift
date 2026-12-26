import Foundation
import ServiceManagement

/// Removes the "launch at login" item earlier versions registered through SMAppService.
///
/// The LaunchAgent (docs/status.md, Auto-start) is the one mechanism that starts the app at login; with both enabled
/// two copies started together. Nothing registers this item any more. Run once, from the installed app:
/// `ClaudeUsageMonitor --unregister-login-item`.
enum LoginItem {
    static func unregisterAndExit() -> Never {
        let service = SMAppService.mainApp
        if service.status == .enabled || service.status == .requiresApproval {
            do { try service.unregister() } catch { print("✗ unregister: \(error.localizedDescription)") }
        }
        let gone = service.status == .notRegistered || service.status == .notFound
        print(gone ? "✓ login item: not registered"
                   : "✗ login item: still registered; remove it in System Settings > General > Login Items")
        exit(gone ? 0 : 1)
    }
}
