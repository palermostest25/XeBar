import Foundation

public struct GPU: Codable, Equatable, Sendable {
    public var vendorID: String
    public var deviceID: String
    public var name: String
    public var metal: Bool?
    public init(vendorID: String, deviceID: String, name: String, metal: Bool? = nil) {
        self.vendorID = vendorID; self.deviceID = deviceID; self.name = name; self.metal = metal
    }
}

public struct LoadedKext: Codable, Equatable, Sendable {
    public var version: String
    public var uuid: String?
}

public struct Receipt: Codable, Equatable, Sendable {
    public var id: String
    public var version: String
}

public struct DiskPartition: Codable, Equatable, Sendable, Identifiable {
    public var uuid: String
    public var device: String
    public var diskName: String
    public var volumeName: String?
    public var content: String
    public var size: Int64
    public var isExternal: Bool
    public var mountPoint: String?
    public var id: String { uuid }
    public init(uuid: String, device: String, diskName: String, volumeName: String? = nil, content: String = "EFI", size: Int64 = 209_715_200, isExternal: Bool = false, mountPoint: String? = nil) {
        self.uuid = uuid; self.device = device; self.diskName = diskName; self.volumeName = volumeName
        self.content = content; self.size = size; self.isExternal = isExternal; self.mountPoint = mountPoint
    }
}

public struct AnchorStatus: Codable, Equatable, Sendable {
    public var installStatus: Int
    public var loadedAnchors: [String]
    public init(installStatus: Int, loadedAnchors: [String]) { self.installStatus = installStatus; self.loadedAnchors = loadedAnchors }
}

/// Everything observed on the running system. Optional means "could not be determined", never a guess.
public struct HostSnapshot: Codable, Equatable, Sendable {
    public var osVersion: String
    public var osBuild: String
    public var kernelVersion: String
    public var architecture: String
    public var cpuBrand: String
    public var gpus: [GPU]
    public var bootSession: String
    public var systemVolumeUUID: String?
    public var loadedKexts: [String: LoadedKext]
    public var receipts: [Receipt]
    public var sip: UInt32?
    public var bootArgs: String?
    public var openCoreVersion: String?
    /// Partition UUID from OpenCore's own boot-path variable.
    public var openCoreBootUUID: String?
    /// Partition UUID from the firmware's BootCurrent entry.
    public var firmwareBootUUID: String?
    public var partitions: [DiskPartition]
    public var anchor: AnchorStatus?
    public var oclpPatched: Bool?
    public var legacySystemPatches: [String]
    public var onACPower: Bool?
    public var osUpdatePending: Bool?
    public var recoveryAvailable: Bool?

    public init(osVersion: String, osBuild: String, kernelVersion: String, architecture: String, cpuBrand: String, gpus: [GPU], bootSession: String,
                systemVolumeUUID: String? = nil, loadedKexts: [String: LoadedKext] = [:], receipts: [Receipt] = [], sip: UInt32? = nil, bootArgs: String? = nil,
                openCoreVersion: String? = nil, openCoreBootUUID: String? = nil, firmwareBootUUID: String? = nil, partitions: [DiskPartition] = [],
                anchor: AnchorStatus? = nil, oclpPatched: Bool? = nil, legacySystemPatches: [String] = [], onACPower: Bool? = nil,
                osUpdatePending: Bool? = nil, recoveryAvailable: Bool? = nil) {
        self.osVersion = osVersion; self.osBuild = osBuild; self.kernelVersion = kernelVersion; self.architecture = architecture
        self.cpuBrand = cpuBrand; self.gpus = gpus; self.bootSession = bootSession; self.systemVolumeUUID = systemVolumeUUID
        self.loadedKexts = loadedKexts; self.receipts = receipts; self.sip = sip; self.bootArgs = bootArgs
        self.openCoreVersion = openCoreVersion; self.openCoreBootUUID = openCoreBootUUID; self.firmwareBootUUID = firmwareBootUUID
        self.partitions = partitions; self.anchor = anchor; self.oclpPatched = oclpPatched; self.legacySystemPatches = legacySystemPatches
        self.onACPower = onACPower; self.osUpdatePending = osUpdatePending; self.recoveryAvailable = recoveryAvailable
    }

    public func loadedVersion(_ c: Component) -> Version? { c.bundleID.flatMap { loadedKexts[$0] }.flatMap { Version($0.version) } }
    public var intelGPU: GPU? { gpus.first { $0.vendorID == "8086" } }
    public var osName: String { osVersion.hasPrefix("26.") ? "macOS Tahoe \(osVersion)" : "macOS \(osVersion)" }
}

/// Installed Graphics files, measured against the reviewed manifests.
public struct GraphicsState: Codable, Equatable, Sendable {
    public var receiptVersion: Version?
    public var receiptsDisagree: Bool
    public var files: [String: FileRecord]
    /// Version whose reviewed files are all present and identical. Stray extra files do not matter.
    public var verifiedVersion: Version?

    public static let bundleRoots = [
        "Library/Extensions/AppleIntelTGLCompat.kext",
        "Library/Extensions/AppleIntelTGLGraphics.kext",
        "Library/Extensions/AppleIntelTGLGraphicsFramebuffer.kext",
        "Library/GPUBundles/AppleIntelTGLGraphicsGLDriver.bundle",
        "Library/GPUBundles/AppleIntelTGLGraphicsMTLDriver.bundle",
        "Library/GPUBundles/AppleIntelTGLGraphicsVADriver.bundle",
        "Library/GPUBundles/XeCompilerAdapter.bundle",
        "Library/GPUBundles/XeMetalCompiler.bundle",
        "Library/GPUBundles/XeOpenCL",
    ]
    static let commonReceipt = "org.b00t0x.WhateverXe.Common"
    static let receiptPrefix = "org.b00t0x.WhateverXe."

    public static func scan(systemRoot: URL, receipts: [Receipt], catalog: Catalog) throws -> GraphicsState {
        var files: [String: FileRecord] = [:]
        for root in bundleRoots {
            let url = try SafeFiles.resolve(root, in: systemRoot)
            guard SafeFiles.exists(url) else { continue }
            for (path, record) in try SafeFiles.inventory(url) { files["\(root)/\(path)"] = record }
        }
        let versions = Set(receipts.filter { $0.id.hasPrefix(receiptPrefix) }.map(\.version))
        let hashes = files.mapValues(\.sha256)
        return GraphicsState(
            receiptVersion: versions.count == 1 ? versions.first.flatMap(Version.init) : nil,
            receiptsDisagree: versions.count > 1,
            files: files,
            verifiedVersion: catalog.releases.filter { r in r.component == .graphics && !r.files.isEmpty && r.files.allSatisfy { hashes[$0.key] == $0.value } }.map(\.version).max()
        )
    }

    public var isPresent: Bool { !files.isEmpty }
}
