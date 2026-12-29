import UIKit

@MainActor
enum Platform {
    /// Also true for the iPad app on a Mac.
    static let isMac = ProcessInfo.processInfo.isMacCatalystApp
    static let deviceName = isMac ? "Mac" : UIDevice.current.model

    static func openPrivacySettings() {
        let url = isMac
            ? "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork" : UIApplication.openSettingsURLString
        UIApplication.shared.open(URL(string: url)!)
    }
}

/// UIKit does not always report a change of the active app or window on a Mac. AppKit does.
extension Notification.Name {
    static let macAppDidBecomeActive = Notification.Name("NSApplicationDidBecomeActiveNotification")
    static let macWindowDidResignKey = Notification.Name("NSWindowDidResignKeyNotification")
}
