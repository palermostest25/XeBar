import Foundation

public struct KextEntry: Codable, Equatable, Sendable {
    public var index: Int
    public var bundlePath: String
    public var executablePath: String
    public var enabled: Bool
    public var minKernel: String
    public var maxKernel: String
    public var bundleID: String?
    public var version: String?
    /// Content hashes, or nil when the bundle is missing or unreadable.
    public var files: [String: String]?
    /// Hashes of the signing keys this kext asks AMFIAnchor to trust.
    public var anchorKeys: [String]
    public var dependsOnLilu: Bool

    public func isActive(kernel: String) -> Bool {
        guard enabled else { return false }
        guard let k = Version(kernel) else { return true }
        if let low = Version(minKernel), k < low { return false }
        if let high = Version(maxKernel), k > high { return false }
        return true
    }
}

/// Read-only description of one OpenCore installation.
public struct EFIInventory: Codable, Equatable, Sendable {
    public var partitionUUID: String
    public var configSHA256: String
    public var openCoreSHA256: String
    public var openCoreVersion: Version?
    public var vaulted: Bool
    public var entries: [KextEntry]
    public var configBootArgs: String?
    public var configReplacesBootArgs: Bool
    public var configSIP: UInt32?
    public var siblingLoaders: [String]
    public var usedBytes: Int64
    public var freeBytes: Int64

    static let kextsPath = "EFI/OC/Kexts", configPath = "EFI/OC/config.plist", openCorePath = "EFI/OC/OpenCore.efi"
    static let appleNVRAM = "7C436110-AB2A-4BBB-A880-FE41995C9F82"

    public static func hasOpenCore(_ root: URL) -> Bool {
        [configPath, openCorePath].allSatisfy { p in (try? SafeFiles.resolve(p, in: root)).map(SafeFiles.exists) ?? false }
    }

    public static func scan(root: URL, partitionUUID: String, catalog: Catalog) throws -> EFIInventory {
        let configData = try SafeFiles.read(SafeFiles.resolve(configPath, in: root), limit: 16 << 20)
        let config = try PlistValue(data: configData)
        guard let add = config[path: ["Kernel", "Add"]]?.array else { throw XeBarError.invalidPlist("OpenCore's Kernel > Add list is missing") }
        let entries = add.enumerated().map { index, item -> KextEntry in
            var entry = KextEntry(index: index, bundlePath: item["BundlePath"]?.string ?? "", executablePath: item["ExecutablePath"]?.string ?? "",
                                  enabled: item["Enabled"]?.bool ?? false, minKernel: item["MinKernel"]?.string ?? "", maxKernel: item["MaxKernel"]?.string ?? "",
                                  bundleID: nil, version: nil, files: nil, anchorKeys: [], dependsOnLilu: false)
            guard let url = try? SafeFiles.resolve("\(kextsPath)/\(entry.bundlePath)", in: root),
                  let plistPath = item["PlistPath"]?.string, let infoURL = try? SafeFiles.resolve(plistPath, in: url),
                  let infoData = try? SafeFiles.read(infoURL, limit: 4 << 20), let info = try? PlistValue(data: infoData) else { return entry }
            entry.bundleID = info["CFBundleIdentifier"]?.string
            entry.version = info["CFBundleShortVersionString"]?.string ?? info["CFBundleVersion"]?.string
            entry.files = (try? SafeFiles.inventory(url))?.mapValues(\.sha256)
            entry.dependsOnLilu = info[path: ["OSBundleLibraries"]]?["as.vit9696.Lilu"] != nil
            for personality in (info["IOKitPersonalities"]?.dictionary ?? [:]).values where personality["IOClass"]?.string == "AMFIAnchorProvider" {
                for anchor in (personality[path: ["AMFIAnchorConfig", "Anchors"]]?.dictionary ?? [:]).values where anchor["Enabled"]?.bool ?? true {
                    if let spki = anchor["SPKI"]?.dataValue { entry.anchorKeys.append(SafeFiles.sha256(spki)) }
                }
            }
            entry.anchorKeys.sort()
            return entry
        }
        let efi = try SafeFiles.resolve(openCorePath, in: root)
        let efiHash = try SafeFiles.hash(efi).sha256
        let vault = config[path: ["Misc", "Security", "Vault"]]?.string ?? "Secure"
        let add110 = config[path: ["NVRAM", "Add", appleNVRAM]]
        let deleted = config[path: ["NVRAM", "Delete", appleNVRAM]]?.array?.compactMap(\.string) ?? []
        let siblings = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("EFI").path)
            .filter { !["OC", "BOOT"].contains($0.uppercased()) && !$0.hasPrefix(".") }.sorted()
        let used = SafeFiles.size(try SafeFiles.inventory(root, skipVolatile: true))
        return EFIInventory(partitionUUID: partitionUUID, configSHA256: SafeFiles.sha256(configData), openCoreSHA256: efiHash,
                            openCoreVersion: catalog.openCore.first { $0.efiSHA256.contains(efiHash) }?.version,
                            vaulted: vault != "Optional", entries: entries, configBootArgs: add110?["boot-args"]?.string,
                            configReplacesBootArgs: deleted.contains("boot-args"), configSIP: Parsers.littleEndian(add110?["csr-active-config"]?.dataValue),
                            siblingLoaders: siblings, usedBytes: used, freeBytes: try SafeFiles.freeSpace(root))
    }

    public func active(_ component: Component, kernel: String) -> [KextEntry] {
        entries.filter { $0.bundleID == component.bundleID && $0.bundleID != nil && $0.isActive(kernel: kernel) }
    }
}

public enum BootEvidence: String, Codable, Sendable {
    case openCore = "OpenCore reported this partition at startup"
    case firmware = "The firmware's current boot entry points here"
    case confirmed = "You confirmed this disk, and it still matches the running WhateverXe"
}

public struct EFICandidate: Codable, Equatable, Sendable, Identifiable {
    public var partition: DiskPartition
    public var inventory: EFIInventory?
    public var problem: String?
    public var id: String { partition.uuid }
}

public enum BootTarget: Equatable, Sendable {
    case resolved(uuid: String, evidence: BootEvidence)
    case needsSelection(reason: String)
    case none(reason: String)

    /// Chooses the OpenCore partition from boot evidence only. Position, name and the macOS disk are never used.
    public static func identify(host: HostSnapshot, candidates: [EFICandidate], remembered: String?) -> BootTarget {
        let usable = candidates.filter { $0.inventory != nil }
        func match(_ uuid: String) -> EFICandidate? { usable.first { $0.partition.uuid.caseInsensitiveCompare(uuid) == .orderedSame } }
        if let uuid = host.openCoreBootUUID {
            if let firmware = host.firmwareBootUUID, firmware.uppercased() != uuid.uppercased(), match(firmware) != nil, match(uuid) != nil {
                return .needsSelection(reason: "OpenCore and the firmware name different boot partitions.")
            }
            if let c = match(uuid) { return .resolved(uuid: c.partition.uuid, evidence: .openCore) }
            if let c = candidates.first(where: { $0.partition.uuid.caseInsensitiveCompare(uuid) == .orderedSame }), let problem = c.problem {
                return .none(reason: "The OpenCore partition this Mac started from (\(c.partition.device)) could not be read. \(problem)")
            }
            return .none(reason: "This Mac started from an OpenCore partition that is not connected or cannot be read. Reconnect the boot disk and check again.")
        }
        if let uuid = host.firmwareBootUUID, let c = match(uuid) { return .resolved(uuid: c.partition.uuid, evidence: .firmware) }
        guard !usable.isEmpty else { return .none(reason: "No readable OpenCore installation was found on the connected disks.") }
        if let remembered {
            guard let c = match(remembered) else { return .needsSelection(reason: "The boot disk you chose earlier is no longer available.") }
            let onDisk = c.inventory?.active(.whateverXe, kernel: host.kernelVersion).first?.version
            if let onDisk, let loaded = host.loadedVersion(.whateverXe), Version(onDisk) == loaded {
                return .resolved(uuid: c.partition.uuid, evidence: .confirmed)
            }
            return .needsSelection(reason: "The boot disk you chose earlier no longer matches the running WhateverXe.")
        }
        return .needsSelection(reason: "The firmware did not say which disk OpenCore started from.")
    }
}
