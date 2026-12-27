import Foundation
import XeBarCore

/// Mounts a partition only after re-reading its identity, and ejects only what it mounted.
public struct LiveVolumes: EFIVolumeManaging {
    let mounts: URL
    public init(mounts: URL) { self.mounts = mounts }

    static func current(_ partition: DiskPartition) async throws -> (PlistValue, DiskPartition) {
        let data = try await Tool.diskutil.run(["info", "-plist", partition.device])
        guard let now = try Parsers.partition(info: data, parent: nil), now.uuid == partition.uuid, now.device == partition.device else {
            throw XeBarError.targetChanged("\(partition.device) is no longer the partition that was checked.")
        }
        return (try PlistValue(data: data), now)
    }

    static func isReadOnly(_ path: String) throws -> Bool {
        var s = statfs()
        guard statfs(path, &s) == 0 else { throw XeBarError.tool("The mounted partition could not be checked.") }
        return s.f_flags & UInt32(MNT_RDONLY) != 0
    }

    public func mount(_ partition: DiskPartition, writable: Bool) async throws -> MountedVolume {
        var (_, now) = try await Self.current(partition)
        let point = mounts.appendingPathComponent(partition.uuid)
        if let path = now.mountPoint, URL(fileURLWithPath: path).resolvingSymlinksInPath().path == point.resolvingSymlinksInPath().path {
            // Left over from an earlier check that could not eject it.
            try await unmount(MountedVolume(uuid: partition.uuid, url: point, mountedByXeBar: true))
            now = try await Self.current(partition).1
        }
        if let path = now.mountPoint {
            if writable, try Self.isReadOnly(path) { throw XeBarError.tool("The partition is already mounted read-only. Eject it in Finder and try again.") }
            return MountedVolume(uuid: partition.uuid, url: URL(fileURLWithPath: path), mountedByXeBar: false)
        }
        guard partition.uuid.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { throw XeBarError.unsafePath(partition.uuid) }
        try SafeFiles.makeDirectory(mounts, mode: 0o700)
        try SafeFiles.makeDirectory(point, mode: 0o700)
        try await Tool.diskutil.run(["mount"] + (writable ? [] : ["readOnly"]) + ["-mountPoint", point.path, partition.device], timeout: 180)
        let volume = MountedVolume(uuid: partition.uuid, url: point, mountedByXeBar: true)
        do {
            let (_, after) = try await Self.current(partition)
            guard after.mountPoint.map({ URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }) == point.resolvingSymlinksInPath().path else { throw XeBarError.targetChanged("The partition was mounted somewhere else.") }
            if writable, try Self.isReadOnly(point.path) { throw XeBarError.tool("The partition could not be opened for writing.") }
            return volume
        } catch { try? await unmount(volume); throw error }
    }

    public func unmount(_ volume: MountedVolume) async throws {
        SafeFiles.syncDirectory(volume.url)
        sync()
        guard volume.mountedByXeBar else { return }
        // Indexing can hold a new volume for a moment.
        for delay in [2, 5, 10, 0] {
            do { try await Tool.diskutil.run(["unmount", volume.url.path]); break } catch {
                if delay == 0 { throw error }
                try await Task.sleep(for: .seconds(delay))
            }
        }
        rmdir(volume.url.path)
    }

    /// Mounts at the usual place in /Volumes so that Finder can show it.
    public func reveal(_ partition: DiskPartition) async throws -> MountedVolume {
        let (_, now) = try await Self.current(partition)
        if let path = now.mountPoint { return MountedVolume(uuid: partition.uuid, url: URL(fileURLWithPath: path), mountedByXeBar: false) }
        try await Tool.diskutil.run(["mount", partition.device])
        guard let path = try await Self.current(partition).1.mountPoint else { throw XeBarError.tool("The partition could not be mounted.") }
        return MountedVolume(uuid: partition.uuid, url: URL(fileURLWithPath: path), mountedByXeBar: true)
    }
}

/// For the unprivileged app: looks at partitions that are already mounted and never mounts anything.
public struct MountedOnlyVolumes: EFIVolumeManaging {
    public init() {}
    public func mount(_ partition: DiskPartition, writable: Bool) async throws -> MountedVolume {
        guard !writable, let path = partition.mountPoint else { throw XeBarError.unsupported("The helper is needed to read this partition.") }
        return MountedVolume(uuid: partition.uuid, url: URL(fileURLWithPath: path), mountedByXeBar: false)
    }
    public func unmount(_ volume: MountedVolume) async throws {}
}

public struct LiveInstaller: GraphicsInstalling {
    public init() {}

    public func install(package: URL) async throws {
        guard geteuid() == 0 else { throw XeBarError.unauthorized }
        let r = try await Tool.launch(URL(fileURLWithPath: Tool.installer.rawValue), ["-pkg", package.path, "-target", "/", "-verboseR"], timeout: 1500)
        guard r.status == 0 else { throw XeBarError.installer((r.text + r.errorText).split(separator: "\n").suffix(4).joined(separator: " ")) }
    }

    /// Same collection build that the WhateverXe Graphics package performs after installing its files.
    public func rebuildAuxiliaryCollection() async throws {
        guard geteuid() == 0 else { throw XeBarError.unauthorized }
        let collections = URL(fileURLWithPath: "/Library/KernelCollections"), extensions = URL(fileURLWithPath: "/Library/Extensions")
        try SafeFiles.makeDirectory(collections)
        let work = collections.appendingPathComponent(".XeBar-\(UUID().uuidString)")
        try SafeFiles.makeDirectory(work, mode: 0o700)
        defer { try? SafeFiles.remove(work) }
        let output = work.appendingPathComponent("AuxiliaryKernelExtensions.kc")
        var arguments = ["create", "-n", "aux", "-x", "-z", "-V", "release", "-r", extensions.path, "--allow-missing-kdk"]
        for name in try FileManager.default.contentsOfDirectory(atPath: extensions.path).sorted() where name.hasSuffix(".kext") { arguments += ["-p", extensions.appendingPathComponent(name).path] }
        arguments += ["-B", "/System/Library/KernelCollections/BootKernelExtensions.kc", "-S", "/System/Library/KernelCollections/SystemKernelExtensions.kc", "-A", output.path, "--no-authentication"]
        try await Tool.kmutil.run(arguments, timeout: 900)
        guard SafeFiles.exists(output) else { throw XeBarError.tool("The auxiliary kernel collection was not created.") }
        chmod(output.path, 0o644)
        try SafeFiles.rename(output, collections.appendingPathComponent("AuxiliaryKernelExtensions.kc"))
    }
}

/// Runs the digest-checked ocvalidate that belongs to the installed OpenCore version.
public struct LiveValidator: ConfigValidating {
    let store: URL
    public init(store: URL) { self.store = store }
    public func issues(config: URL, validator: URL) async throws -> [String] {
        guard validator.path.hasPrefix(store.path + "/Work/") else { throw XeBarError.unsafePath(validator.lastPathComponent) }
        chmod(validator.path, 0o700)
        let r = try await Tool.launch(validator, [config.path], timeout: 60)
        return OCValidate.issues(output: r.text, status: r.status)
    }
}
