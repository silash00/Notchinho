import AppKit
import IOBluetooth
import SwiftUI

/// AirPods (and other Apple/Beats headphones): battery for each pod and the case,
/// islands on connect, when the case is opened nearby, and when a pod runs low.
@MainActor
@Observable
final class AirPodsModule: NotchModule {
    let id = "airpods"
    let name = "AirPods"
    let symbol = "airpodspro"

    struct Headphones: Equatable, Identifiable {
        let id: String // Bluetooth address
        let name: String
        let productID: Int
        var isConnected: Bool
        var left: Int?
        var right: Int?
        var caseBattery: Int?
        /// Over-ear models (AirPods Max, Beats) report one value.
        var single: Int?
        var leftCharging = false
        var rightCharging = false
        var caseCharging = false

        var modelSymbol: String { AirPodsModule.symbol(forProductID: productID) }
        var hasBattery: Bool { left != nil || right != nil || caseBattery != nil || single != nil }
    }

    let settings = AirPodsSettings()
    /// Paired Apple headphones, connected first.
    private(set) var headphones: [Headphones] = []
    /// Last advertisement from a case opened nearby, with when it was seen.
    private(set) var nearby: (advertisement: AirPodsAdvertisement, device: Headphones, seen: Date)?
    private(set) var scanProblem: String?

    @ObservationIgnored private var context: ModuleContext?
    @ObservationIgnored private let observer = BluetoothConnectionObserver()
    @ObservationIgnored private var scanner: AirPodsBLEScanner?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var nearbyExpiry: Task<Void, Never>?
    @ObservationIgnored private var lowAnnounced = Set<String>()
    @ObservationIgnored private var lastNearbyIsland = Date.distantPast
    @ObservationIgnored private var lastAdvertisementLog = Date.distantPast
    @ObservationIgnored private var lastConnectIsland: [String: Date] = [:]
    /// Connected when the module started: IOBluetooth may report these as new connections
    /// right after registering, which shouldn't pop an island.
    @ObservationIgnored private var connectedAtStart = Set<String>()

    /// Strong signal only: the case must be right next to the Mac.
    private static let nearbyRSSI = -60
    private static let nearbyTimeout: TimeInterval = 12
    /// Connection and case islands that waited longer than this (e.g. while the Mac was
    /// locked) are old news. The low-battery warning has no expiry.
    private static let newsLifetime: TimeInterval = 30
    /// IOBluetooth has no battery notifications, so poll, but only while connected.
    private static let batteryPoll: Duration = .seconds(60)

    /// What the card shows: a connected pair, or one whose case was just opened nearby.
    var current: Headphones? {
        if let connected = headphones.first(where: \.isConnected) { return connected }
        if let nearby, Date().timeIntervalSince(nearby.seen) < Self.nearbyTimeout {
            var device = nearby.device
            device.left = nearby.advertisement.left
            device.right = nearby.advertisement.right
            device.caseBattery = nearby.advertisement.caseBattery
            device.leftCharging = nearby.advertisement.leftCharging
            device.rightCharging = nearby.advertisement.rightCharging
            device.caseCharging = nearby.advertisement.caseCharging
            return device
        }
        return nil
    }

    func start(context: ModuleContext) {
        self.context = context
        observer.onConnect = { [weak self] address in self?.connected(address: address) }
        observer.onDisconnect = { [weak self] address in
            self?.connectedAtStart.remove(address)
            self?.reload()
        }
        reload()
        connectedAtStart = Set(headphones.filter(\.isConnected).map(\.id))
        observer.start()
        connectedAtStart.forEach(observer.watchDisconnect)
        connectionStateChanged()
    }

    func stop() {
        observer.stop()
        scanner?.invalidate()
        scanner = nil
        pollTask?.cancel()
        pollTask = nil
        nearbyExpiry?.cancel()
        nearbyExpiry = nil
        nearby = nil
        context = nil
    }

    /// Only shown while headphones are connected or nearby.
    func makeCard() -> AnyView? {
        current == nil ? nil : AnyView(AirPodsCard(module: self))
    }

    func makeSettings() -> AnyView? { AnyView(AirPodsSettingsView(module: self)) }

    func settingsChanged() {
        if !settings.detectCaseOpening { nearby = nil }
        connectionStateChanged()
    }

    func connect(_ headphones: Headphones) {
        let address = headphones.id
        // openConnection() blocks until the link is up, so keep it off the main thread.
        Task.detached(priority: .userInitiated) {
            _ = IOBluetoothDevice(addressString: address)?.openConnection()
        }
    }

    // MARK: - Connected headphones (battery via IOBluetooth)

    private func reload() {
        let paired = (IOBluetoothDevice.pairedDevices() ?? []).compactMap { $0 as? IOBluetoothDevice }
        let updated = paired.compactMap(Self.snapshot).sorted { $0.isConnected && !$1.isConnected }
        if updated != headphones { headphones = updated }
        connectionStateChanged()
    }

    /// Polls battery while something is connected; listens for an opened case otherwise
    /// (connected AirPods don't advertise it, and scanning costs energy).
    private func connectionStateChanged() {
        guard context != nil else { return }
        let anyConnected = headphones.contains(where: \.isConnected)

        if anyConnected, pollTask == nil {
            pollTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.batteryPoll)
                    guard let self, !Task.isCancelled else { return }
                    self.reload()
                    self.checkLowBattery()
                }
            }
        } else if !anyConnected {
            pollTask?.cancel()
            pollTask = nil
        }

        let scan = settings.detectCaseOpening && !anyConnected
        if scan, scanner == nil {
            scanner = AirPodsBLEScanner(minimumRSSI: Self.nearbyRSSI,
                                        onAdvertisement: { [weak self] in self?.handle($0) },
                                        onProblem: { [weak self] in self?.scanProblem = $0 })
        }
        scanner?.setScanning(scan)
    }

    private func connected(address: String) {
        guard let device = IOBluetoothDevice(addressString: address), Self.snapshot(device) != nil else { return }
        nearby = nil
        let wasConnectedAtStart = connectedAtStart.remove(address) != nil
        // Battery levels arrive a moment after the link comes up.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self else { return }
            self.reload()
            guard !wasConnectedAtStart else { return }
            // AirPods open several Bluetooth channels, so one connection can notify twice.
            if let last = self.lastConnectIsland[address], Date().timeIntervalSince(last) < 30 { return }
            guard self.settings.connectIsland,
                  let headphones = self.headphones.first(where: { $0.id == address }) else { return }
            self.lastConnectIsland[address] = Date()
            var island = Island(symbol: headphones.modelSymbol, tint: .white, title: headphones.name,
                                subtitle: headphones.hasBattery ? Self.batteryText(headphones) : "Connected",
                                duration: 5)
            island.expiresAt = Date().addingTimeInterval(Self.newsLifetime)
            self.context?.showIsland(island)
            self.lowAnnounced.remove(headphones.id)
        }
    }

    private func checkLowBattery() {
        guard settings.lowBatteryIsland, let context else { return }
        for headphones in headphones where headphones.isConnected {
            let pods = [headphones.left, headphones.right, headphones.single].compactMap { $0 }
            guard let lowest = pods.min() else { continue }
            if lowest <= 20, !lowAnnounced.contains(headphones.id) {
                lowAnnounced.insert(headphones.id)
                context.showIsland(Island(symbol: headphones.modelSymbol, tint: .red,
                                          title: "\(headphones.name) battery low",
                                          subtitle: Self.batteryText(headphones), priority: .high))
            } else if lowest > 30 {
                lowAnnounced.remove(headphones.id)
            }
        }
    }

    /// Paired Apple/Beats audio device, or nil for anything else.
    private static func snapshot(_ device: IOBluetoothDevice) -> Headphones? {
        func number(_ key: String) -> Int? {
            guard device.responds(to: NSSelectorFromString(key)) else { return nil }
            return (device.value(forKey: key) as? NSNumber)?.intValue
        }
        func percent(_ key: String) -> Int? {
            number(key).flatMap { $0 > 0 ? $0 : nil } // 0 = not reported
        }
        guard number("vendorID") == 76, device.deviceClassMajor == UInt32(kBluetoothDeviceClassMajorAudio),
              let address = device.addressString else { return nil }
        return Headphones(id: address, name: device.name ?? "Headphones", productID: number("productID") ?? 0,
                          isConnected: device.isConnected(),
                          left: percent("batteryPercentLeft"), right: percent("batteryPercentRight"),
                          caseBattery: percent("batteryPercentCase"), single: percent("batteryPercentSingle"))
    }

    // MARK: - Case opened nearby (BLE proximity advertisements)

    /// Only close-range readings arrive here (the scanner filters and throttles them).
    private func handle(_ advertisement: AirPodsAdvertisement) {
        guard context != nil, !headphones.contains(where: \.isConnected),
              let device = headphones.first(where: { advertisement.matches(productID: $0.productID) }) else { return }
        if Date().timeIntervalSince(lastAdvertisementLog) > 5 {
            lastAdvertisementLog = Date()
            notchLog.debug("airpods nearby model=\(String(format: "0x%04X", advertisement.model), privacy: .public) rssi=\(advertisement.rssi, privacy: .public)")
        }
        scanProblem = nil
        let wasAway = nearby.map { Date().timeIntervalSince($0.seen) > 30 } ?? true
        nearby = (advertisement, device, Date())
        // `current` depends on the time: clear it when the case goes quiet, so the card goes too.
        nearbyExpiry?.cancel()
        nearbyExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.nearbyTimeout))
            guard !Task.isCancelled else { return }
            self?.nearby = nil
        }

        guard wasAway, settings.caseIsland, Date().timeIntervalSince(lastNearbyIsland) > 30 else { return }
        lastNearbyIsland = Date()
        var island = Island(symbol: device.modelSymbol, tint: .white, title: device.name,
                            subtitle: current.map(Self.batteryText) ?? "Nearby", duration: 8)
        island.expiresAt = Date().addingTimeInterval(Self.newsLifetime)
        island.actions = [IslandAction(title: "Connect", role: .primary) { [weak self] in self?.connect(device) }]
        context?.showIsland(island)
    }

    // MARK: - Presentation

    nonisolated static func batteryText(_ h: Headphones) -> String {
        if let single = h.single { return "\(single)%" }
        return [h.left.map { "L \($0)%" }, h.right.map { "R \($0)%" }, h.caseBattery.map { "Case \($0)%" }]
            .compactMap { $0 }.joined(separator: " · ")
    }

    nonisolated static func symbol(forProductID id: Int) -> String {
        let candidates: [String] = switch id {
        case 0x200E, 0x2014, 0x2024, 0x2027: ["airpodspro"]
        case 0x200A, 0x201F: ["airpodsmax"]
        case 0x2013: ["airpods.gen3", "airpods"]
        case 0x2019, 0x201B: ["airpods.gen4", "airpods.gen3", "airpods"]
        case 0x2002, 0x200F: ["airpods"]
        default: ["headphones"]
        }
        return candidates.first { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil } ?? "headphones"
    }

    nonisolated static func caseSymbol(forProductID id: Int) -> String {
        let candidates = [0x200E, 0x2014, 0x2024, 0x2027].contains(id)
            ? ["airpodspro.chargingcase.wireless.fill", "airpodspro.chargingcase.fill"]
            : ["airpods.chargingcase.fill"]
        return candidates.first { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil } ?? "battery.100percent"
    }
}

/// Bridges IOBluetooth's selector-based connect/disconnect notifications to closures.
@MainActor
final class BluetoothConnectionObserver: NSObject {
    var onConnect: ((String) -> Void)?
    var onDisconnect: ((String) -> Void)?
    private var connectNotification: IOBluetoothUserNotification?
    /// One disconnect registration per connected device, so `stop()` can remove them all
    /// (and the several channels of one connection don't register several).
    private var disconnectNotifications: [String: IOBluetoothUserNotification] = [:]

    func start() {
        connectNotification = IOBluetoothDevice.register(forConnectNotifications: self,
                                                         selector: #selector(connected(_:device:)))
    }

    func stop() {
        connectNotification?.unregister()
        connectNotification = nil
        disconnectNotifications.values.forEach { $0.unregister() }
        disconnectNotifications.removeAll()
    }

    // IOBluetooth may call these off the main thread, so they're nonisolated and only pass
    // the device address on to the main actor.
    @objc nonisolated private func connected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        guard let address = device.addressString else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { self.didConnect(address) }
        }
    }

    @objc nonisolated private func disconnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        guard let address = device.addressString else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { self.didDisconnect(address) }
        }
    }

    /// Reports when this (already connected) device disconnects.
    func watchDisconnect(_ address: String) {
        guard disconnectNotifications[address] == nil,
              let token = IOBluetoothDevice(addressString: address)?
                  .register(forDisconnectNotification: self, selector: #selector(disconnected(_:device:))) else { return }
        disconnectNotifications[address] = token
    }

    private func didConnect(_ address: String) {
        // Still observing (not stopped while the notice was on its way)?
        guard connectNotification != nil else { return }
        watchDisconnect(address)
        onConnect?(address)
    }

    private func didDisconnect(_ address: String) {
        guard let token = disconnectNotifications.removeValue(forKey: address) else { return }
        token.unregister()
        onDisconnect?(address)
    }
}

@MainActor
@Observable
final class AirPodsSettings {
    @ObservationIgnored private let defaults = UserDefaults.standard

    var connectIsland: Bool { didSet { defaults.set(connectIsland, forKey: Key.connect) } }
    var lowBatteryIsland: Bool { didSet { defaults.set(lowBatteryIsland, forKey: Key.low) } }
    var detectCaseOpening: Bool { didSet { defaults.set(detectCaseOpening, forKey: Key.scan) } }
    var caseIsland: Bool { didSet { defaults.set(caseIsland, forKey: Key.caseIsland) } }

    private enum Key {
        static let connect = "airpods.connectIsland"
        static let low = "airpods.lowBatteryIsland"
        static let scan = "airpods.detectCaseOpening"
        static let caseIsland = "airpods.caseIsland"
    }

    init() {
        defaults.register(defaults: [Key.connect: true, Key.low: true, Key.scan: true, Key.caseIsland: true])
        connectIsland = defaults.bool(forKey: Key.connect)
        lowBatteryIsland = defaults.bool(forKey: Key.low)
        detectCaseOpening = defaults.bool(forKey: Key.scan)
        caseIsland = defaults.bool(forKey: Key.caseIsland)
    }
}

// MARK: - Card

private struct AirPodsCard: View {
    let module: AirPodsModule

    var body: some View {
        if let headphones = module.current {
            HStack(spacing: 10) {
                Image(systemName: headphones.modelSymbol)
                    .font(.system(size: 22))
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 3) {
                    Text(headphones.name)
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                    HStack(spacing: 10) {
                        if let single = headphones.single {
                            BatteryLevel(label: nil, symbol: nil, percent: single, charging: false)
                        } else {
                            BatteryLevel(label: "L", symbol: nil, percent: headphones.left, charging: headphones.leftCharging)
                            BatteryLevel(label: "R", symbol: nil, percent: headphones.right, charging: headphones.rightCharging)
                            BatteryLevel(label: nil, symbol: AirPodsModule.caseSymbol(forProductID: headphones.productID),
                                         percent: headphones.caseBattery, charging: headphones.caseCharging)
                        }
                    }
                }
                Spacer(minLength: 4)
                if !headphones.isConnected {
                    Button { module.connect(headphones) } label: {
                        Text("Connect")
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.blue, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .moduleCardStyle()
        }
    }
}

private struct BatteryLevel: View {
    let label: String?
    let symbol: String?
    let percent: Int?
    let charging: Bool

    var body: some View {
        HStack(spacing: 3) {
            if let label {
                Text(label).foregroundStyle(.white.opacity(0.5))
            }
            if let symbol {
                Image(systemName: symbol).foregroundStyle(.white.opacity(0.5))
            }
            Text(percent.map { "\($0)%" } ?? "–")
                .foregroundStyle(color)
                .monospacedDigit()
            if charging {
                Image(systemName: "bolt.fill").font(.system(size: 7)).foregroundStyle(.green)
            }
        }
        .font(.system(size: 10.5, weight: .medium))
    }

    private var color: Color {
        guard let percent else { return .white.opacity(0.4) }
        return percent <= 20 ? .red : .white
    }
}

private struct AirPodsSettingsView: View {
    let module: AirPodsModule

    var body: some View {
        @Bindable var settings = module.settings
        Toggle("Island when headphones connect", isOn: $settings.connectIsland)
        Toggle("Island when a pod's battery is low", isOn: $settings.lowBatteryIsland)
        Toggle("Detect when the case is opened nearby", isOn: $settings.detectCaseOpening)
            .onChange(of: settings.detectCaseOpening) { module.settingsChanged() }
        Toggle("Island with Connect when the case opens", isOn: $settings.caseIsland)
            .disabled(!settings.detectCaseOpening)
        Text("Case detection listens for the Bluetooth signal AirPods broadcast while the case is open, using an undocumented format. It only reacts to your paired model at close range, but nearby AirPods of the same model may occasionally trigger it.")
            .font(.caption)
            .foregroundStyle(.secondary)
        if let problem = module.scanProblem {
            Text(problem).font(.caption).foregroundStyle(.orange)
        }
    }
}
