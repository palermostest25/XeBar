import Foundation

/// Pure parsers for macOS tool output, kept separate so they run against recorded fixtures.
public enum Parsers {
    /// `kmutil showloaded --list-only` rows end in `bundle.id (version) UUID <links>`.
    public static func loadedKexts(_ text: String) -> [String: LoadedKext] {
        let pattern = try! NSRegularExpression(pattern: #"\s([A-Za-z0-9_.\-]+) \(([^)]+)\)(?: ([0-9A-Fa-f\-]{36}))?"#)
        var result: [String: LoadedKext] = [:]
        for line in text.split(separator: "\n").map(String.init) {
            guard let m = pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { continue }
            func group(_ i: Int) -> String? { Range(m.range(at: i), in: line).map { String(line[$0]) } }
            if let id = group(1), let version = group(2), id.contains(".") { result[id] = LoadedKext(version: version, uuid: group(3)) }
        }
        return result
    }

    public static func receipt(_ data: Data) -> Receipt? {
        guard let p = try? PlistValue(data: data), let id = p["pkgid"]?.string, let version = p["pkg-version"]?.string else { return nil }
        return Receipt(id: id, version: version)
    }

    /// `diskutil list -plist` combined with an info lookup per partition.
    public static func partitionDevices(_ data: Data) throws -> [String] {
        let p = try PlistValue(data: data)
        let fat: Set<String> = ["EFI", "Microsoft Basic Data", "DOS_FAT_32", "DOS_FAT_16", "Windows_FAT_32", "Windows_FAT_16"]
        return (p["AllDisksAndPartitions"]?.array ?? []).flatMap { $0["Partitions"]?.array ?? [] }
            .filter { fat.contains($0["Content"]?.string ?? "") }.compactMap { $0["DeviceIdentifier"]?.string }
    }

    public static func partition(info data: Data, parent: Data?) throws -> DiskPartition? {
        let p = try PlistValue(data: data), disk = parent.flatMap { try? PlistValue(data: $0) }
        guard let device = p["DeviceIdentifier"]?.string,
              let uuid = p["DiskUUID"]?.string ?? p["VolumeUUID"]?.string else { return nil }
        let mount = p["MountPoint"]?.string
        return DiskPartition(uuid: uuid.uppercased(), device: device,
                             diskName: disk?["MediaName"]?.string ?? p["MediaName"]?.string ?? "Disk",
                             volumeName: p["VolumeName"]?.string, content: p["Content"]?.string ?? "",
                             size: p["Size"]?.int ?? p["TotalSize"]?.int ?? 0,
                             isExternal: !(p["Internal"]?.bool ?? true), mountPoint: mount?.isEmpty == false ? mount : nil)
    }

    /// GPT partition GUID inside a textual UEFI device path, e.g. `.../HD(1,GPT,GUID,0x28,0x64000)/...`.
    public static func partitionUUID(devicePath: String) -> String? {
        let pattern = try! NSRegularExpression(pattern: #"HD\(\d+,GPT,([0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12})"#)
        let matches = pattern.matches(in: devicePath, range: NSRange(devicePath.startIndex..., in: devicePath))
        guard matches.count == 1, let r = Range(matches[0].range(at: 1), in: devicePath) else { return nil }
        return devicePath[r].uppercased()
    }

    /// Partition GUID inside a binary EFI_LOAD_OPTION (Boot#### variable).
    public static func partitionUUID(loadOption data: Data) -> String? {
        let b = [UInt8](data)
        guard b.count > 8 else { return nil }
        let listLength = Int(b[4]) | Int(b[5]) << 8
        var i = 6
        while i + 1 < b.count, b[i] != 0 || b[i + 1] != 0 { i += 2 }
        i += 2
        let end = min(b.count, i + listLength)
        while i + 4 <= end {
            let length = Int(b[i + 2]) | Int(b[i + 3]) << 8
            guard length >= 4, i + length <= end else { return nil }
            // Media device path, hard drive node, GPT signature.
            if b[i] == 4, b[i + 1] == 1, length == 42, b[i + 41] == 2 {
                let g = Array(b[i + 24..<i + 40])
                let order = [3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15]
                let h = order.map { String(format: "%02X", g[$0]) }
                return [h[0..<4], h[4..<6], h[6..<8], h[8..<10], h[10..<16]].map { $0.joined() }.joined(separator: "-")
            }
            if b[i] == 0x7F { return nil }
            i += length
        }
        return nil
    }

    public static func nvramData(_ data: Data, name: String) -> Data? {
        guard let p = try? PlistValue(data: data) else { return nil }
        return p[name]?.dataValue ?? p[name]?.string.map { Data($0.utf8) }
    }

    public static func text(_ data: Data?) -> String? {
        data.map { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    public static func littleEndian(_ data: Data?) -> UInt32? {
        guard let data, (1...4).contains(data.count) else { return nil }
        return data.reversed().reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// `ioreg -a -r -c IOPCIDevice -k class-code -l` style output: keeps display controllers only.
    public static func gpus(ioreg data: Data) -> [GPU] {
        guard let root = try? PlistValue(data: data) else { return [] }
        var result: [GPU] = []
        func visit(_ v: PlistValue) {
            if let list = v.array { list.forEach(visit); return }
            guard v.dictionary != nil else { return }
            if let cls = littleEndian(v["class-code"]?.dataValue), cls >> 16 == 0x03,
               let vendor = littleEndian(v["vendor-id"]?.dataValue), let device = littleEndian(v["device-id"]?.dataValue) {
                let gpu = GPU(vendorID: String(format: "%04x", vendor & 0xFFFF), deviceID: String(format: "%04x", device & 0xFFFF),
                              name: text(v["model"]?.dataValue) ?? v["model"]?.string ?? "Display controller")
                if !result.contains(where: { $0.vendorID == gpu.vendorID && $0.deviceID == gpu.deviceID }) { result.append(gpu) }
            }
            v["IORegistryEntryChildren"].map(visit)
        }
        visit(root)
        return result
    }

    /// Adds the names and Metal support reported by System Information.
    public static func merge(displays json: Data, into gpus: [GPU]) -> [GPU] {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let items = root["SPDisplaysDataType"] as? [[String: Any]] else { return gpus }
        return gpus.map { gpu in
            var gpu = gpu
            for item in items {
                let id = (item["spdisplays_device-id"] as? String)?.lowercased().replacingOccurrences(of: "0x", with: "")
                guard id == gpu.deviceID else { continue }
                if let name = item["sppci_model"] as? String { gpu.name = name }
                gpu.metal = item.keys.contains { $0.lowercased().contains("mtlgpufamily") || $0.lowercased().contains("metal") }
            }
            return gpu
        }
    }

    public static func anchorStatus(ioreg data: Data) -> AnchorStatus? {
        guard let entry = (try? PlistValue(data: data))?.array?.first, let status = entry["InstallStatus"]?.int else { return nil }
        let anchors = entry["LoadedAnchors"]
        var ids = anchors?.dictionary.map { Array($0.keys) } ?? []
        for item in anchors?.array ?? [] {
            if let id = item["Identifier"]?.string { ids.append(id) }
        }
        return AnchorStatus(installStatus: Int(status), loadedAnchors: ids.sorted())
    }
}
