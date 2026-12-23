import Foundation
import IOKit.ps

extension Notification.Name {
    static let powerSourceChanged = Notification.Name("ClaudeAwake.powerSourceChanged")
}

/// Watches battery and temperature. When a dangerous condition is detected,
/// normal sleep is restored, even if a task is still running.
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

    /// Why sleep must be restored, or `nil` if everything is fine.
    var blockingReason: String? {
        switch ProcessInfo.processInfo.thermalState {
        case .critical: return "Critical overheating"
        case .serious: return "Overheating"
        default: break
        }
        if lowBatteryTriggered {
            return "Low battery (\(batteryPercent ?? 0)%)"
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
        // No internal battery (desktop Mac).
        batteryPercent = nil
        onBattery = false
    }
}
