import DiskArbitration
import Foundation
import XeBarCore

/// Reads partition facts from the system's disk service. It answers in milliseconds, while `diskutil info` can take many seconds on Intel.
enum Disks {
    static func partition(_ device: String) -> DiskPartition? {
        guard device.range(of: #"^disk\d+s\d+$"#, options: .regularExpression) != nil,
              let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, device),
              let facts = description(disk), facts[key(kDADiskDescriptionMediaBSDNameKey)] as? String == device,
              let uuid = uuid(facts, kDADiskDescriptionMediaUUIDKey) ?? uuid(facts, kDADiskDescriptionVolumeUUIDKey) else { return nil }
        let whole = DADiskCopyWholeDisk(disk).flatMap(description) ?? [:]
        func text(_ d: [String: Any], _ k: CFString) -> String? {
            let s = (d[key(k)] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return s?.isEmpty == false ? s : nil
        }
        return DiskPartition(
            uuid: uuid, device: device,
            diskName: text(whole, kDADiskDescriptionDeviceModelKey) ?? text(whole, kDADiskDescriptionMediaNameKey) ?? "Disk",
            volumeName: text(facts, kDADiskDescriptionVolumeNameKey),
            content: content(text(facts, kDADiskDescriptionMediaContentKey) ?? ""),
            size: (facts[key(kDADiskDescriptionMediaSizeKey)] as? NSNumber)?.int64Value ?? 0,
            isExternal: !((facts[key(kDADiskDescriptionDeviceInternalKey)] as? NSNumber)?.boolValue ?? false),
            mountPoint: (facts[key(kDADiskDescriptionVolumePathKey)] as? URL)?.path)
    }

    private static func key(_ k: CFString) -> String { k as String }

    private static func description(_ disk: DADisk) -> [String: Any]? { DADiskCopyDescription(disk) as? [String: Any] }

    private static func uuid(_ facts: [String: Any], _ k: CFString) -> String? {
        guard let value = facts[key(k)], CFGetTypeID(value as CFTypeRef) == CFUUIDGetTypeID() else { return nil }
        return (CFUUIDCreateString(kCFAllocatorDefault, (value as! CFUUID)) as String).uppercased()
    }

    private static func content(_ type: String) -> String {
        switch type.uppercased() {
        case "C12A7328-F81F-11D2-BA4B-00A0C93EC93B": return "EFI"
        case "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7": return "Microsoft Basic Data"
        default: return type
        }
    }
}
