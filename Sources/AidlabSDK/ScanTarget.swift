#if !os(Linux)
import CoreBluetooth
import Foundation

/// One family requested in a scan. Optional products supply their own targets.
public struct ScanTarget {
    let services: [CBUUID]
    let matches: (UUID, String?, [CBUUID]) -> Bool
    let deliver: @MainActor (Device) -> Void

    package init(services: [CBUUID], matches: @escaping (UUID, String?, [CBUUID]) -> Bool,
                 deliver: @escaping @MainActor (Device) -> Void) {
        self.services = services
        self.matches = matches
        self.deliver = deliver
    }

    public static func aidlab(address: UUID? = nil, _ found: @escaping @MainActor (Aidlab) -> Void) -> Self {
        Self(services: address == nil ? [userServiceUUID, HeartRateService.uuid] : [], matches: { id, name, services in
            if let address { return id == address }
            if services.contains(userServiceUUID) { return true }
            // Older devices can advertise only the standard heart rate service.
            return services.contains(HeartRateService.uuid) &&
                (name == "Aidlab" || name == "Aidlab 2" || name == "Aidmed One")
        }, deliver: { found(Aidlab(device: $0)) })
    }
}
#endif
