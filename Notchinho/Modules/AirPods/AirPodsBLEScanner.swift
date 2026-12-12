import CoreBluetooth
import Foundation

/// Battery and charging state decoded from an AirPods "proximity pairing" advertisement.
struct AirPodsAdvertisement: Equatable {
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

    /// Advertised model codes are byte-swapped relative to the Bluetooth product ID on some
    /// models, so accept either order.
    func matches(productID: Int) -> Bool {
        let swapped = (model >> 8) | (model << 8)
        return Int(model) == productID || Int(swapped) == productID
    }
}

/// Listens for AirPods advertisements nearby (they broadcast while the case lid is open).
@MainActor
final class AirPodsBLEScanner: NSObject, CBCentralManagerDelegate {
    var onAdvertisement: ((AirPodsAdvertisement) -> Void)?
    var onUnavailable: ((String) -> Void)?

    private var central: CBCentralManager?

    func start() {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: .main)
    }

    func stop() {
        central?.stopScan()
        central?.delegate = nil
        central = nil
    }

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state = central.state
        MainActor.assumeIsolated {
            switch state {
            case .poweredOn:
                self.central?.scanForPeripherals(withServices: nil,
                                                 options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            case .unauthorized:
                onUnavailable?("Allow Bluetooth for Notchinho in System Settings")
            case .poweredOff:
                onUnavailable?("Bluetooth is off")
            default:
                break
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard let data = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
              let advertisement = AirPodsAdvertisement(manufacturerData: data, rssi: RSSI.intValue) else { return }
        MainActor.assumeIsolated { onAdvertisement?(advertisement) }
    }
}
