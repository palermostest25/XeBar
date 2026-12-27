import Foundation
import ZIPFoundation

/// A disposable computer made of temporary folders. It models the reference Dell and runs the real
/// engine, planner and catalog code. Used by the tests and by the app's clearly labelled simulation mode.
/// Its catalog is signed with a throwaway key that the shipping app does not trust.
public final class SimulatedMachine: HostProbing, EFIVolumeManaging, GraphicsInstalling, ConfigValidating, @unchecked Sendable {
    public enum AMFIVariant: Sendable { case unknown, mod, stock, none }
    public struct Failure: Error, LocalizedError { public var message: String; public var errorDescription: String? { message } }

    public let base: URL
    public var systemRoot: URL { base.appendingPathComponent("system") }
    public var storeRoot: URL { base.appendingPathComponent("system/Library/Application Support/XeBar") }
    public private(set) var catalogs: CatalogStore
    public private(set) var catalogData: Data
    public private(set) var payloads: [String: Data] = [:]
    public static let bootUUID = "11111111-AAAA-4BBB-8CCC-000000000001"
    public static let otherUUID = "22222222-AAAA-4BBB-8CCC-000000000002"
    public static let spareUUID = "33333333-AAAA-4BBB-8CCC-000000000003"

    // Test and demo controls.
    public var host: HostSnapshot
    public var failInstaller = false
    public var corruptInstaller = false
    public var failValidator = false
    public private(set) var installCount = 0
    public private(set) var rebuildCount = 0
    public private(set) var writableMounts: [String] = []
    public private(set) var openMounts = 0
    let publicKey: String
    private let signingKey: Data

    public func volume(_ uuid: String) -> URL { base.appendingPathComponent("volumes/\(uuid)") }
    public var efi: URL { volume(Self.bootUUID) }

    static func plist(_ v: [String: PlistValue]) -> Data { try! PlistValue.dictionary(v).xml() }
    static func macho(_ seed: String) -> Data { Data([0xCF, 0xFA, 0xED, 0xFE, 0x07, 0x00, 0x00, 0x01]) + Data(repeating: 0, count: 56) + Data(seed.utf8) }
    static let spki = Data("simulated signer public key".utf8)

    public static func kext(_ c: Component, _ version: String, seed: String = "") -> [String: Data] {
        let name = c.title
        var info: [String: PlistValue] = ["CFBundleIdentifier": .string(c.bundleID!), "CFBundleShortVersionString": .string(version), "CFBundleVersion": .string(version)]
        if c != .lilu && c != .amfiAnchorInjector { info["OSBundleLibraries"] = .dictionary(["as.vit9696.Lilu": .string("1.2.0")]) }
        if c == .amfiAnchorInjector {
            info["IOKitPersonalities"] = .dictionary(["p": .dictionary(["IOClass": .string("AMFIAnchorProvider"), "AMFIAnchorConfig": .dictionary([
                "SchemaVersion": .integer(1), "Anchors": .dictionary(["b00t0x": .dictionary(["Enabled": .bool(true), "SPKI": .data(spki)])])])])])
            return ["Contents/Info.plist": plist(info)]
        }
        info["CFBundleExecutable"] = .string(name)
        return ["Contents/Info.plist": plist(info), "Contents/MacOS/\(name)": macho("\(name) \(version) \(seed)")]
    }

    public static func graphics(_ version: String) -> [String: Data] {
        var out: [String: Data] = [:]
        for root in GraphicsState.bundleRoots where !root.contains("XeMetalCompiler") {
            out["\(root)/Contents/Info.plist"] = Data("<\(root) \(version)>".utf8)
            out["\(root)/Contents/MacOS/driver"] = macho("\(root) \(version)")
        }
        return out
    }

    static func zip(_ files: [String: Data]) -> Data {
        let archive = try! Archive(accessMode: .create)
        for (path, data) in files.sorted(by: { $0.key < $1.key }) {
            try! archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count), modificationDate: Date(timeIntervalSince1970: 1_700_000_000), compressionMethod: .deflate) { p, n in data.subdata(in: Int(p)..<Int(p) + n) }
        }
        return archive.data!
    }

    public init(at base: URL, amfi: AMFIVariant = .unknown, whateverXe: String = "0.7.0", graphics: String = "0.4.0", now: Date = Date()) throws {
        self.base = base.resolvingSymlinksInPath()
        let key = CatalogEnvelope.makeKey()
        signingKey = key.privateKey
        publicKey = key.publicKey.base64EncodedString()
        catalogs = CatalogStore(directory: base, keys: [:], bundled: nil)
        catalogData = Data()
        host = HostSnapshot(osVersion: "26.7.2", osBuild: "25G332", kernelVersion: "25.7.0", architecture: "x86_64", cpuBrand: "12th Gen Intel(R) Core(TM) i7-12700T",
                            gpus: [GPU(vendorID: "8086", deviceID: "4680", name: "Intel UHD Graphics 770", metal: true)], bootSession: "session-1", systemVolumeUUID: "SYSTEM",
                            sip: 0x803, bootArgs: "-allow3d -disablegfxfirmware", openCoreVersion: "REL-108-2026-09-27", openCoreBootUUID: Self.bootUUID, firmwareBootUUID: Self.bootUUID,
                            partitions: [DiskPartition(uuid: Self.bootUUID, device: "disk1s1", diskName: "Dell NVMe", volumeName: "EFI"),
                                         DiskPartition(uuid: Self.otherUUID, device: "disk0s1", diskName: "Windows SSD", volumeName: "SYSTEM"),
                                         DiskPartition(uuid: Self.spareUUID, device: "disk4s1", diskName: "USB Drive", volumeName: "SPARE", content: "Windows_FAT_32", size: 8 << 30, isExternal: true)],
                            oclpPatched: false, onACPower: true, osUpdatePending: false, recoveryAvailable: true)
        try rebuildCatalog(now: now)

        let fm = FileManager.default
        try fm.createDirectory(at: systemRoot.appendingPathComponent("Library/Extensions"), withIntermediateDirectories: true)
        try fm.createDirectory(at: systemRoot.appendingPathComponent("private/var/db/receipts"), withIntermediateDirectories: true)
        try fm.createDirectory(at: volume(Self.spareUUID), withIntermediateDirectories: true)
        try put(["EFI/Microsoft/Boot/bootmgfw.efi": Data("windows".utf8)], in: volume(Self.otherUUID))

        var entries: [PlistValue] = []
        func entry(_ name: String, executable: String, enabled: Bool = true) -> PlistValue {
            .dictionary(["Arch": .string("Any"), "BundlePath": .string(name), "Comment": .string("owner's note"), "Enabled": .bool(enabled), "ExecutablePath": .string(executable),
                         "MaxKernel": .string(""), "MinKernel": .string(""), "PlistPath": .string("Contents/Info.plist")])
        }
        func add(_ name: String, _ files: [String: Data], executable: String) throws {
            try put(Dictionary(uniqueKeysWithValues: files.map { ("EFI/OC/Kexts/\(name)/\($0.key)", $0.value) }), in: efi)
            entries.append(entry(name, executable: executable))
        }
        try add("Lilu.kext", Self.kext(.lilu, "1.7.3", seed: "nightly"), executable: "Contents/MacOS/Lilu")
        let smc: [String: PlistValue] = ["CFBundleIdentifier": .string("as.vit9696.VirtualSMC"), "CFBundleShortVersionString": .string("1.3.9"), "OSBundleLibraries": .dictionary(["as.vit9696.Lilu": .string("1.2.0")])]
        try add("VirtualSMC.kext", ["Contents/Info.plist": Self.plist(smc), "Contents/MacOS/VirtualSMC": Self.macho("smc")], executable: "Contents/MacOS/VirtualSMC")
        if amfi != .none {
            let seed = amfi == .mod ? "mod" : amfi == .stock ? "stock" : "somebody's build"
            try add("AMFIPass.kext", Self.kext(.amfiPass, "1.4.1", seed: seed), executable: "Contents/MacOS/AMFIPass")
        }
        try add("WhateverXe.kext", Self.kext(.whateverXe, whateverXe), executable: "Contents/MacOS/WhateverXe")
        try put(["EFI/OC/Kexts/USBMap.kext/Contents/Info.plist": Self.plist(["CFBundleIdentifier": .string("local.usbmap"), "CFBundleShortVersionString": .string("1.0")])], in: efi)
        entries.append(entry("USBMap.kext", executable: ""))
        let guid = EFIInventory.appleNVRAM
        let config: [String: PlistValue] = [
            "DeviceProperties": .dictionary(["Add": .dictionary(["PciRoot(0x0)/Pci(0x2,0x0)": .dictionary(["AAPL,slot-name": .string("Internal"), "framebuffer-con0": .data(Data([1, 0, 0, 0]))])])]),
            "Kernel": .dictionary(["Add": .array(entries), "Quirks": .dictionary(["DisableIoMapper": .bool(true), "SetApfsTrimTimeout": .integer(-1)])]),
            "Misc": .dictionary(["Security": .dictionary(["Vault": .string("Optional"), "HaltLevel": .integer(2_147_483_648)])]),
            "NVRAM": .dictionary(["Add": .dictionary([guid: .dictionary(["boot-args": .string("-allow3d -disablegfxfirmware"), "csr-active-config": .data(Data([3, 8, 0, 0]))])]),
                                  "Delete": .dictionary([guid: .array([.string("boot-args")])])]),
            "PlatformInfo": .dictionary(["Generic": .dictionary(["SystemProductName": .string("MacPro7,1"), "SystemSerialNumber": .string("SIMULATED0001"), "ROM": .data(Data([1, 2, 3, 4, 5, 6]))])]),
        ]
        try put(["EFI/OC/config.plist": Self.plist(config), "EFI/OC/OpenCore.efi": Data("opencore 1.0.8".utf8), "EFI/BOOT/BOOTx64.efi": Data("bootstrap".utf8),
                 "EFI/ubuntu/shimx64.efi": Data("linux".utf8)], in: efi)
        try writeGraphics(Self.graphics(graphics), version: graphics)
        reboot()
    }

    private func put(_ files: [String: Data], in root: URL) throws {
        for (path, data) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
    }

    private func writeGraphics(_ files: [String: Data], version: String) throws {
        for root in GraphicsState.bundleRoots { try? FileManager.default.removeItem(at: systemRoot.appendingPathComponent(root)) }
        try put(files, in: systemRoot)
        for name in ["Common", "Tahoe"] {
            let id = "org.b00t0x.WhateverXe.\(name)"
            try put(["private/var/db/receipts/\(id).plist": Self.plist(["pkgid": .string(id), "pkg-version": .string(version)])], in: systemRoot)
        }
    }

    // MARK: Catalog

    public func rebuildCatalog(now: Date, sequence: Int = 1, lifetime: TimeInterval = 86_400 * 180, edit: (inout Catalog) -> Void = { _ in }) throws {
        func release(_ c: Component, _ v: String, variant: String? = nil, seed: String = "") -> CatalogRelease {
            var r = CatalogRelease(component: c, version: Version(v)!, variant: variant, repository: "simulated/\(c.rawValue)", tag: v, assetID: 1, assetName: AssetSelector.expectedName(c, Version(v)!),
                                   url: nil, size: 0, sha256: "", archivePath: nil, files: [:], notesURL: nil)
            var data: Data
            switch c {
            case .graphics:
                let files = Self.graphics(v)
                data = try! JSON.encoder.encode(["version": Data(v.utf8)].merging(files) { a, _ in a })
                r.files = files.mapValues(SafeFiles.sha256)
            case .openCore: data = Self.zip(["Utilities/ocvalidate/ocvalidate": Self.macho("ocvalidate")])
            case .amfiAnchorInjector:
                let files = Self.kext(c, v)
                data = files.values.first!
                r.files = files.mapValues(SafeFiles.sha256)
            default:
                let files = Self.kext(c, v, seed: seed)
                data = Self.zip(Dictionary(uniqueKeysWithValues: files.map { ("\(c.title).kext/\($0.key)", $0.value) }))
                r.archivePath = "\(c.title).kext"
                r.files = files.mapValues(SafeFiles.sha256)
            }
            r.sha256 = SafeFiles.sha256(data)
            r.size = Int64(data.count)
            payloads[r.sha256] = data
            return r
        }
        let os = OSRange(name: "Tahoe", receiptID: "org.b00t0x.WhateverXe.Tahoe", minimum: Version("26.7")!, before: Version("27")!)
        func stack(_ w: String, _ g: String) -> CompatibleStack {
            CompatibleStack(id: "tahoe-\(w)-\(g)", whateverXe: Version(w)!, graphics: Version(g)!, minimumLilu: Version("1.7.2")!, lilu: Version("1.7.2")!, amfiAnchor: Version("0.1.2")!,
                            amfiAnchorInjector: Version("1.0.0")!, os: os, gpuIDs: ["4680", "4690"], cpuBrands: ["12th Gen Intel(R) Core(TM)"],
                            requiredBootArgs: ["-allow3d", "-disablegfxfirmware"], requiredSIP: 0x803, evidence: [])
        }
        let start = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
        var catalog = Catalog(schema: 1, sequence: sequence, issuedAt: start, expiresAt: start.addingTimeInterval(lifetime),
                              trustAnchor: TrustAnchor(id: "b00t0x", spkiSHA256: SafeFiles.sha256(Self.spki), signer: "Simulated signer", grants: "Software from this signer is trusted across the whole system. Simulation only."),
                              stacks: [stack("0.9.0", "0.4.6"), stack("0.8.7", "0.4.6")],
                              releases: [release(.whateverXe, "0.7.0"), release(.whateverXe, "0.8.7"), release(.whateverXe, "0.9.0"), release(.graphics, "0.4.0"), release(.graphics, "0.4.6"),
                                         release(.lilu, "1.7.2"), release(.amfiAnchor, "0.1.2"), release(.amfiAnchorInjector, "1.0.0"),
                                         release(.amfiPass, "1.4.1", variant: "mod", seed: "mod"), release(.amfiPass, "1.4.1", variant: "stock", seed: "stock")],
                              openCore: [OpenCoreIdentity(version: Version("1.0.8")!, efiSHA256: [SafeFiles.sha256(Data("opencore 1.0.8".utf8))], archive: release(.openCore, "1.0.8"),
                                                          validatorPath: "Utilities/ocvalidate/ocvalidate", validatorSHA256: SafeFiles.sha256(Self.macho("ocvalidate")))],
                              revokedSHA256: [])
        edit(&catalog)
        catalogData = try CatalogEnvelope.sign(payload: JSON.encoder.encode(catalog), keyID: "simulation", privateKey: signingKey)
        catalogs = CatalogStore(directory: storeRoot, keys: ["simulation": publicKey], bundled: catalogData)
    }

    public func engine(now: @escaping @Sendable () -> Date = { Date() }) -> UpdateEngine {
        UpdateEngine(store: storeRoot, systemRoot: systemRoot, catalogs: catalogs, dependencies: .init(probe: self, volumes: self, installer: self, validator: self), now: now)
    }

    public func deliverPayloads(for plan: UpdatePlan, to engine: UpdateEngine) async throws {
        for r in plan.payloads(in: catalogs.current()!.catalog) {
            let url = base.appendingPathComponent("download-\(r.sha256.prefix(8))")
            try payloads[r.sha256]!.write(to: url)
            try await engine.importPayload(sha256: r.sha256, from: FileHandle(forReadingFrom: url))
        }
    }

    // MARK: The machine

    /// Applies what the boot partition says, as a real restart would.
    public func reboot() {
        host.bootSession = "session-\(UUID().uuidString)"
        host.loadedKexts = [:]
        host.anchor = nil
        guard let catalog = catalogs.current()?.catalog, let i = try? EFIInventory.scan(root: efi, partitionUUID: Self.bootUUID, catalog: catalog) else { return }
        for e in i.entries where e.isActive(kernel: host.kernelVersion) { if let id = e.bundleID, let v = e.version { host.loadedKexts[id] = LoadedKext(version: v, uuid: nil) } }
        host.bootArgs = i.configBootArgs
        if host.loadedKexts[Component.amfiAnchor.bundleID!] != nil {
            host.anchor = AnchorStatus(installStatus: 1, loadedAnchors: i.entries.contains { $0.isActive(kernel: host.kernelVersion) && !$0.anchorKeys.isEmpty } ? ["b00t0x"] : [])
        }
    }

    public func snapshot() async throws -> HostSnapshot {
        var h = host
        let folder = systemRoot.appendingPathComponent("private/var/db/receipts")
        h.receipts = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".plist") }.sorted()
            .compactMap { Parsers.receipt(try Data(contentsOf: folder.appendingPathComponent($0))) }
        return h
    }

    public func mount(_ partition: DiskPartition, writable: Bool) async throws -> MountedVolume {
        let url = volume(partition.uuid)
        guard SafeFiles.exists(url) else { throw Failure(message: "The disk is not connected.") }
        if writable { writableMounts.append(partition.uuid) }
        openMounts += 1
        return MountedVolume(uuid: partition.uuid, url: url, mountedByXeBar: true)
    }

    public func unmount(_ volume: MountedVolume) async throws { openMounts -= 1 }

    public func install(package: URL) async throws {
        installCount += 1
        let content = try JSON.decoder.decode([String: Data].self, from: Data(contentsOf: package))
        var files = content.filter { $0.key != "version" }
        if failInstaller {
            // Fail half way, leaving a mixture behind.
            for key in files.keys.sorted().prefix(5) { try put([key: files[key]!], in: systemRoot) }
            throw Failure(message: "The auxiliary kernel collection could not be rebuilt.")
        }
        if corruptInstaller { files[files.keys.sorted()[0]] = Data("corrupt".utf8) }
        try writeGraphics(files, version: String(decoding: content["version"]!, as: UTF8.self))
        rebuildCount += 1
    }

    public func rebuildAuxiliaryCollection() async throws { rebuildCount += 1 }

    public func issues(config: URL, validator: URL) async throws -> [String] {
        _ = try PlistValue(data: Data(contentsOf: config))
        return failValidator && !config.path.contains("/Backups/") ? ["Kernel->Add is not valid"] : []
    }
}
