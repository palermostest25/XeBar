import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public protocol HostProbing: Sendable { func snapshot() async throws -> HostSnapshot }

public struct MountedVolume: Sendable, Equatable {
    public var uuid: String
    public var url: URL
    public var mountedByXeBar: Bool
    public init(uuid: String, url: URL, mountedByXeBar: Bool) { self.uuid = uuid; self.url = url; self.mountedByXeBar = mountedByXeBar }
}

public protocol EFIVolumeManaging: Sendable {
    func mount(_ partition: DiskPartition, writable: Bool) async throws -> MountedVolume
    func unmount(_ volume: MountedVolume) async throws
}

public protocol GraphicsInstalling: Sendable {
    func install(package: URL) async throws
    func rebuildAuxiliaryCollection() async throws
}

public protocol ConfigValidating: Sendable {
    /// Returns every issue OpenCore's own validator reports.
    func issues(config: URL, validator: URL) async throws -> [String]
}

public enum OCValidate {
    /// Splits the report into issues. A failing status without any issue is reported as one, never ignored.
    public static func issues(output: String, status: Int32) -> [String] {
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter {
            !$0.isEmpty && !$0.hasPrefix("NOTE:") && !$0.hasPrefix("Completed validating") && $0.range(of: #"^Check\w+ returns \d+ errors?!$"#, options: .regularExpression) == nil
        }
        if status == 0 { return [] }
        return lines.isEmpty ? ["ocvalidate stopped with status \(status)"] : lines
    }
}

/// Tests throw this from a checkpoint to model losing power: no cleanup or rollback code may run.
protocol AbruptStop: Error {}

public struct MetalReport: Codable, Equatable, Sendable {
    public var deviceName: String
    public var isIntel: Bool
    public var workloadPassed: Bool
    public var detail: String
    public init(deviceName: String, isIntel: Bool, workloadPassed: Bool, detail: String) {
        self.deviceName = deviceName; self.isIntel = isIntel; self.workloadPassed = workloadPassed; self.detail = detail
    }
}

public struct Inspection: Codable, Equatable, Sendable {
    public var host: HostSnapshot
    public var candidates: [EFICandidate]
    public var targetUUID: String?
    public var evidence: BootEvidence?
    public var selectionReason: String?
    public var graphics: GraphicsState
    public var assessment: Assessment
    public var journal: Journal?
    public var backups: [BackupManifest]
    public var restartPending: Bool
    public var installed: EFIInventory? { candidates.first { $0.partition.uuid == targetUUID }?.inventory }
}

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ v: Bool) { lock.lock(); value = v; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

/// Serial transaction engine. Runs inside the privileged helper; every dependency that touches
/// the machine is injected so the same code runs against temporary folders in tests.
public actor UpdateEngine {
    public struct Dependencies: Sendable {
        public var probe: HostProbing
        public var volumes: EFIVolumeManaging
        public var installer: GraphicsInstalling
        public var validator: ConfigValidating
        public init(probe: HostProbing, volumes: EFIVolumeManaging, installer: GraphicsInstalling, validator: ConfigValidating) {
            self.probe = probe; self.volumes = volumes; self.installer = installer; self.validator = validator
        }
    }

    let layout: StoreLayout
    let systemRoot: URL
    let catalogs: CatalogStore
    let deps: Dependencies
    let now: @Sendable () -> Date
    let backups: BackupStore
    var checkpoint: @Sendable (String) throws -> Void = { _ in }
    private var running = false
    private nonisolated let cancelFlag = CancelFlag()

    public init(store: URL, systemRoot: URL, catalogs: CatalogStore, dependencies: Dependencies, now: @escaping @Sendable () -> Date = { Date() }) {
        layout = StoreLayout(root: store)
        self.systemRoot = systemRoot
        self.catalogs = catalogs
        deps = dependencies
        self.now = now
        backups = BackupStore(root: layout.backups)
    }

    func setCheckpoint(_ c: @escaping @Sendable (String) throws -> Void) { checkpoint = c }

    // MARK: Reading

    /// Takes effect at the next safe boundary. Ignored once files are being replaced.
    public nonisolated func requestCancel() { cancelFlag.set(true) }
    public nonisolated func currentJournal() -> Journal? { layout.readJournal() }

    public func inspect() async throws -> Inspection {
        if running { throw XeBarError.busy }
        running = true
        defer { running = false }
        return try await inspectNow()
    }

    func inspectNow() async throws -> Inspection {
        guard let catalog = catalogs.current()?.catalog else { throw XeBarError.catalogSignature }
        let host = try await deps.probe.snapshot()
        var candidates: [EFICandidate] = []
        for partition in host.partitions {
            do {
                let volume = try await deps.volumes.mount(partition, writable: false)
                var candidate = EFICandidate(partition: partition, inventory: nil, problem: nil)
                if EFIInventory.hasOpenCore(volume.url) {
                    do { candidate.inventory = try EFIInventory.scan(root: volume.url, partitionUUID: partition.uuid, catalog: catalog) } catch { candidate.problem = error.localizedDescription }
                } else { candidate.problem = "No OpenCore installation" }
                try? await deps.volumes.unmount(volume)
                candidates.append(candidate)
            } catch { candidates.append(EFICandidate(partition: partition, inventory: nil, problem: error.localizedDescription)) }
        }
        let target = BootTarget.identify(host: host, candidates: candidates, remembered: layout.readState().rememberedTarget)
        let graphics = try GraphicsState.scan(systemRoot: systemRoot, receipts: host.receipts, catalog: catalog)
        var uuid: String?, evidence: BootEvidence?, reason: String?, problem: Blocker?
        switch target {
        case .resolved(let u, let e): uuid = u; evidence = e
        case .needsSelection(let r): reason = r; problem = Blocker(.bootDisk, r, next: "Choose the disk this computer starts from.")
        case .none(let r): problem = Blocker(.bootDisk, r, next: "Check the boot disk's connection, then choose Check Now.")
        }
        let inventory = candidates.first { $0.partition.uuid == uuid }?.inventory
        let assessment = Planner.assess(host: host, efi: inventory, efiProblem: problem, graphics: graphics, catalog: catalog, now: now())
        let journal = layout.readJournal()
        return Inspection(host: host, candidates: candidates, targetUUID: uuid, evidence: evidence, selectionReason: reason, graphics: graphics,
                          assessment: assessment, journal: journal, backups: backups.list(),
                          restartPending: (journal?.phase.needsRestart ?? false) && journal?.bootSession == host.bootSession)
    }

    // MARK: Entry points

    public func confirmTarget(_ uuid: String) async throws -> Inspection {
        try await exclusive {
            let current = try await inspectNow()
            guard current.candidates.contains(where: { $0.partition.uuid == uuid && $0.inventory != nil }) else { throw XeBarError.targetChanged("That disk has no readable OpenCore installation.") }
            var state = layout.readState()
            state.rememberedTarget = uuid
            try layout.write(state)
            return try await inspectNow()
        }
    }

    /// Copies a download into protected storage. Only bytes that match a reviewed digest are kept.
    public func importPayload(sha256: String, from handle: FileHandle) throws {
        guard let catalog = catalogs.current()?.catalog,
              let release = (catalog.releases + catalog.openCore.map(\.archive)).first(where: { $0.sha256 == sha256 && !catalog.revokedSHA256.contains(sha256) }) else {
            throw XeBarError.digestMismatch("The download")
        }
        try SafeFiles.makeDirectory(layout.payloads, mode: 0o700)
        let final = try SafeFiles.resolve(release.sha256, in: layout.payloads)
        if let existing = try? SafeFiles.hash(final), existing.sha256 == sha256 { return }
        try SafeFiles.remove(final)
        let partial = layout.payloads.appendingPathComponent(".\(UUID().uuidString)")
        let record = try SafeFiles.copy(from: handle, to: partial, limit: release.size)
        guard record.sha256 == sha256, record.size == release.size else {
            try? SafeFiles.remove(partial)
            throw XeBarError.digestMismatch(release.assetName)
        }
        try SafeFiles.rename(partial, final)
    }

    public func hasPayload(sha256: String) -> Bool {
        (try? SafeFiles.resolve(sha256, in: layout.payloads)).flatMap { try? SafeFiles.hash($0) }?.sha256 == sha256
    }

    public func backupOnly() async throws -> BackupManifest {
        try await exclusive {
            try requireIdle()
            let current = try await inspectNow()
            return try await makeBackup(current, reason: "Manual backup")
        }
    }

    /// Runs the first stage of an approved update, up to the next required restart.
    public func start(planDigest: String, trustApproved: Bool) async throws -> Journal {
        try await exclusive {
            try requireIdle()
            cancelFlag.set(false)
            let current = try await inspectNow()
            let assessment = current.assessment
            guard assessment.blockers.isEmpty else { throw XeBarError.blocked(assessment.blockers) }
            guard let plan = assessment.plan, plan.digest == planDigest else { throw XeBarError.planChanged }
            guard plan.trustApproval == nil || trustApproved else { throw XeBarError.approvalRequired }
            let catalog = catalogs.current()!.catalog
            for payload in plan.payloads(in: catalog) where !hasPayload(sha256: payload.sha256) { throw XeBarError.payloadMissing(payload.assetName) }
            var journal = Journal(id: UUID().uuidString, phase: .preparing, startedAt: now(), updatedAt: now(), plan: plan, targetUUID: plan.targetUUID, swaps: [],
                                  backupID: nil, restoringID: nil, bootSession: current.host.bootSession, systemVolumeUUID: current.host.systemVolumeUUID,
                                  osBuild: current.host.osBuild, failure: nil, warnings: assessment.notes, expectedWhateverXe: plan.whateverXe.description,
                                  expectedGraphics: plan.graphics.description, graphicsAttempted: false)
            try save(&journal, .backingUp)
            do {
                try boundary("backup")
                let backup = try await makeBackup(current, reason: "Before updating to WhateverXe \(plan.whateverXe) and Graphics \(plan.graphics)")
                journal.backupID = backup.id
                try save(&journal, .staging)
                try boundary("staging")
                if plan.touchesEFI {
                    try await updateEFI(plan, catalog: catalog, host: current.host, journal: &journal)
                    try save(&journal, .awaitingDriverRestart)
                } else {
                    try await installGraphics(catalog: catalog, journal: &journal)
                }
            } catch let stop as AbruptStop { throw stop } catch {
                try await settle(&journal, error, host: current.host)
                throw error
            }
            return journal
        }
    }

    /// Continues after a restart. Safe to call repeatedly: finished stages are never repeated.
    public func resume() async throws -> Journal? {
        try await exclusive {
            guard var journal = layout.readJournal(), journal.phase.needsRestart else { return layout.readJournal() }
            guard let catalog = catalogs.current()?.catalog else { throw XeBarError.catalogSignature }
            let host = try await deps.probe.snapshot()
            guard host.bootSession != journal.bootSession else { return journal }
            guard host.osBuild == journal.osBuild, journal.systemVolumeUUID == nil || host.systemVolumeUUID == journal.systemVolumeUUID else {
                try fail(&journal, "This is not the macOS installation where the update began, or macOS itself changed. Start the original system, or restore the backup.")
                return journal
            }
            do {
                switch journal.phase {
                case .awaitingDriverRestart:
                    try checkBoot(host, journal: journal, catalog: catalog, graphics: nil)
                    if journal.plan?.touchesGraphics == true { try await installGraphics(catalog: catalog, journal: &journal, host: host) }
                    // No second restart is needed: a session that never matches means "ready to verify now".
                    else { try save(&journal, .awaitingFinalRestart, bootSession: "ready:" + host.bootSession) }
                case .awaitingRestoreRestart:
                    let backup = try backups.load(journal.restoringID ?? "")
                    let graphics = try GraphicsState.scan(systemRoot: systemRoot, receipts: host.receipts, catalog: catalog)
                    guard graphics.files.mapValues(\.sha256) == backup.graphics.mapValues(\.sha256) else { throw XeBarError.verification("The restored Graphics files changed.") }
                    if let expected = backup.components[Component.whateverXe.rawValue], host.loadedKexts[Component.whateverXe.bundleID!]?.version != expected {
                        throw XeBarError.verification("WhateverXe \(expected) was restored but is not running.")
                    }
                    try save(&journal, .restored)
                default: break
                }
            } catch let stop as AbruptStop { throw stop } catch {
                try fail(&journal, error.localizedDescription)
            }
            return journal
        }
    }

    /// Final gate after the last restart. Nothing is marked known-good before every check passes.
    public func complete(metal: MetalReport, displayUsable: Bool) async throws -> Journal {
        try await exclusive {
            guard var journal = layout.readJournal(), journal.phase == .awaitingFinalRestart else { throw XeBarError.wrongPhase("No update is waiting to be verified.") }
            guard let catalog = catalogs.current()?.catalog else { throw XeBarError.catalogSignature }
            let host = try await deps.probe.snapshot()
            guard host.bootSession != journal.bootSession else { throw XeBarError.wrongPhase("Restart first.") }
            do {
                let graphics = try GraphicsState.scan(systemRoot: systemRoot, receipts: host.receipts, catalog: catalog)
                try checkBoot(host, journal: journal, catalog: catalog, graphics: graphics)
                guard metal.isIntel else { throw XeBarError.verification("Metal is using “\(metal.deviceName)”, not the Intel graphics processor.") }
                guard metal.workloadPassed else { throw XeBarError.verification("The Metal test did not pass. \(metal.detail)") }
                guard displayUsable else { throw XeBarError.verification("You reported that the picture is not usable.") }
            } catch {
                try fail(&journal, error.localizedDescription)
                return journal
            }
            try save(&journal, .knownGood)
            // Record the working state itself, so there is always a current generation to come back to.
            if let good = try? await makeBackup(inspectNow(), reason: "Working setup after update") {
                try backups.markKnownGood(good.id)
                var state = layout.readState()
                state.lastKnownGood = good.id
                try layout.write(state)
                try? backups.prune()
            }
            try? SafeFiles.remove(layout.payloads)
            return journal
        }
    }

    public func restore(_ id: String) async throws -> Journal {
        try await exclusive {
            if let j = layout.readJournal(), [.swapping, .restoring, .installingGraphics].contains(j.phase) { throw XeBarError.wrongPhase("An interrupted operation must be recovered first.") }
            let backup = try backups.verify(id)
            let current = try await inspectNow()
            guard backup.osBuild.prefix(2) == current.host.osBuild.prefix(2) else { throw XeBarError.backup("It was made on macOS \(backup.osVersion) and does not fit macOS \(current.host.osVersion).") }
            guard let partition = current.host.partitions.first(where: { $0.uuid == backup.partitionUUID }) else { throw XeBarError.targetChanged("The disk this backup came from is not connected.") }
            guard let live = current.candidates.first(where: { $0.partition.uuid == backup.partitionUUID })?.inventory else { throw XeBarError.targetChanged("The backed-up disk no longer has a readable OpenCore installation. Use the recovery guide in the backup.") }
            guard !live.vaulted else { throw XeBarError.blocked([Blocker(.vault, "OpenCore's vault protection is on.", next: "Set Vault to Optional first.")]) }
            guard let catalog = catalogs.current()?.catalog else { throw XeBarError.catalogSignature }
            // Work on a copy of the target even if a different partition is the current boot source.
            var scoped = current
            scoped.targetUUID = backup.partitionUUID
            let safety = try await makeBackup(scoped, reason: "Before restoring \(backup.id)")
            var journal = Journal(id: UUID().uuidString, phase: .restoring, startedAt: now(), updatedAt: now(), plan: nil, targetUUID: backup.partitionUUID, swaps: [],
                                  backupID: safety.id, restoringID: id, bootSession: current.host.bootSession, systemVolumeUUID: current.host.systemVolumeUUID,
                                  osBuild: current.host.osBuild, failure: nil, warnings: [], expectedWhateverXe: backup.components[Component.whateverXe.rawValue],
                                  expectedGraphics: backup.components[Component.graphics.rawValue], graphicsAttempted: false)
            do {
                let candidate = layout.work.appendingPathComponent("candidate")
                try SafeFiles.remove(layout.work)
                try SafeFiles.makeDirectory(layout.work, mode: 0o700)
                let source = try backups.folder(id).appendingPathComponent("efi"), liveCopy = try backups.folder(safety.id).appendingPathComponent("efi")
                let old = try EFIInventory.scan(root: source, partitionUUID: backup.partitionUUID, catalog: catalog)
                let managedIDs = Set(Component.allCases.compactMap(\.bundleID))
                func managed(_ i: EFIInventory) -> Set<String> { Set(i.entries.filter { managedIDs.contains($0.bundleID ?? "") || !$0.anchorKeys.isEmpty }.map(\.bundlePath)) }
                let paths = managed(old).union(managed(live))
                let currentConfig = try PlistValue(data: SafeFiles.read(liveCopy.appendingPathComponent(EFIInventory.configPath)))
                let before = try PlistValue(data: SafeFiles.read(source.appendingPathComponent(EFIInventory.configPath)))
                let after = (try? SafeFiles.read(layout.lastConfig)).flatMap { try? PlistValue(data: $0) } ?? currentConfig
                let (merged, conflicts) = try ConfigEditor.revert(current: currentConfig, before: before, after: after, managed: paths)
                journal.warnings = conflicts
                var replacements: [(String, URL)] = []
                try SafeFiles.makeDirectory(candidate)
                for path in managed(old).sorted() {
                    let relative = "\(EFIInventory.kextsPath)/\(path)", from = try SafeFiles.resolve(relative, in: source)
                    guard SafeFiles.exists(from), try SafeFiles.digest(from) != SafeFiles.digest(SafeFiles.resolve(relative, in: liveCopy)) else { continue }
                    replacements.append((relative, from))
                }
                if merged != currentConfig {
                    let file = candidate.appendingPathComponent("config.plist")
                    // An untouched original is restored byte for byte.
                    let bytes = merged == before ? try SafeFiles.read(source.appendingPathComponent(EFIInventory.configPath)) : try merged.xml()
                    try SafeFiles.writeAtomically(bytes, to: file)
                    replacements.append((EFIInventory.configPath, file))
                }
                try await swap(replacements, partition: partition, phase: .restoring, journal: &journal, backupEFI: liveCopy)
                try backups.restoreGraphics(backup, systemRoot: systemRoot)
                try await deps.installer.rebuildAuxiliaryCollection()
                try SafeFiles.remove(layout.lastConfig)
                try save(&journal, .awaitingRestoreRestart)
            } catch let stop as AbruptStop { throw stop } catch {
                // Put back the state from just before the restore.
                try? await rollBackSwaps(journal, partition: partition)
                try? backups.restoreGraphics(safety, systemRoot: systemRoot)
                try? await deps.installer.rebuildAuxiliaryCollection()
                try fail(&journal, "The restore did not finish. \(error.localizedDescription)")
                throw error
            }
            return journal
        }
    }

    /// Called whenever the helper starts. Finishes or undoes whatever an interruption left behind.
    @discardableResult
    public func recover() async throws -> Journal? {
        try await exclusive {
            guard var journal = layout.readJournal() else { return nil }
            switch journal.phase {
            case .preparing, .backingUp, .staging:
                journal.failure = "The update was interrupted before anything was replaced."
                try save(&journal, .cancelled)
            case .swapping, .restoring:
                let host = try await deps.probe.snapshot()
                guard let partition = host.partitions.first(where: { $0.uuid == journal.targetUUID }) else {
                    throw XeBarError.targetChanged("An interrupted update must be undone, but its boot disk is not connected.")
                }
                try await rollBackSwaps(journal, partition: partition)
                if journal.phase == .restoring, let id = journal.backupID {
                    try backups.restoreGraphics(try backups.verify(id), systemRoot: systemRoot)
                    try await deps.installer.rebuildAuxiliaryCollection()
                }
                journal.failure = "The operation was interrupted. The previous files were put back and verified."
                try save(&journal, .rolledBack)
            case .installingGraphics:
                try await restoreGraphicsAfterFailure(&journal, "The graphics installation was interrupted.")
            default: break
            }
            try? SafeFiles.remove(layout.work)
            return journal
        }
    }

    /// Copies a verified backup to an empty spare FAT volume. Never formats and never overwrites.
    public func createFallback(backupID: String, partitionUUID: String) async throws {
        try await exclusive {
            let backup = try backups.verify(backupID)
            let current = try await inspectNow()
            guard partitionUUID != backup.partitionUUID, partitionUUID != current.targetUUID else { throw XeBarError.targetChanged("Choose a disk other than the one this computer starts from.") }
            guard let partition = current.host.partitions.first(where: { $0.uuid == partitionUUID }) else { throw XeBarError.targetChanged("The chosen disk is not connected.") }
            let volume = try await deps.volumes.mount(partition, writable: true)
            do {
                let existing = try FileManager.default.contentsOfDirectory(atPath: volume.url.path).filter { !$0.hasPrefix(".") && $0 != "System Volume Information" }
                guard !existing.contains(where: { $0.uppercased() == "EFI" || $0 == "XeBar Recovery" }) else {
                    throw XeBarError.unsupported("That disk already contains boot files. XeBar never overwrites them. Choose an empty FAT32 USB drive.")
                }
                let source = try backups.folder(backupID)
                let needed = SafeFiles.size(backup.efi) + (8 << 20), free = try SafeFiles.freeSpace(volume.url)
                guard free > needed else { throw XeBarError.lowSpace(needed: needed, available: free) }
                let efi = backup.efi.filter { $0.key.uppercased().hasPrefix("EFI/") }
                guard efi.keys.contains(where: { $0.uppercased() == "EFI/BOOT/BOOTX64.EFI" }) else {
                    throw XeBarError.unsupported("This backup has no EFI/BOOT/BOOTx64.efi file, so a USB copy could not start the computer.")
                }
                do {
                    try SafeFiles.copyFiles(efi, from: source.appendingPathComponent("efi"), to: volume.url)
                    let info = volume.url.appendingPathComponent("XeBar Recovery")
                    try SafeFiles.makeDirectory(info)
                    try SafeFiles.writeAtomically(SafeFiles.read(source.appendingPathComponent("RECOVERY.txt")), to: info.appendingPathComponent("RECOVERY.txt"), mode: 0o644)
                    if free > needed + SafeFiles.size(backup.graphics) {
                        try SafeFiles.copyFiles(backup.graphics, from: source.appendingPathComponent("graphics"), to: info.appendingPathComponent("graphics"))
                    }
                } catch {
                    try? SafeFiles.remove(volume.url.appendingPathComponent("EFI"))
                    try? SafeFiles.remove(volume.url.appendingPathComponent("XeBar Recovery"))
                    throw error
                }
                try await deps.volumes.unmount(volume)
            } catch { try? await deps.volumes.unmount(volume); throw error }
        }
    }

    /// Clears a finished or failed journal so a new check can start.
    public func acknowledge() async throws {
        try await exclusive {
            guard let j = layout.readJournal() else { return }
            guard j.phase.isFinished else { throw XeBarError.wrongPhase("An operation is still in progress.") }
            try SafeFiles.remove(layout.journal)
            try SafeFiles.remove(layout.payloads)
        }
    }

    // MARK: Stages

    private func updateEFI(_ plan: UpdatePlan, catalog: Catalog, host: HostSnapshot, journal: inout Journal) async throws {
        guard let partition = host.partitions.first(where: { $0.uuid == plan.targetUUID }), let backupID = journal.backupID else { throw XeBarError.targetChanged("The boot disk is not connected.") }
        let backupEFI = try backups.folder(backupID).appendingPathComponent("efi")
        // Build the complete result off to the side, validate it as a whole, then copy only what differs.
        try SafeFiles.remove(layout.work)
        try SafeFiles.makeDirectory(layout.work, mode: 0o700)
        let candidate = layout.work.appendingPathComponent("candidate")
        try SafeFiles.copyTree(backupEFI, to: candidate)
        var replacements: [(String, URL)] = []
        for change in plan.changes where change.component != .graphics && change.action != .remove {
            guard let path = change.bundlePath, let sha = change.payloadSHA256, let release = catalog.releases.first(where: { $0.sha256 == sha }) else { throw XeBarError.planChanged }
            let relative = "\(EFIInventory.kextsPath)/\(path)", target = try SafeFiles.resolve(relative, in: candidate)
            try SafeFiles.remove(target)
            try unpack(release, to: target)
            replacements.append((relative, target))
        }
        let configURL = candidate.appendingPathComponent(EFIInventory.configPath)
        if !plan.configEdits.isEmpty {
            let edited = try ConfigEditor.apply(plan.configEdits, to: PlistValue(data: SafeFiles.read(configURL)))
            try SafeFiles.remove(configURL)
            try SafeFiles.writeAtomically(edited.xml(), to: configURL)
            guard let v = plan.validatorVersion, let oc = catalog.openCore.first(where: { $0.version == v }) else { throw XeBarError.verification("OpenCore's validator is not available.") }
            let folder = layout.work.appendingPathComponent("validator")
            let archive = try SafeFiles.resolve(oc.archive.sha256, in: layout.payloads)
            guard try SafeFiles.hash(archive).sha256 == oc.archive.sha256 else { throw XeBarError.digestMismatch(oc.archive.assetName) }
            try ArchiveExtractor.extract(archive, folder: (oc.validatorPath as NSString).deletingLastPathComponent, to: folder)
            let tool = folder.appendingPathComponent((oc.validatorPath as NSString).lastPathComponent)
            guard try SafeFiles.hash(tool).sha256 == oc.validatorSHA256 else { throw XeBarError.digestMismatch("ocvalidate") }
            // Issues that were already there are reported but do not hold back an unrelated update. New ones do.
            let original = backupEFI.appendingPathComponent(EFIInventory.configPath)
            let existing = Set(try await deps.validator.issues(config: original, validator: tool))
            let added = try await deps.validator.issues(config: configURL, validator: tool).filter { !existing.contains($0) }
            guard added.isEmpty else { throw XeBarError.verification("OpenCore's validator rejected the change: \(added.joined(separator: " "))") }
            if !existing.isEmpty { journal.warnings.append("OpenCore's validator reports \(existing.count) issue(s) that were already in your configuration.") }
            replacements.append((EFIInventory.configPath, configURL))
        }
        let result = try EFIInventory.scan(root: candidate, partitionUUID: plan.targetUUID, catalog: catalog)
        let problems = ConfigEditor.problems(in: result, kernel: host.kernelVersion, anchorKey: catalog.trustAnchor.spkiSHA256)
        guard problems.isEmpty else { throw XeBarError.verification(problems.joined(separator: " ")) }
        try boundary("swap")
        try await swap(replacements, partition: partition, phase: .swapping, journal: &journal, backupEFI: backupEFI)
        if let config = replacements.first(where: { $0.0 == EFIInventory.configPath }) {
            try SafeFiles.writeAtomically(SafeFiles.read(config.1), to: layout.lastConfig)
        }
        var state = layout.readState()
        state.rememberedTarget = plan.targetUUID
        try layout.write(state)
        try? SafeFiles.remove(layout.work)
    }

    /// Unpacks a reviewed kext and checks every file, its identity and its architecture.
    private func unpack(_ release: CatalogRelease, to target: URL) throws {
        let payload = try SafeFiles.resolve(release.sha256, in: layout.payloads)
        guard try SafeFiles.hash(payload).sha256 == release.sha256 else { throw XeBarError.digestMismatch(release.assetName) }
        if let folder = release.archivePath { try ArchiveExtractor.extract(payload, folder: folder, to: target) } else {
            // Codeless kexts are a single reviewed Info.plist.
            guard release.files.count == 1, let name = release.files.keys.first else { throw XeBarError.archive("\(release.assetName) has an unexpected layout.") }
            let file = try SafeFiles.resolve(name, in: target)
            try SafeFiles.makeDirectory(file.deletingLastPathComponent())
            try SafeFiles.writeAtomically(SafeFiles.read(payload), to: file, mode: 0o644)
        }
        let actual = try SafeFiles.inventory(target).mapValues(\.sha256)
        guard actual == release.files else { throw XeBarError.digestMismatch(release.component.title) }
        let info = try PlistValue(data: SafeFiles.read(target.appendingPathComponent("Contents/Info.plist")))
        guard info["CFBundleIdentifier"]?.string == release.component.bundleID, info["CFBundleShortVersionString"]?.string.flatMap(Version.init) == release.version else {
            throw XeBarError.verification("\(release.assetName) contains a different extension than expected.")
        }
        if let executable = info["CFBundleExecutable"]?.string {
            let data = try SafeFiles.read(SafeFiles.resolve("Contents/MacOS/\(executable)", in: target))
            guard MachO.architectures(data).contains(MachO.x86_64) else { throw XeBarError.verification("\(release.component.title) is not built for Intel.") }
        }
    }

    private static func stagingFolder(_ journal: Journal) -> String { ".XeBar-\(journal.id.prefix(8))" }

    private func swap(_ items: [(path: String, source: URL)], partition: DiskPartition, phase: Phase, journal: inout Journal, backupEFI: URL) async throws {
        guard !items.isEmpty else { return }
        let volume = try await deps.volumes.mount(partition, writable: true)
        do {
            let root = volume.url, staging = root.appendingPathComponent(Self.stagingFolder(journal))
            // The live files must still be exactly what was backed up.
            var swaps: [Swap] = []
            for item in items {
                let live = try SafeFiles.digest(SafeFiles.resolve(item.path, in: root)), saved = try SafeFiles.digest(SafeFiles.resolve(item.path, in: backupEFI))
                guard live == saved else { throw XeBarError.targetChanged("\(item.path) changed after it was backed up.") }
                swaps.append(Swap(path: item.path, before: live, after: try SafeFiles.digest(item.source)))
            }
            let config = try SafeFiles.hash(SafeFiles.resolve(EFIInventory.configPath, in: root)).sha256
            guard try config == SafeFiles.hash(backupEFI.appendingPathComponent(EFIInventory.configPath)).sha256 else { throw XeBarError.targetChanged("config.plist changed after it was backed up.") }
            let needed = try items.reduce(Int64(1 << 20)) { sum, item in
                try sum + (SafeFiles.isDirectory(SafeFiles.info(item.source)!) ? SafeFiles.size(SafeFiles.inventory(item.source)) : SafeFiles.hash(item.source).size)
            }
            let free = try SafeFiles.freeSpace(root)
            guard free > needed else { throw XeBarError.lowSpace(needed: needed, available: free) }
            // From here an interruption is undone by recover().
            journal.swaps = swaps
            try save(&journal, phase)
            try SafeFiles.makeDirectory(staging.appendingPathComponent("new"))
            try SafeFiles.makeDirectory(staging.appendingPathComponent("old"))
            for (i, item) in items.enumerated() {
                let to = staging.appendingPathComponent("new/\(i)")
                if SafeFiles.isDirectory(SafeFiles.info(item.source)!) { try SafeFiles.copyTree(item.source, to: to) }
                else { try SafeFiles.writeAtomically(SafeFiles.read(item.source), to: to, mode: 0o644) }
                guard try SafeFiles.digest(to) == swaps[i].after else { throw XeBarError.digestMismatch(item.path) }
                try checkpoint("staged-\(i)")
            }
            for (i, swap) in swaps.enumerated() {
                let live = try SafeFiles.resolve(swap.path, in: root)
                try checkpoint("before-swap-\(i)")
                if swap.before != nil { try SafeFiles.rename(live, staging.appendingPathComponent("old/\(i)")) }
                try checkpoint("mid-swap-\(i)")
                try SafeFiles.rename(staging.appendingPathComponent("new/\(i)"), live)
                try checkpoint("after-swap-\(i)")
                guard try SafeFiles.digest(live) == swap.after else { throw XeBarError.digestMismatch(swap.path) }
            }
            for swap in swaps { guard try SafeFiles.digest(SafeFiles.resolve(swap.path, in: root)) == swap.after else { throw XeBarError.digestMismatch(swap.path) } }
            try SafeFiles.remove(staging)
            try await deps.volumes.unmount(volume)
        } catch { try? await deps.volumes.unmount(volume); throw error }
    }

    /// Decides per file from content hashes, never from how far the journal claims to have got.
    private func rollBackSwaps(_ journal: Journal, partition: DiskPartition) async throws {
        guard !journal.swaps.isEmpty, let backupID = journal.backupID else { return }
        let backupEFI = try backups.folder(backupID).appendingPathComponent("efi")
        let volume = try await deps.volumes.mount(partition, writable: true)
        do {
            let staging = volume.url.appendingPathComponent(Self.stagingFolder(journal))
            for (i, swap) in journal.swaps.enumerated().reversed() {
                let live = try SafeFiles.resolve(swap.path, in: volume.url)
                if try SafeFiles.digest(live) == swap.before { continue }
                let original = staging.appendingPathComponent("old/\(i)")
                try SafeFiles.remove(live)
                guard let before = swap.before else { continue }
                if try SafeFiles.digest(original) == before { try SafeFiles.rename(original, live) } else {
                    let saved = try SafeFiles.resolve(swap.path, in: backupEFI)
                    if SafeFiles.isDirectory(SafeFiles.info(saved)!) { try SafeFiles.copyTree(saved, to: live) } else { try SafeFiles.writeAtomically(SafeFiles.read(saved), to: live, mode: 0o644) }
                }
            }
            for swap in journal.swaps { guard try SafeFiles.digest(SafeFiles.resolve(swap.path, in: volume.url)) == swap.before else { throw XeBarError.digestMismatch(swap.path) } }
            try SafeFiles.remove(staging)
            try await deps.volumes.unmount(volume)
        } catch { try? await deps.volumes.unmount(volume); throw error }
    }

    private func installGraphics(catalog: Catalog, journal: inout Journal, host: HostSnapshot? = nil) async throws {
        guard let plan = journal.plan, let release = catalog.release(.graphics, plan.graphics) else { throw XeBarError.planChanged }
        let package = try SafeFiles.resolve(release.sha256, in: layout.payloads)
        guard SafeFiles.exists(package) else { throw XeBarError.payloadMissing(release.assetName) }
        guard try SafeFiles.hash(package).sha256 == release.sha256 else { throw XeBarError.digestMismatch(release.assetName) }
        guard journal.backupID != nil, !journal.graphicsAttempted else { throw XeBarError.wrongPhase("The graphics installer already ran once for this update.") }
        // `installer` picks its behaviour from the file extension.
        let named = layout.payloads.appendingPathComponent("\(release.sha256.prefix(12)).pkg")
        try SafeFiles.remove(named)
        try FileManager.default.linkItem(at: package, to: named)
        journal.graphicsAttempted = true
        try save(&journal, .installingGraphics)
        do {
            try checkpoint("installer")
            try await deps.installer.install(package: named)
            try checkpoint("installed")
            let after = try await deps.probe.snapshot()
            let state = try GraphicsState.scan(systemRoot: systemRoot, receipts: after.receipts, catalog: catalog)
            guard state.receiptVersion == plan.graphics else { throw XeBarError.installer("Its receipts do not report version \(plan.graphics).") }
            guard state.verifiedVersion == plan.graphics else { throw XeBarError.installer("The installed files do not match the reviewed package.") }
            try? SafeFiles.remove(named)
            try save(&journal, .awaitingFinalRestart, bootSession: after.bootSession)
        } catch let stop as AbruptStop { throw stop } catch {
            try? SafeFiles.remove(named)
            try await restoreGraphicsAfterFailure(&journal, error.localizedDescription)
        }
    }

    private func restoreGraphicsAfterFailure(_ journal: inout Journal, _ reason: String) async throws {
        do {
            guard let id = journal.backupID else { throw XeBarError.backup("No backup is recorded.") }
            let backup = try backups.verify(id)
            try backups.restoreGraphics(backup, systemRoot: systemRoot)
            try await deps.installer.rebuildAuxiliaryCollection()
            try fail(&journal, "\(reason) The previous Graphics files were put back and verified. The updated WhateverXe on the boot disk was kept. You can restore the full backup.")
        } catch let stop as AbruptStop { throw stop } catch {
            try fail(&journal, "\(reason) The previous Graphics files could not be put back automatically: \(error.localizedDescription) Do not restart. Use Backups & Restore or the recovery guide.")
        }
    }

    private func checkBoot(_ host: HostSnapshot, journal: Journal, catalog: Catalog, graphics: GraphicsState?) throws {
        if let booted = host.openCoreBootUUID ?? host.firmwareBootUUID, booted.uppercased() != journal.targetUUID.uppercased() {
            throw XeBarError.verification("This computer started from a different OpenCore disk than the one that was updated.")
        }
        let loaded = host.loadedKexts[Component.whateverXe.bundleID!]?.version
        guard loaded.flatMap(Version.init) == journal.expectedWhateverXe.flatMap(Version.init) else {
            throw XeBarError.verification("WhateverXe \(journal.expectedWhateverXe ?? "") was expected, but \(loaded ?? "no version") is running.")
        }
        if let stack = catalog.stacks.first(where: { $0.id == journal.plan?.stackID }) {
            guard let lilu = host.loadedVersion(.lilu), lilu >= stack.minimumLilu else { throw XeBarError.verification("Lilu \(stack.minimumLilu) or later is not running.") }
            guard host.intelGPU.map({ stack.gpuIDs.contains($0.deviceID) }) == true else { throw XeBarError.verification("The expected Intel graphics processor is not present.") }
        }
        guard let anchor = host.anchor, anchor.installStatus == 1, anchor.loadedAnchors.contains(catalog.trustAnchor.id) else {
            throw XeBarError.verification("AMFIAnchor did not register the graphics signer.")
        }
        if let graphics {
            guard graphics.receiptVersion?.description == journal.expectedGraphics, graphics.verifiedVersion?.description == journal.expectedGraphics else {
                throw XeBarError.verification("The installed Graphics files or receipts are not version \(journal.expectedGraphics ?? "").")
            }
        }
    }

    // MARK: Support

    private func makeBackup(_ inspection: Inspection, reason: String) async throws -> BackupManifest {
        guard let uuid = inspection.targetUUID, let partition = inspection.host.partitions.first(where: { $0.uuid == uuid }),
              let inventory = inspection.candidates.first(where: { $0.partition.uuid == uuid })?.inventory else {
            throw XeBarError.backup("The boot disk has not been identified yet.")
        }
        let volume = try await deps.volumes.mount(partition, writable: false)
        do {
            guard !layout.root.path.hasPrefix(volume.url.path + "/") else { throw XeBarError.backup("Backups cannot be stored on the partition being backed up.") }
            let manifest = try backups.create(reason: reason, efiRoot: volume.url, inventory: inventory, graphics: inspection.graphics, host: inspection.host, systemRoot: systemRoot, now: now())
            try await deps.volumes.unmount(volume)
            return manifest
        } catch { try? await deps.volumes.unmount(volume); throw error }
    }

    private func requireIdle() throws {
        if let j = layout.readJournal(), !j.phase.isFinished { throw XeBarError.wrongPhase("An earlier operation is not finished.") }
    }

    private func boundary(_ name: String) throws {
        try checkpoint(name)
        if cancelFlag.isSet { throw XeBarError.cancelled }
    }

    private func save(_ journal: inout Journal, _ phase: Phase, bootSession: String? = nil) throws {
        journal.phase = phase
        journal.updatedAt = now()
        if let bootSession { journal.bootSession = bootSession }
        try layout.write(journal)
    }

    private func fail(_ journal: inout Journal, _ reason: String) throws {
        journal.failure = reason
        try save(&journal, .failed)
    }

    private func settle(_ journal: inout Journal, _ error: Error, host: HostSnapshot) async throws {
        journal.failure = error.localizedDescription
        switch journal.phase {
        case .swapping:
            // If this rollback fails too, the journal stays in `swapping` and recover() tries again.
            guard let partition = host.partitions.first(where: { $0.uuid == journal.targetUUID }) else { return try layout.write(journal) }
            do { try await rollBackSwaps(journal, partition: partition) } catch {
                journal.failure = "\(journal.failure ?? "") The previous files could not be put back yet: \(error.localizedDescription) Do not restart."
                return try layout.write(journal)
            }
            try save(&journal, .rolledBack)
        case .preparing, .backingUp, .staging: try save(&journal, .cancelled)
        case .failed: break
        default: try save(&journal, .failed)
        }
        try? SafeFiles.remove(layout.work)
    }

    private func exclusive<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        if running { throw XeBarError.busy }
        running = true
        defer { running = false }
        try SafeFiles.makeDirectory(layout.root, mode: 0o750)
        let handle = try SafeFiles.open(layout.lock, O_RDWR | O_CREAT, 0o600)
        defer { try? handle.close() }
        guard flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else { throw XeBarError.busy }
        return try await body()
    }
}
