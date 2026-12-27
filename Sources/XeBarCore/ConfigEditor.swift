import Foundation

public enum ConfigEdit: Codable, Equatable, Sendable {
    /// Adds or updates a Kernel > Add entry, then places it directly after `after` when given.
    case setKext(bundlePath: String, executablePath: String, minKernel: String, maxKernel: String, after: String?)
    case removeKext(bundlePath: String)
    case moveFirst(bundlePath: String)
    case setBootArguments(String)

    public var summary: String {
        switch self {
        case .setKext(let p, _, let low, let high, let after):
            return "Load \(p)\(after.map { " directly after \($0)" } ?? "") for Darwin \(low) through \(high)"
        case .removeKext(let p): return "Stop loading \(p). The file stays on the disk"
        case .moveFirst(let p): return "Load \(p) before the extensions that depend on it"
        case .setBootArguments(let a): return "Set the startup arguments to “\(a)”"
        }
    }
}

public enum ConfigEditor {
    static let add = ["Kernel", "Add"]

    public static func apply(_ edits: [ConfigEdit], to config: PlistValue) throws -> PlistValue {
        var config = config
        for edit in edits {
            var list = config[path: add]?.array ?? []
            func index(_ path: String) -> Int? {
                list.firstIndex { $0["BundlePath"]?.string == path && $0["Enabled"]?.bool == true } ?? list.firstIndex { $0["BundlePath"]?.string == path }
            }
            switch edit {
            case .setKext(let path, let executable, let low, let high, let after):
                try SafeFiles.relative(path)
                var entry: PlistValue
                var position: Int
                if let i = index(path) { entry = list.remove(at: i); position = i } else {
                    entry = .dictionary(["Arch": .string("Any"), "Comment": .string("Added by XeBar")]); position = list.count
                }
                entry["BundlePath"] = .string(path)
                entry["ExecutablePath"] = .string(executable)
                entry["PlistPath"] = .string("Contents/Info.plist")
                entry["MinKernel"] = .string(low)
                entry["MaxKernel"] = .string(high)
                entry["Enabled"] = .bool(true)
                if let after {
                    guard let a = index(after) else { throw XeBarError.invalidPlist("\(after) is missing from the OpenCore kext list") }
                    position = a + 1
                }
                list.insert(entry, at: min(position, list.count))
            case .removeKext(let path):
                guard list.contains(where: { $0["BundlePath"]?.string == path }) else { throw XeBarError.invalidPlist("\(path) is missing from the OpenCore kext list") }
                list.removeAll { $0["BundlePath"]?.string == path }
            case .moveFirst(let path):
                guard let i = index(path) else { throw XeBarError.invalidPlist("\(path) is missing from the OpenCore kext list") }
                list.insert(list.remove(at: i), at: 0)
            case .setBootArguments(let arguments):
                let guid = EFIInventory.appleNVRAM
                config[path: ["NVRAM", "Add", guid, "boot-args"]] = .string(arguments)
                // OpenCore does not replace an existing variable unless it is also listed under Delete.
                var deleted = config[path: ["NVRAM", "Delete", guid]]?.array ?? []
                if !deleted.contains(.string("boot-args")) { deleted.append(.string("boot-args")) }
                config[path: ["NVRAM", "Delete", guid]] = .array(deleted)
                continue
            }
            config[path: add] = .array(list)
        }
        return config
    }

    /// Structural rules that must hold for any configuration XeBar writes or keeps.
    public static func problems(in inventory: EFIInventory, kernel: String, anchorKey: String) -> [String] {
        let active = inventory.entries.filter { $0.isActive(kernel: kernel) }
        var out: [String] = []
        for e in active where e.files == nil { out.append("\(e.bundlePath) is enabled in OpenCore but missing or unreadable on the disk.") }
        for e in active where !e.executablePath.isEmpty && e.files != nil && e.files?[e.executablePath] == nil { out.append("\(e.bundlePath) has a wrong executable path.") }
        let ids = active.compactMap(\.bundleID)
        for id in Set(ids) where ids.filter({ $0 == id }).count > 1 { out.append("\(id) is enabled more than once.") }
        func position(_ c: Component) -> Int? { active.first { $0.bundleID == c.bundleID }?.index }
        if let lilu = position(.lilu) {
            for e in active where e.dependsOnLilu && e.index < lilu { out.append("\(e.bundlePath) loads before Lilu.") }
        } else if active.contains(where: \.dependsOnLilu) { out.append("Lilu is not enabled.") }
        let injectors = active.filter { $0.anchorKeys.contains(anchorKey) }
        if injectors.count > 1 { out.append("More than one trust injector is enabled for the same signer.") }
        if let injector = injectors.first {
            if !injector.executablePath.isEmpty { out.append("The trust injector must not declare an executable.") }
            if let anchor = position(.amfiAnchor) { if injector.index < anchor { out.append("The trust injector loads before AMFIAnchor.") } }
            else { out.append("The trust injector is enabled without AMFIAnchor.") }
            if let pass = position(.amfiPass), pass < injector.index { out.append("AMFIPass loads before the trust injector.") }
        }
        if active.contains(where: { $0.bundleID == "as.vit9696.WhateverGreen" }), position(.whateverXe) != nil {
            out.append("WhateverGreen and WhateverXe are both enabled.")
        }
        return out.sorted()
    }

    /// Reverts only what an update changed. Unrelated edits made since then survive.
    public static func revert(current: PlistValue, before: PlistValue, after: PlistValue, managed: Set<String>) throws -> (PlistValue, conflicts: [String]) {
        var result = current, conflicts: [String] = []
        func isManaged(_ v: PlistValue) -> Bool { managed.contains(v["BundlePath"]?.string ?? "") }
        func list(_ p: PlistValue) -> [PlistValue] { p[path: add]?.array ?? [] }
        if list(current).filter(isManaged) != list(after).filter(isManaged) {
            conflicts.append("The graphics extension entries were edited after the update. The backed-up entries were restored.")
        }
        var merged = list(current).filter { !isManaged($0) }
        let old = list(before)
        for (i, entry) in old.enumerated() where isManaged(entry) {
            // Re-insert after the nearest preceding entry that still exists.
            let previous = old[..<i].reversed().first { p in merged.contains { $0["BundlePath"] == p["BundlePath"] } }
            let at = previous.flatMap { p in merged.firstIndex { $0["BundlePath"] == p["BundlePath"] } }.map { $0 + 1 } ?? 0
            merged.insert(entry, at: at)
        }
        result[path: add] = .array(merged)
        let guid = EFIInventory.appleNVRAM, args = ["NVRAM", "Add", guid, "boot-args"], deleted = ["NVRAM", "Delete", guid]
        if before[path: args] != after[path: args] {
            if current[path: args] == after[path: args] { result[path: args] = before[path: args] }
            else { conflicts.append("The startup arguments were edited after the update and were left alone.") }
        }
        if before[path: deleted] != after[path: deleted], current[path: deleted] == after[path: deleted] { result[path: deleted] = before[path: deleted] }
        return (result, conflicts)
    }
}
