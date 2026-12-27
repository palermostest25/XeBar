import Foundation

public struct BackupManifest: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var createdAt: Date
    public var reason: String
    public var osVersion: String
    public var osBuild: String
    public var partitionUUID: String
    public var components: [String: String]
    public var receipts: [Receipt]
    public var configSHA256: String
    public var efi: [String: FileRecord]
    public var graphics: [String: FileRecord]
    /// Package receipts and preference files that belong to the graphics package.
    public var support: [String: FileRecord]
    public var graphicsVerified: Bool
    public var knownGood: Bool

    public var summary: String {
        [Component.whateverXe, .graphics].compactMap { c in components[c.rawValue].map { "\(c.title) \($0)" } }.joined(separator: " · ")
    }
    public var totalSize: Int64 { SafeFiles.size(efi) + SafeFiles.size(graphics) + SafeFiles.size(support) }
}

/// Complete, content-verified copies of the boot partition and the installed Graphics files.
public struct BackupStore: Sendable {
    public let root: URL
    static let receiptsPath = "private/var/db/receipts"
    static let preferencePath = "Library/Preferences/FeatureFlags/Domain/CoreMedia.plist"

    public init(root: URL) { self.root = root }

    public func folder(_ id: String) throws -> URL { try SafeFiles.resolve(id, in: root) }

    static func supportFiles(systemRoot: URL) throws -> [String: FileRecord] {
        var out: [String: FileRecord] = [:]
        let receipts = try SafeFiles.resolve(receiptsPath, in: systemRoot)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: receipts.path)) ?? [] where name.hasPrefix(GraphicsState.receiptPrefix) {
            out["\(receiptsPath)/\(name)"] = try SafeFiles.hash(receipts.appendingPathComponent(name))
        }
        let preference = try SafeFiles.resolve(preferencePath, in: systemRoot)
        if SafeFiles.exists(preference) { out[preferencePath] = try SafeFiles.hash(preference) }
        return out
    }

    public func create(reason: String, efiRoot: URL, inventory: EFIInventory, graphics: GraphicsState, host: HostSnapshot, systemRoot: URL, now: Date) throws -> BackupManifest {
        try SafeFiles.makeDirectory(root, mode: 0o750)
        // Whole seconds, always later than the newest backup, so the order is never ambiguous.
        var created = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
        if let newest = list().first?.createdAt, newest >= created { created = newest.addingTimeInterval(1) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let id = "\(formatter.string(from: created))-\(UUID().uuidString.prefix(4).lowercased())"
        let needed = inventory.usedBytes + SafeFiles.size(graphics.files) + (64 << 20), free = try SafeFiles.freeSpace(root)
        guard free > needed else { throw XeBarError.lowSpace(needed: needed, available: free) }
        let partial = root.appendingPathComponent(".partial-\(id)")
        try SafeFiles.makeDirectory(partial, mode: 0o750)
        do {
            let efi = try SafeFiles.copyTree(efiRoot, to: partial.appendingPathComponent("efi"), skipVolatile: true)
            guard efi[EFIInventory.configPath]?.sha256 == inventory.configSHA256 else { throw XeBarError.targetChanged("The configuration changed during the backup.") }
            let graphicsRoot = partial.appendingPathComponent("graphics")
            try SafeFiles.makeDirectory(graphicsRoot)
            try SafeFiles.copyFiles(graphics.files, from: systemRoot, to: graphicsRoot)
            let support = try Self.supportFiles(systemRoot: systemRoot), supportRoot = partial.appendingPathComponent("support")
            try SafeFiles.makeDirectory(supportRoot)
            try SafeFiles.copyFiles(support, from: systemRoot, to: supportRoot)
            var components: [String: String] = [:]
            for c in Component.allCases { if let v = inventory.active(c, kernel: host.kernelVersion).first?.version { components[c.rawValue] = v } }
            components[Component.graphics.rawValue] = graphics.receiptVersion?.description
            components[Component.openCore.rawValue] = inventory.openCoreVersion?.description
            let manifest = BackupManifest(id: id, createdAt: created, reason: reason,
                                          osVersion: host.osVersion, osBuild: host.osBuild, partitionUUID: inventory.partitionUUID, components: components,
                                          receipts: host.receipts.filter { $0.id.hasPrefix(GraphicsState.receiptPrefix) }, configSHA256: inventory.configSHA256,
                                          efi: efi, graphics: graphics.files, support: support,
                                          graphicsVerified: graphics.receiptVersion != nil && graphics.receiptVersion == graphics.verifiedVersion, knownGood: false)
            try Self.write(manifest, in: partial)
            try SafeFiles.writeAtomically(Data(RecoveryGuide.text(manifest).utf8), to: partial.appendingPathComponent("RECOVERY.txt"), mode: 0o644)
            try SafeFiles.rename(partial, root.appendingPathComponent(id))
            return try verify(id)
        } catch {
            try? SafeFiles.remove(partial)
            throw error
        }
    }

    static func write(_ manifest: BackupManifest, in folder: URL) throws {
        try SafeFiles.writeAtomically(try JSON.encoder.encode(manifest), to: folder.appendingPathComponent("manifest.json"), mode: 0o640)
    }

    public func load(_ id: String) throws -> BackupManifest {
        let data = try SafeFiles.read(folder(id).appendingPathComponent("manifest.json"))
        let manifest = try JSON.decoder.decode(BackupManifest.self, from: data)
        guard manifest.id == id else { throw XeBarError.backupTampered("Its identifier is wrong.") }
        return manifest
    }

    /// Re-reads every byte of a backup.
    @discardableResult
    public func verify(_ id: String) throws -> BackupManifest {
        let manifest = try load(id), base = try folder(id)
        for (name, expected) in [("efi", manifest.efi), ("graphics", manifest.graphics), ("support", manifest.support)] {
            let actual = try SafeFiles.inventory(base.appendingPathComponent(name))
            guard actual.mapValues(\.sha256) == expected.mapValues(\.sha256) else {
                let bad = Set(actual.keys).symmetricDifference(expected.keys).first ?? expected.first { actual[$0.key]?.sha256 != $0.value.sha256 }?.key ?? name
                throw XeBarError.backupTampered(bad)
            }
        }
        return manifest
    }

    public func list() -> [BackupManifest] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).filter { !$0.hasPrefix(".") }
            .compactMap { try? load($0) }.sorted { $0.createdAt > $1.createdAt }
    }

    public func markKnownGood(_ id: String) throws {
        var m = try load(id)
        m.knownGood = true
        try Self.write(m, in: folder(id))
    }

    /// Keeps the newest copies and always keeps the newest known-good one.
    public func prune(keep: Int = 8) throws {
        let all = list()
        guard all.count > keep, let good = all.first(where: \.knownGood) else { return }
        for old in all.dropFirst(keep) where old.id != good.id { try SafeFiles.remove(folder(old.id)) }
    }

    /// Puts back the exact Graphics files from a verified backup. Reverts itself if any step fails.
    public func restoreGraphics(_ manifest: BackupManifest, systemRoot: URL) throws {
        let source = try folder(manifest.id), work = systemRoot.appendingPathComponent("Library/.XeBar-restore-\(manifest.id)")
        try? SafeFiles.remove(work)
        let new = work.appendingPathComponent("new"), old = work.appendingPathComponent("old")
        try SafeFiles.makeDirectory(new)
        try SafeFiles.makeDirectory(old)
        try SafeFiles.copyFiles(manifest.graphics, from: source.appendingPathComponent("graphics"), to: new)
        var moved: [(live: URL, saved: URL?)] = []
        do {
            for (i, path) in GraphicsState.bundleRoots.enumerated() {
                let live = try SafeFiles.resolve(path, in: systemRoot), staged = new.appendingPathComponent(path), saved = old.appendingPathComponent("\(i)")
                let hadLive = SafeFiles.exists(live)
                if hadLive { try SafeFiles.rename(live, saved) }
                moved.append((live, hadLive ? saved : nil))
                if SafeFiles.exists(staged) {
                    try SafeFiles.makeDirectory(live.deletingLastPathComponent())
                    try SafeFiles.rename(staged, live)
                }
            }
        } catch {
            for item in moved.reversed() {
                try? SafeFiles.remove(item.live)
                if let saved = item.saved { try? SafeFiles.rename(saved, item.live) }
            }
            throw error
        }
        for (path, record) in manifest.graphics {
            guard try SafeFiles.hash(SafeFiles.resolve(path, in: systemRoot)).sha256 == record.sha256 else { throw XeBarError.digestMismatch(path) }
        }
        for path in try Self.supportFiles(systemRoot: systemRoot).keys where manifest.support[path] == nil {
            try SafeFiles.remove(SafeFiles.resolve(path, in: systemRoot))
        }
        for path in manifest.support.keys {
            let data = try SafeFiles.read(source.appendingPathComponent("support/\(path)")), target = try SafeFiles.resolve(path, in: systemRoot)
            try SafeFiles.makeDirectory(target.deletingLastPathComponent())
            try SafeFiles.writeAtomically(data, to: target, mode: 0o644)
        }
        try SafeFiles.remove(work)
    }
}

enum JSON {
    static let encoder: JSONEncoder = { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys, .prettyPrinted]; e.dateEncodingStrategy = .iso8601; return e }()
    static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()
}

public enum RecoveryGuide {
    public static func text(_ m: BackupManifest) -> String {
        let base = "/Volumes/Data/Library/Application Support/XeBar/Backups/\(m.id)"
        return """
        XeBar recovery guide
        Backup \(m.id) · \(m.summary)
        macOS \(m.osVersion) (\(m.osBuild)) · boot partition \(m.partitionUUID)

        Print this page or open it on another device before you restart.

        1. THE DESKTOP APPEARS
           Open XeBar, choose Backups & Restore, select this backup and choose Restore. Restart when asked.

        2. THE SCREEN STAYS BLACK, BUT YOU HAVE A XEBAR FALLBACK USB
           Hold the power button until the computer turns off. Connect the USB drive and turn the computer on.
           On a Dell, press F12 at the logo and choose the USB drive. Start macOS from the OpenCore menu.
           The fallback starts the earlier extensions. If the Graphics package had already been updated,
           continue with step 3 as well: a boot disk alone cannot restore files inside macOS.

        3. MACOS DOES NOT START AT ALL
           In the OpenCore menu press Space if needed and choose Recovery. Open Disk Utility, select your
           macOS Data volume and choose Mount. Then open Utilities > Terminal.
           Run "ls /Volumes" to see the exact volume name. The commands below assume it is called "Data".

           a. Put back the graphics files:
        \(graphicsCommands(m, base))

           b. Put back the boot partition. Run "diskutil info \(m.partitionUUID)" and check that it is the disk you
              expect. Then:
                diskutil mount \(m.partitionUUID)
                cp -R "\(base)/efi/EFI/OC/Kexts/" "/Volumes/EFI/EFI/OC/Kexts/"
                cp "\(base)/efi/EFI/OC/config.plist" "/Volumes/EFI/EFI/OC/config.plist"
              If the volume is not mounted at /Volumes/EFI, use the name shown by "diskutil info".

           c. The graphics extensions also live in a prebuilt collection. Restart, and if macOS reaches the desktop
              open XeBar and choose Restore for this backup so that the collection is rebuilt to match.
              If the display is still black, start in Safe Mode (hold Shift in the OpenCore menu), which skips
              the collection, and do the same there.

        Contents of this backup
           efi/       every file from the boot partition, including other systems' boot loaders
           graphics/  every installed Graphics file, laid out from the top of the disk
           support/   package receipts and the related preference file
           manifest.json  SHA-256 checksum of every file above
        """
    }

    private static func graphicsCommands(_ m: BackupManifest, _ base: String) -> String {
        let present = GraphicsState.bundleRoots.filter { r in m.graphics.keys.contains { $0.hasPrefix(r + "/") } }
        let removals = GraphicsState.bundleRoots.map { "        rm -rf \"/Volumes/Data/\($0)\"" }
        let copies = present.map { "        cp -R \"\(base)/graphics/\($0)\" \"/Volumes/Data/\($0)\"" }
        return (removals + copies + ["        chown -R 0:0 /Volumes/Data/Library/Extensions /Volumes/Data/Library/GPUBundles"]).joined(separator: "\n")
    }
}
