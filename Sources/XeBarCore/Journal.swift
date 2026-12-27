import Foundation

public enum Phase: String, Codable, Sendable {
    case preparing, backingUp, staging, swapping
    case awaitingDriverRestart, installingGraphics, awaitingFinalRestart
    case knownGood, cancelled, rolledBack, failed
    case restoring, awaitingRestoreRestart, restored

    public var isFinished: Bool { [.knownGood, .cancelled, .rolledBack, .failed, .restored].contains(self) }
    public var needsRestart: Bool { [.awaitingDriverRestart, .awaitingFinalRestart, .awaitingRestoreRestart].contains(self) }
}

public struct Swap: Codable, Equatable, Sendable {
    /// Path relative to the root of the boot partition.
    public var path: String
    public var before: String?
    public var after: String?
}

public struct Journal: Codable, Equatable, Sendable {
    public var id: String
    public var phase: Phase
    public var startedAt: Date
    public var updatedAt: Date
    public var plan: UpdatePlan?
    public var targetUUID: String
    public var swaps: [Swap]
    public var backupID: String?
    /// Generation being restored, for restore transactions.
    public var restoringID: String?
    public var bootSession: String
    public var systemVolumeUUID: String?
    public var osBuild: String
    public var failure: String?
    public var warnings: [String]
    public var expectedWhateverXe: String?
    public var expectedGraphics: String?
    public var graphicsAttempted: Bool
}

public struct StoredState: Codable, Equatable, Sendable {
    public var rememberedTarget: String?
    public var lastKnownGood: String?
    public init() {}
}

public struct StoreLayout: Sendable {
    public let root: URL
    public init(root: URL) { self.root = root }
    public var journal: URL { root.appendingPathComponent("journal.json") }
    public var state: URL { root.appendingPathComponent("state.json") }
    public var lock: URL { root.appendingPathComponent("lock") }
    public var backups: URL { root.appendingPathComponent("Backups") }
    public var payloads: URL { root.appendingPathComponent("Payloads") }
    public var work: URL { root.appendingPathComponent("Work") }
    public var mounts: URL { root.appendingPathComponent("Mounts") }
    public var lastConfig: URL { root.appendingPathComponent("last-written-config.plist") }

    public func readJournal() -> Journal? { (try? SafeFiles.read(journal)).flatMap { try? JSON.decoder.decode(Journal.self, from: $0) } }
    public func readState() -> StoredState { (try? SafeFiles.read(state)).flatMap { try? JSON.decoder.decode(StoredState.self, from: $0) } ?? StoredState() }
    func write(_ j: Journal) throws { try SafeFiles.writeAtomically(try JSON.encoder.encode(j), to: journal, mode: 0o640) }
    func write(_ s: StoredState) throws { try SafeFiles.writeAtomically(try JSON.encoder.encode(s), to: state, mode: 0o640) }
}
