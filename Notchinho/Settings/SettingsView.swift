import ServiceManagement
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettingsView()
                .tabItem { Label("General", systemImage: "gearshape") }
            ModulesSettingsView()
                .tabItem { Label("Modules", systemImage: "square.grid.2x2") }
        }
        .frame(width: 480, height: 420)
    }
}

private struct GeneralSettingsView: View {
    @Bindable private var settings = AppSettings.shared
    @State private var launchStatus = LaunchAtLogin.status
    @State private var launchError: String?

    var body: some View {
        Form {
            Section("Startup") {
                Toggle("Launch at login", isOn: Binding(
                    get: { launchStatus == .enabled || launchStatus == .requiresApproval },
                    // A closure, not `set: setLaunchAtLogin`: passing the method reference
                    // crashes the Swift 6.2 compiler (Xcode 26) while reabstracting it.
                    set: { setLaunchAtLogin($0) }
                ))
                if launchStatus == .requiresApproval {
                    HStack {
                        Text("Approve Notchinho in System Settings → General → Login Items.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Login Items") { LaunchAtLogin.openSystemSettings() }
                            .controlSize(.small)
                    }
                }
                if let launchError {
                    Text(launchError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section("Notch") {
                LabeledContent("Open after hovering") {
                    HStack {
                        Slider(value: $settings.openDelay, in: 0...1, step: 0.05)
                        Text("\(Int((settings.openDelay * 1000).rounded())) ms")
                            .monospacedDigit()
                            .frame(width: 56, alignment: .trailing)
                    }
                }
                // Never on a mirrored display: everything drawn there would show on the TV too.
                Toggle("Also show on external displays", isOn: $settings.showOnAllDisplays)
            }

            Section("Islands") {
                LabeledContent("Stay on screen for") {
                    HStack {
                        Slider(value: $settings.islandDuration, in: 2...12, step: 1)
                        Text("\(Int(settings.islandDuration)) s")
                            .monospacedDigit()
                            .frame(width: 56, alignment: .trailing)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { launchStatus = LaunchAtLogin.status }
        // Approving the login item happens in System Settings: re-read it on coming back.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            launchStatus = LaunchAtLogin.status
        }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try LaunchAtLogin.setEnabled(enabled)
            launchError = nil
        } catch {
            launchError = error.localizedDescription
        }
        launchStatus = LaunchAtLogin.status
    }
}

private struct ModulesSettingsView: View {
    private let registry = ModuleRegistry.shared
    @Bindable private var settings = AppSettings.shared

    var body: some View {
        Form {
            ForEach(registry.modules, id: \.id) { module in
                Section {
                    Toggle(isOn: Binding(
                        get: { settings.isModuleEnabled(module.id) },
                        set: { enabled in
                            settings.setModule(module.id, enabled: enabled)
                            registry.sync()
                        }
                    )) {
                        Label(module.name, systemImage: module.symbol)
                    }
                    .disabled(!module.isAvailable)

                    if !module.isAvailable {
                        Text("Not available on this Mac.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if settings.isModuleEnabled(module.id), let options = module.makeSettings() {
                        options
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
