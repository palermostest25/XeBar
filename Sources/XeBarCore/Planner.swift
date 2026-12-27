import Foundation

public struct Blocker: Codable, Equatable, Sendable, Identifiable {
    public enum Code: String, Codable, Sendable {
        case hardware, operatingSystem, helper, bootDisk, catalogExpired, vault, configuration, amfiDisabled, sip
        case legacyTrustUnknown, systemPatches, newerThanReviewed, power, osUpdatePending, recovery, space
        case missingRollback, validatorUnavailable, restartFirst, unsignedBuild, notInstalled
    }
    public var code: Code
    public var reason: String
    public var next: String
    public var id: String { code.rawValue + reason }
    public init(_ code: Code, _ reason: String, next: String) { self.code = code; self.reason = reason; self.next = next }
}

public struct ComponentChange: Codable, Equatable, Sendable, Identifiable {
    public enum Action: String, Codable, Sendable { case update, add, remove, repair }
    public var component: Component
    public var action: Action
    public var from: String?
    public var to: Version?
    /// Bundle folder under EFI/OC/Kexts for kernel extensions.
    public var bundlePath: String?
    public var payloadSHA256: String?
    public var id: String { component.rawValue + action.rawValue }
}

public struct UpdatePlan: Codable, Equatable, Sendable {
    public var stackID: String
    public var catalogSequence: Int
    public var osBuild: String
    public var systemVolumeUUID: String?
    public var targetUUID: String
    public var configSHA256: String
    public var beforeDigests: [String: String]
    public var changes: [ComponentChange]
    public var configEdits: [ConfigEdit]
    public var validatorVersion: Version?
    public var trustApproval: TrustAnchor?
    public var graphics: Version
    public var whateverXe: Version

    public var touchesEFI: Bool { !configEdits.isEmpty || changes.contains { $0.component != .graphics } }
    public var touchesGraphics: Bool { changes.contains { $0.component == .graphics } }
    public var isMigration: Bool { trustApproval != nil || changes.contains { $0.action == .remove } }

    /// What the owner approved. The helper recomputes it before writing.
    public var digest: String {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return SafeFiles.sha256((try? e.encode(self)) ?? Data())
    }

    public func payloads(in catalog: Catalog) -> [CatalogRelease] {
        var list = changes.compactMap { c in c.payloadSHA256.flatMap { sha in catalog.releases.first { $0.sha256 == sha } } }
        if let v = validatorVersion, let oc = catalog.openCore.first(where: { $0.version == v }) { list.append(oc.archive) }
        return list
    }
}

public struct Assessment: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case upToDate, updateAvailable, reviewMigration, restartRequired, blocked }
    public var status: Status
    public var plan: UpdatePlan?
    public var blockers: [Blocker]
    public var notes: [String]
    public var stack: CompatibleStack?
}

public enum Planner {
    static let anchorKernel = (low: "20.0.0", high: "25.99.99")

    public static func assess(host: HostSnapshot, efi: EFIInventory?, efiProblem: Blocker? = nil, graphics: GraphicsState, catalog: Catalog, now: Date = Date()) -> Assessment {
        var blockers: [Blocker] = [], notes: [String] = []
        func block(_ code: Blocker.Code, _ reason: String, _ next: String) { blockers.append(Blocker(code, reason, next: next)) }

        guard let stack = selectStack(host: host, catalog: catalog, block: block) else {
            return Assessment(status: .blocked, plan: nil, blockers: blockers, notes: notes, stack: nil)
        }
        if now > catalog.expiresAt { block(.catalogExpired, "The reviewed compatibility information is out of date.", "Connect to the internet and choose Check Now.") }
        if !host.legacySystemPatches.isEmpty {
            block(.systemPatches, "An older graphics patch is still installed in the macOS system volume (\(host.legacySystemPatches.joined(separator: ", "))).",
                  "Remove it with the tool that installed it, restart, then check again.")
        }
        if let sip = host.sip {
            if sip & stack.requiredSIP != stack.requiredSIP {
                block(.sip, String(format: "System Integrity Protection is set to 0x%X, but the graphics package needs the bits in 0x%X. XeBar never changes this setting itself.", sip, stack.requiredSIP),
                      "Set csr-active-config in OpenCore as described in the WhateverXe instructions, restart, then check again.")
            }
        } else { block(.sip, "The System Integrity Protection setting could not be read.", "Choose Check Now. If it stays unknown, export diagnostics.") }

        guard let efi else {
            blockers.append(efiProblem ?? Blocker(.bootDisk, "The OpenCore boot partition has not been inspected.", next: "Finish setup, then check again."))
            return Assessment(status: .blocked, plan: nil, blockers: blockers, notes: notes, stack: stack)
        }
        if let configSIP = efi.configSIP, configSIP & stack.requiredSIP != stack.requiredSIP, host.sip.map({ $0 & stack.requiredSIP == stack.requiredSIP }) ?? false {
            block(.sip, String(format: "OpenCore will set System Integrity Protection to 0x%X at the next start, which the graphics package cannot use.", configSIP), "Correct csr-active-config in OpenCore, restart, then check again.")
        }
        if host.osUpdatePending == true { block(.osUpdatePending, "A macOS update is waiting to be installed.", "Finish the macOS update and restart first.") }
        if host.onACPower == false { block(.power, "This computer is running on battery power.", "Connect it to mains power.") }
        if host.recoveryAvailable == false { block(.recovery, "macOS Recovery was not found on the startup disk.", "Restore macOS Recovery or prepare a macOS installer before updating.") }
        if host.recoveryAvailable == nil { notes.append("macOS Recovery could not be checked.") }

        let kernel = host.kernelVersion
        // WhateverXe and its place in OpenCore.
        guard let wex = efi.active(.whateverXe, kernel: kernel).first, let wexVersion = wex.version.flatMap(Version.init) else {
            block(.notInstalled, "WhateverXe is not set up in this OpenCore installation. XeBar updates an existing setup and does not create a new one.", "Follow the WhateverXe installation instructions, restart, then check again.")
            return Assessment(status: .blocked, plan: nil, blockers: blockers, notes: notes, stack: stack)
        }
        let anchorKey = catalog.trustAnchor.spkiSHA256
        // Kext order and duplicate injectors are repairable; every other structural problem stops the update.
        let existing = ConfigEditor.problems(in: efi, kernel: kernel, anchorKey: anchorKey).filter { !$0.contains("before Lilu") }
        if !existing.isEmpty { block(.configuration, existing.joined(separator: " "), "Correct the OpenCore configuration, then check again. You can still make a backup.") }

        var changes: [ComponentChange] = [], edits: [ConfigEdit] = []
        func kext(_ component: Component, _ version: Version, entry: KextEntry?, variant: String? = nil) {
            guard let release = catalog.release(component, version, variant: variant) else {
                block(.newerThanReviewed, "No reviewed \(component.title) \(version) download is available.", "Choose Check Now later."); return
            }
            changes.append(ComponentChange(component: component, action: entry == nil ? .add : .update, from: entry?.version, to: version,
                                           bundlePath: entry?.bundlePath ?? "\(component.title).kext", payloadSHA256: release.sha256))
        }

        // Lilu: only touched when it is too old for the stack.
        let lilu = efi.active(.lilu, kernel: kernel).first
        if let entry = lilu, let version = entry.version.flatMap(Version.init) {
            if version < stack.minimumLilu { kext(.lilu, stack.lilu, entry: entry) }
            let early = efi.entries.contains { $0.isActive(kernel: kernel) && $0.dependsOnLilu && $0.index < entry.index }
            if early { edits.append(.moveFirst(bundlePath: entry.bundlePath)) }
        }

        // WhateverXe and Graphics move together or not at all.
        if wexVersion > stack.whateverXe || (graphics.receiptVersion ?? stack.graphics) > stack.graphics {
            let installed = "WhateverXe \(wexVersion) with Graphics \(graphics.receiptVersion?.description ?? "unknown")"
            block(.newerThanReviewed, "\(installed) is newer than the newest reviewed combination (\(stack.whateverXe) with \(stack.graphics)). XeBar does not downgrade a working setup.", "Nothing to do. XeBar will offer updates once a newer combination has been reviewed.")
        }
        if wexVersion < stack.whateverXe { kext(.whateverXe, stack.whateverXe, entry: wex) }
        else if wexVersion == stack.whateverXe, wex.files.flatMap({ catalog.identify(.whateverXe, files: $0) }) == nil {
            notes.append("The installed WhateverXe \(wexVersion) is not the official release build. It was left alone.")
        }

        // Boot arguments that will be in effect after the next restart.
        let live = host.bootArgs ?? ""
        let next = (efi.configReplacesBootArgs || live.isEmpty) ? (efi.configBootArgs ?? live) : live
        var arguments = next.split(separator: " ").map(String.init)
        let disablesAMFI = arguments.contains { $0.hasPrefix("amfi_get_out_of_my_way=") && !$0.hasSuffix("=0") || $0.hasPrefix("amfi=") && $0 != "amfi=0" }
        if disablesAMFI { block(.amfiDisabled, "A startup argument weakens AMFI, the macOS code-signing service. The current drivers need AMFI left on.", "Remove the amfi= startup argument from OpenCore, restart, then check again.") }

        trust(host: host, efi: efi, catalog: catalog, stack: stack, lilu: lilu, record: { changes.append($0) }, edits: &edits, arguments: &arguments, notes: &notes, block: block, kext: kext)

        for required in stack.requiredBootArgs where !arguments.contains(required) { arguments.append(required) }
        let wanted = arguments.joined(separator: " ")
        if wanted != next.split(separator: " ").joined(separator: " ") { edits.append(.setBootArguments(wanted)) }

        // Graphics package.
        let graphicsCurrent = graphics.receiptVersion == stack.graphics && graphics.verifiedVersion == stack.graphics
        if !graphicsCurrent, let release = catalog.release(.graphics, stack.graphics) {
            changes.append(ComponentChange(component: .graphics, action: graphics.receiptVersion == stack.graphics ? .repair : graphics.isPresent ? .update : .add,
                                           from: graphics.receiptVersion?.description, to: stack.graphics, bundlePath: nil, payloadSHA256: release.sha256))
            if graphics.receiptsDisagree { notes.append("The two Graphics receipts report different versions, so the installed version is unknown.") }
            if graphics.receiptVersion != nil, graphics.verifiedVersion != graphics.receiptVersion {
                notes.append("The installed Graphics files do not match the package named in their receipt.")
                // Files are incomplete: a copy of them alone cannot restore a working driver.
                let known = graphics.receiptVersion.flatMap { catalog.release(.graphics, $0) }
                if !graphics.isPresent || (known.map { k in !k.files.keys.allSatisfy { graphics.files[$0] != nil } } ?? false) {
                    block(.missingRollback, "The installed Graphics files are incomplete, so a working copy cannot be backed up.", "Reinstall your current Graphics package from its official release page, restart, then check again.")
                }
            }
        }

        // Changing config.plist needs the validator that belongs to this exact OpenCore build.
        var validator: Version?
        if !edits.isEmpty {
            if let v = efi.openCoreVersion { validator = v }
            else { block(.validatorUnavailable, "OpenCore's configuration must change, but this OpenCore build is not a known official release, so the change cannot be validated.", "Update OpenCore to a recent official release, restart, then check again.") }
        }
        if efi.vaulted, !edits.isEmpty || changes.contains(where: { $0.component != .graphics }) {
            block(.vault, "OpenCore's vault protection is on. Changing any file would stop this computer from starting.", "Set Misc > Security > Vault to Optional if you want XeBar to manage updates.")
        }

        let extra = changes.filter { $0.component != .graphics }.compactMap { c in catalog.releases.first { $0.sha256 == c.payloadSHA256 }?.size }.reduce(0, +) * 3 + (4 << 20)
        if changes.contains(where: { $0.component != .graphics }), efi.freeBytes < extra {
            block(.space, "The EFI partition has \(ByteCountFormatter.string(fromByteCount: efi.freeBytes, countStyle: .file)) free. The update needs \(ByteCountFormatter.string(fromByteCount: extra, countStyle: .file)).", "Remove files you no longer need from the EFI partition.")
        }

        if changes.isEmpty && edits.isEmpty {
            if let loaded = host.loadedVersion(.whateverXe), loaded != wexVersion {
                return Assessment(status: .restartRequired, plan: nil, blockers: blockers, notes: notes + ["WhateverXe \(wexVersion) is on the boot disk, but \(loaded) is running."], stack: stack)
            }
            return Assessment(status: blockers.isEmpty ? .upToDate : .blocked, plan: nil, blockers: blockers, notes: notes, stack: stack)
        }
        if !changes.contains(where: { $0.component == .whateverXe }), let loaded = host.loadedVersion(.whateverXe), loaded != wexVersion {
            block(.restartFirst, "WhateverXe \(wexVersion) is on the boot disk, but \(loaded) is running.", "Restart, then check again.")
        }
        changes.sort { $0.component < $1.component }
        var before: [String: String] = [:]
        for c in changes { if let p = c.bundlePath { before[p] = efi.entries.first { $0.bundlePath == p }?.files.map(SafeFiles.digest(of:)) } }
        let addsTrust = changes.contains { $0.component == .amfiAnchorInjector }
        let plan = UpdatePlan(stackID: stack.id, catalogSequence: catalog.sequence, osBuild: host.osBuild, systemVolumeUUID: host.systemVolumeUUID,
                              targetUUID: efi.partitionUUID, configSHA256: efi.configSHA256, beforeDigests: before, changes: changes, configEdits: edits,
                              validatorVersion: validator, trustApproval: addsTrust ? catalog.trustAnchor : nil, graphics: stack.graphics, whateverXe: max(stack.whateverXe, wexVersion))
        let status: Assessment.Status = !blockers.isEmpty ? .blocked : plan.isMigration ? .reviewMigration : .updateAvailable
        return Assessment(status: status, plan: plan, blockers: blockers, notes: notes, stack: stack)
    }

    private static func selectStack(host: HostSnapshot, catalog: Catalog, block: (Blocker.Code, String, String) -> Void) -> CompatibleStack? {
        let newest = catalog.stacks.sorted { ($0.whateverXe, $0.graphics) > ($1.whateverXe, $1.graphics) }
        let inspect = "You can still inspect this computer and save diagnostics."
        guard host.architecture == "x86_64" else { block(.hardware, "This Mac has Apple silicon. XeBar can only update supported Intel computers that start with OpenCore.", inspect); return nil }
        let cpu = newest.filter { s in s.cpuBrands.contains { host.cpuBrand.contains($0) } }
        guard !cpu.isEmpty else { block(.hardware, "This processor (\(host.cpuBrand)) is not on the reviewed hardware list.", inspect); return nil }
        guard let gpu = host.intelGPU else { block(.hardware, "No Intel graphics processor was found.", inspect); return nil }
        let matching = cpu.filter { $0.gpuIDs.contains(gpu.deviceID) }
        guard !matching.isEmpty else { block(.hardware, "This graphics processor (0x\(gpu.deviceID)) is not on the reviewed hardware list.", inspect); return nil }
        guard let version = Version(host.osVersion), let stack = matching.first(where: { $0.os.contains(version) }) else {
            block(.operatingSystem, "macOS \(host.osVersion) is not covered by a reviewed combination.", "Wait for a reviewed update, or use a supported macOS version."); return nil
        }
        return stack
    }

    /// Decides how the Graphics signatures are trusted, and plans the move away from the modified AMFIPass.
    private static func trust(host: HostSnapshot, efi: EFIInventory, catalog: Catalog, stack: CompatibleStack, lilu: KextEntry?, record: (ComponentChange) -> Void, edits: inout [ConfigEdit],
                              arguments: inout [String], notes: inout [String], block: (Blocker.Code, String, String) -> Void, kext: (Component, Version, KextEntry?, String?) -> Void) {
        let kernel = host.kernelVersion, key = catalog.trustAnchor.spkiSHA256
        let pass = efi.active(.amfiPass, kernel: kernel).first
        let identity = pass?.files.flatMap { catalog.identify(.amfiPass, files: $0) }
        if let pass, identity == nil {
            block(.legacyTrustUnknown, "AMFIPass \(pass.version ?? "") is installed, but its contents match neither the official build nor the modified graphics build. Version numbers alone cannot tell them apart.",
                  "Nothing was changed. Save a backup and diagnostics, then replace AMFIPass with a build from its official source.")
            return
        }
        let needsStock = host.oclpPatched != false
        if identity?.variant == "mod" {
            if host.oclpPatched == nil {
                block(.systemPatches, "XeBar could not tell whether OpenCore Legacy Patcher changes are installed, so it cannot decide whether AMFIPass is still needed.", "Choose Check Now. If this stays unknown, export diagnostics.")
                return
            }
            if needsStock { notes.append("OpenCore Legacy Patcher changes were found, so the official AMFIPass stays installed for them.") }
        }

        let anchor = efi.active(.amfiAnchor, kernel: kernel).first
        let injector = efi.entries.first { $0.isActive(kernel: kernel) && $0.anchorKeys.contains(key) }
        let anchorVersion = anchor?.version.flatMap(Version.init)
        if anchorVersion == nil || anchorVersion! < stack.amfiAnchor { kext(.amfiAnchor, stack.amfiAnchor, anchor, nil) }
        let injectorVersion = injector?.version.flatMap(Version.init)
        let canonical = injector?.bundleID == Component.amfiAnchorInjector.bundleID
        if injector == nil || !canonical || injectorVersion == nil || injectorVersion! < stack.amfiAnchorInjector {
            kext(.amfiAnchorInjector, stack.amfiAnchorInjector, canonical ? injector : nil, nil)
        }

        let liluPath = lilu?.bundlePath ?? "Lilu.kext"
        let anchorPath = anchor?.bundlePath ?? "AMFIAnchor.kext"
        let injectorPath = canonical ? injector!.bundlePath : "AMFIAnchorInjector.kext"
        if let injector, !canonical { edits.append(.removeKext(bundlePath: injector.bundlePath)) }
        let removesMod = identity?.variant == "mod"
        if removesMod, let pass {
            if !needsStock { record(ComponentChange(component: .amfiPass, action: .remove, from: "\(pass.version ?? "") modified", to: nil, bundlePath: nil, payloadSHA256: nil)) }
            edits.append(.removeKext(bundlePath: pass.bundlePath))
        }
        if anchor == nil || injector == nil || !canonical {
            edits.append(.setKext(bundlePath: anchorPath, executablePath: "Contents/MacOS/AMFIAnchor", minKernel: anchorKernel.low, maxKernel: anchorKernel.high, after: liluPath))
            edits.append(.setKext(bundlePath: injectorPath, executablePath: "", minKernel: anchorKernel.low, maxKernel: anchorKernel.high, after: anchorPath))
        }
        if let pass, needsStock || !removesMod {
            if removesMod { kext(.amfiPass, stackAMFIPass(catalog), pass, "stock") }
            if removesMod || anchor == nil || injector == nil {
                edits.append(.setKext(bundlePath: pass.bundlePath, executablePath: "Contents/MacOS/AMFIPass", minKernel: anchorKernel.low, maxKernel: anchorKernel.high, after: injectorPath))
            }
            if removesMod, host.osVersion.hasPrefix("26."), !arguments.contains("-amfipassbeta") { arguments.append("-amfipassbeta") }
        }
    }

    private static func stackAMFIPass(_ catalog: Catalog) -> Version {
        catalog.releases.filter { $0.component == .amfiPass && $0.variant == "stock" }.map(\.version).max() ?? Version("1.4.1")!
    }
}
