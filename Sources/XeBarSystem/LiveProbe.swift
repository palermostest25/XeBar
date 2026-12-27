import Foundation
import IOKit
import IOKit.ps
import XeBarCore

/// Reads the running system without privileges and without changing anything.
public struct LiveProbe: HostProbing {
    public init() {}

    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }

    static func sysctlInt(_ name: String) -> Int32? {
        var value: Int32 = 0, size = MemoryLayout<Int32>.size
        return sysctlbyname(name, &value, &size, nil, 0) == 0 ? value : nil
    }

    /// The value the kernel is enforcing, not the one stored for the next start.
    static func activeSIP() -> UInt32? {
        typealias Function = @convention(c) (UnsafeMutablePointer<UInt32>) -> Int32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "csr_get_active_config") else { return nil }
        var value: UInt32 = 0
        return unsafeBitCast(symbol, to: Function.self)(&value) == 0 ? value : nil
    }

    static func nvram(_ name: String) -> Data? {
        let options = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/options")
        guard options != 0 else { return nil }
        defer { IOObjectRelease(options) }
        let value = IORegistryEntryCreateCFProperty(options, name as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        return value as? Data ?? (value as? String).map { Data($0.utf8) }
    }

    static let openCore = "4D1FDA02-38C7-4A6A-9CC6-4BCCA8B30102", global = "8BE4DF61-93CA-11D2-AA0D-00E098032B8C"

    static func firmwareBootUUID() -> String? {
        guard let current = Parsers.littleEndian(nvram("\(global):BootCurrent")), let option = nvram(String(format: "\(global):Boot%04X", current)) else { return nil }
        return Parsers.partitionUUID(loadOption: option)
    }

    static func partitions() async throws -> [DiskPartition] {
        var result: [DiskPartition] = []
        for device in try Parsers.partitionDevices(await Tool.diskutil.run(["list", "-plist"])) {
            guard let info = try? await Tool.diskutil.run(["info", "-plist", device]) else { continue }
            var parent: Data?
            if let whole = (try? PlistValue(data: info))?["ParentWholeDisk"]?.string { parent = try? await Tool.diskutil.run(["info", "-plist", whole]) }
            if let p = try Parsers.partition(info: info, parent: parent) { result.append(p) }
        }
        return result
    }

    static func receipts() async -> [Receipt] {
        guard let list = try? await Tool.pkgutil.run(["--pkgs=^org\\.b00t0x\\.WhateverXe\\..*"]) else { return [] }
        var result: [Receipt] = []
        for id in String(decoding: list, as: UTF8.self).split(separator: "\n").map(String.init) {
            if let data = try? await Tool.pkgutil.run(["--pkg-info-plist", id]), let r = Parsers.receipt(data) { result.append(r) }
        }
        return result
    }

    static func power() -> Bool? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(), let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else { return nil }
        return type == kIOPMACPowerKey
    }

    /// macOS mounts a staged system volume here while an update waits for its restart.
    static func updatePending() -> Bool? {
        let path = "/System/Volumes/Update/mnt1"
        var s = statfs()
        guard statfs(path, &s) == 0 else { return errno == ENOENT ? false : nil }
        return withUnsafeBytes(of: &s.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } == path
    }

    static func recovery(container: String?) async -> Bool? {
        guard let container, let data = try? await Tool.diskutil.run(["apfs", "list", "-plist"]), let p = try? PlistValue(data: data),
              let c = p["Containers"]?.array?.first(where: { $0["ContainerReference"]?.string == container }) else { return nil }
        return (c["Volumes"]?.array ?? []).contains { $0["Roles"]?.array?.contains(.string("Recovery")) ?? false }
    }

    public func snapshot() async throws -> HostSnapshot {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let version = Self.sysctlString("kern.osproductversion") ?? "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        let root = (try? await Tool.diskutil.run(["info", "-plist", "/"])).flatMap { try? PlistValue(data: $0) }
        let pci = (try? await Tool.ioreg.run(["-a", "-r", "-c", "IOPCIDevice", "-d", "1"])) ?? Data()
        let displays = (try? await Tool.systemProfiler.run(["-json", "SPDisplaysDataType"])) ?? Data()
        let anchor = (try? await Tool.ioreg.run(["-a", "-r", "-c", "AMFIAnchor", "-d", "1"])) ?? Data()
        let kexts = (try? await Tool.kmutil.run(["showloaded", "--list-only"])) ?? Data()
        let isARM = Self.sysctlInt("hw.optional.arm64") == 1
        var gpus = Parsers.merge(displays: displays, into: Parsers.gpus(ioreg: pci))
        if gpus.isEmpty, let device = MetalCheck.defaultDeviceName() { gpus = [GPU(vendorID: isARM ? "106b" : "unknown", deviceID: "unknown", name: device, metal: true)] }
        let marker = FileManager.default.fileExists(atPath: "/System/Library/CoreServices/OpenCore-Legacy-Patcher.plist")
        let sealed = root?["Sealed"]?.string
        let legacy = ["AppleIntelTGLCompat.kext", "AppleIntelTGLGraphics.kext", "AppleIntelTGLGraphicsFramebuffer.kext", "AppleIntelTGLGraphicsGLDriver.bundle", "AppleIntelTGLGraphicsMTLDriver.bundle", "AppleIntelTGLGraphicsVADriver.bundle"]
        return HostSnapshot(
            osVersion: version, osBuild: Self.sysctlString("kern.osversion") ?? "unknown", kernelVersion: Self.sysctlString("kern.osrelease") ?? "0",
            architecture: isARM ? "arm64" : "x86_64", cpuBrand: Self.sysctlString("machdep.cpu.brand_string") ?? "Unknown processor", gpus: gpus,
            bootSession: Self.sysctlString("kern.bootsessionuuid") ?? "unknown", systemVolumeUUID: root?["APFSVolumeGroupID"]?.string ?? root?["VolumeUUID"]?.string,
            loadedKexts: Parsers.loadedKexts(String(decoding: kexts, as: UTF8.self)), receipts: await Self.receipts(), sip: Self.activeSIP(),
            bootArgs: Self.sysctlString("kern.bootargs"), openCoreVersion: Parsers.text(Self.nvram("\(Self.openCore):opencore-version")),
            openCoreBootUUID: Parsers.text(Self.nvram("\(Self.openCore):boot-path")).flatMap(Parsers.partitionUUID(devicePath:)), firmwareBootUUID: Self.firmwareBootUUID(),
            partitions: try await Self.partitions(), anchor: Parsers.anchorStatus(ioreg: anchor),
            // Without a marker, only an intact seal proves that the system volume is unmodified.
            oclpPatched: marker ? true : sealed == "Yes" ? false : nil,
            legacySystemPatches: legacy.filter { FileManager.default.fileExists(atPath: "/System/Library/Extensions/\($0)") },
            onACPower: Self.power(), osUpdatePending: Self.updatePending(), recoveryAvailable: await Self.recovery(container: root?["ParentWholeDisk"]?.string))
    }
}
