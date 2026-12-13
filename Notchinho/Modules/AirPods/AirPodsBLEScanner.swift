import CoreBluetooth
import Foundation

/// Battery and charging state decoded from an AirPods "proximity pairing" advertisement.
struct AirPodsAdvertisement: Equatable, Sendable {
    /// Model code as advertised (bytes 3–4), e.g. 0x2024 for AirPods Pro 2.
    let model: UInt16
    let left: Int?
    let right: Int?
    let caseBattery: Int?
    let leftCharging: Bool
    let rightCharging: Bool
    let caseCharging: Bool
    let rssi: Int

    /// Parses Apple manufacturer data (company ID 0x004C) carrying a proximity-pairing
    /// message (type 0x07). The layout is undocumented; it follows the community-documented
    /// format used by projects such as OpenPods:
    ///
    ///     [0]=0x07 type  [1]=length  [2]=prefix  [3..4]=model  [5]=status
    ///     [6]=pod batteries (nibbles)  [7]=charging flags | case battery  [8]=lid
    ///
    /// Battery nibbles are 0–10 (×10 %), 15 = unknown. Bit 0x20 of the status byte tells
    /// which nibble belongs to the left pod.
    init?(manufacturerData data: Data, rssi: Int) {
        let bytes = [UInt8](data)
        guard bytes.count >= 11, bytes[0] == 0x4C, bytes[1] == 0x00 else { return nil }
        let payload = Array(bytes.dropFirst(2))
        guard payload[0] == 0x07, payload[1] >= 0x09 else { return nil }

        model = UInt16(payload[3]) << 8 | UInt16(payload[4])
        let flipped = payload[5] & 0x20 == 0
        let high = Int(payload[6] >> 4), low = Int(payload[6] & 0x0F)
        let chargeFlags = Int(payload[7] >> 4)

        func percent(_ nibble: Int) -> Int? { nibble <= 10 ? nibble * 10 : nil }
        left = percent(flipped ? high : low)
        right = percent(flipped ? low : high)
        caseBattery = percent(Int(payload[7] & 0x0F))
        leftCharging = chargeFlags & (flipped ? 0b0010 : 0b0001) != 0
        rightCharging = chargeFlags & (flipped ? 0b0001 : 0b0010) != 0
        caseCharging = chargeFlags & 0b0100 != 0
        self.rssi = rssi
    }

    /// Same model and battery state, whatever the signal strength.
    func sameReading(as other: AirPodsAdvertisement) -> Bool {
        model == other.model && left == other.left && right == other.right && caseBattery == other.caseBattery
            && leftCharging == other.leftCharging && rightCharging == other.rightCharging
            && caseCharging == other.caseCharging
    }

    /// Advertised model codes are byte-swapped relative to the Bluetooth product ID on some
    /// models, so accept either order.
    func matches(productID: Int) -> Bool {
        let swapped = (model >> 8) | (model << 8)
        return Int(model) == productID || Int(swapped) == productID
    }
}

/// Listens for AirPods advertisements nearby (they broadcast while the case lid is open).
///
/// Every Apple device around keeps advertising, so in a busy room this sees hundreds of
/// packets a second: they are parsed and filtered on a private queue, and only close-range
/// AirPods readings reach the main thread, at most about once a second unless they change.
/// All mutable state lives on `queue`, hence `@unchecked Sendable`.
final class AirPodsBLEScanner: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.silash00.Notchinho.airpods-scan", qos: .utility)
    private let minimumRSSI: Int
    private let onAdvertisement: @MainActor @Sendable (AirPodsAdvertisement) -> Void
    /// A message to show in Settings, or nil when scanning works.
    private let onProblem: @MainActor @Sendable (String?) -> Void

    // Only touched on `queue`.
    private var central: CBCentralManager?
    private var wantsScan = false
    private var lastForwarded: (advertisement: AirPodsAdvertisement, at: Date)?

    init(minimumRSSI: Int,
         onAdvertisement: @escaping @MainActor @Sendable (AirPodsAdvertisement) -> Void,
         onProblem: @escaping @MainActor @Sendable (String?) -> Void) {
        self.minimumRSSI = minimumRSSI
        self.onAdvertisement = onAdvertisement
        self.onProblem = onProblem
    }

    /// Scans or not. The Bluetooth manager (and its permission prompt) is only created the
    /// first time scanning is wanted.
    func setScanning(_ scanning: Bool) {
        queue.async { [self] in
            wantsScan = scanning
            if scanning, central == nil {
                central = CBCentralManager(delegate: self, queue: queue)
            }
            applyScanState()
        }
    }

    /// Stops scanning and releases the Bluetooth manager.
    func invalidate() {
        queue.async { [self] in
            wantsScan = false
            central?.stopScan()
            central?.delegate = nil
            central = nil
            lastForwarded = nil
        }
    }

    private func applyScanState() {
        guard let central, central.state == .poweredOn else { return }
        if wantsScan, !central.isScanning {
            // Duplicates on: the battery readings change while the case stays open.
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        } else if !wantsScan, central.isScanning {
            central.stopScan()
            lastForwarded = nil
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let problem: String? = switch central.state {
        case .unauthorized: "Allow Bluetooth for Notchinho in System Settings"
        case .poweredOff: "Bluetooth is off"
        default: nil
        }
        applyScanState()
        let onProblem = onProblem
        DispatchQueue.main.async {
            MainActor.assumeIsolated { onProblem(problem) }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let rssi = RSSI.intValue
        // 127 means "unknown"; anything weaker than the threshold is across the room.
        guard rssi < 0, rssi >= minimumRSSI,
              let data = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
              let advertisement = AirPodsAdvertisement(manufacturerData: data, rssi: rssi) else { return }
        let now = Date()
        if let last = lastForwarded, last.advertisement.sameReading(as: advertisement),
           now.timeIntervalSince(last.at) < 1 { return }
        lastForwarded = (advertisement, now)
        let onAdvertisement = onAdvertisement
        DispatchQueue.main.async {
            MainActor.assumeIsolated { onAdvertisement(advertisement) }
        }
    }
}
