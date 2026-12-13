import ServiceManagement

/// Registers the app as a login item (System Settings → General → Login Items).
@MainActor
enum LaunchAtLogin {
    static var status: SMAppService.Status {
        SMAppService.mainApp.status
    }

    static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    /// System Settings → General → Login Items, where a pending login item is approved.
    static func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
