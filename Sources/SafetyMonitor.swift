import Foundation
import IOKit.ps

extension Notification.Name {
    static let powerSourceChanged = Notification.Name("ClaudeAwake.powerSourceChanged")
}

/// Surveille la batterie et la température. Quand une condition dangereuse est détectée,
/// la veille normale est rétablie, même si une tâche est encore en cours.
final class SafetyMonitor {
    static let lowBatteryThreshold = 20
    static let batteryRecoveryThreshold = 25

    private(set) var batteryPercent: Int?
    private(set) var onBattery = false
    private var lowBatteryTriggered = false
    private var runLoopSource: CFRunLoopSource?

    init() {
        if let source = IOPSNotificationCreateRunLoopSource({ _ in
            NotificationCenter.default.post(name: .powerSourceChanged, object: nil)
        }, nil)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
            runLoopSource = source
        }
        refresh()
    }

    func refresh() {
        readBattery()
        if onBattery, let percent = batteryPercent, percent <= Self.lowBatteryThreshold {
            lowBatteryTriggered = true
        } else if !onBattery || (batteryPercent ?? 100) >= Self.batteryRecoveryThreshold {
            lowBatteryTriggered = false
        }
    }

    /// Raison pour laquelle il faut rétablir la veille, ou `nil` si tout va bien.
    var blockingReason: String? {
        switch ProcessInfo.processInfo.thermalState {
        case .critical: return "Surchauffe critique"
        case .serious: return "Surchauffe"
        default: break
        }
        if lowBatteryTriggered {
            return "Batterie faible (\(batteryPercent ?? 0) %)"
        }
        return nil
    }

    private func readBattery() {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
            batteryPercent = nil
            onBattery = false
            return
        }
        for source in list {
            guard let description = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
                  (description[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else { continue }
            if let current = description[kIOPSCurrentCapacityKey] as? Int,
               let max = description[kIOPSMaxCapacityKey] as? Int, max > 0 {
                batteryPercent = Int((Double(current) / Double(max) * 100).rounded())
            }
            onBattery = (description[kIOPSPowerSourceStateKey] as? String) == kIOPSBatteryPowerValue
            return
        }
        // Pas de batterie interne (Mac de bureau).
        batteryPercent = nil
        onBattery = false
    }
}
