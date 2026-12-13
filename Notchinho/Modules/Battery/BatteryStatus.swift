import Foundation
import IOKit.ps

/// Snapshot of the internal battery, read from IOKit power sources.
struct BatteryStatus: Equatable {
    var percent: Int
    var isPluggedIn: Bool
    var isCharging: Bool
    var isCharged: Bool
    /// Minutes to full while charging, or to empty on battery; nil while macOS is still estimating.
    var minutesRemaining: Int?

    /// Current state of the internal battery, or nil on Macs without one.
    static func current() -> BatteryStatus? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() else { return nil }

        for source in list as NSArray as [AnyObject] {
            guard let description = IOPSGetPowerSourceDescription(info, source)?
                    .takeUnretainedValue() as NSDictionary? as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }

            let current = description[kIOPSCurrentCapacityKey] as? Int ?? 0
            let maximum = max(description[kIOPSMaxCapacityKey] as? Int ?? 100, 1)
            let charging = description[kIOPSIsChargingKey] as? Bool ?? false
            let timeKey = charging ? kIOPSTimeToFullChargeKey : kIOPSTimeToEmptyKey
            let minutes = description[timeKey] as? Int

            return BatteryStatus(
                percent: Int((Double(current) / Double(maximum) * 100).rounded()),
                isPluggedIn: description[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue,
                isCharging: charging,
                isCharged: description[kIOPSIsChargedKey] as? Bool ?? false,
                minutesRemaining: minutes.flatMap { $0 > 0 ? $0 : nil }
            )
        }
        return nil
    }

    var isFull: Bool { isCharged || percent >= 100 }

    var symbol: String {
        if isCharging || (isPluggedIn && isFull) { return "battery.100percent.bolt" }
        if isPluggedIn { return "powerplug.fill" }
        switch percent {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    var stateText: String {
        if isFull && isPluggedIn { return "Charged" }
        if isCharging { return "Charging" }
        if isPluggedIn { return "Plugged in" }
        return "On battery"
    }

    var timeText: String? {
        guard let minutes = minutesRemaining else { return nil }
        let time = minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
        return isCharging ? "\(time) to full" : "\(time) left"
    }
}
