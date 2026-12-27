import Foundation

public enum HelperState: String, Codable, Sendable {
    /// This build is not signed with a Developer ID, so the privileged helper cannot be authenticated.
    case unsigned
    case notInstalled, needsApproval, ready, unreachable
}

public enum PrimaryAction: Equatable, Sendable {
    case setUp, openLoginItems, updateAll, review, restart, finishUpdate, verifyDisplay, checkNow, chooseDisk, showBackups
    public var title: String {
        switch self {
        case .setUp: return "Finish Setup"
        case .openLoginItems: return "Open Login Items"
        case .updateAll: return "Update All"
        case .review: return "Review Migration"
        case .restart: return "Restart…"
        case .finishUpdate: return "Continue Update"
        case .verifyDisplay: return "Verify Graphics"
        case .checkNow: return "Check Now"
        case .chooseDisk: return "Choose Boot Disk"
        case .showBackups: return "Backups & Restore"
        }
    }
}

public struct StatusInput: Sendable {
    public var inspection: Inspection?
    public var helper: HelperState
    public var offline: Bool
    public var checking: Bool
    public var error: String?
    public init(inspection: Inspection?, helper: HelperState, offline: Bool = false, checking: Bool = false, error: String? = nil) {
        self.inspection = inspection; self.helper = helper; self.offline = offline; self.checking = checking; self.error = error
    }
}

public struct StatusPresentation: Equatable, Sendable {
    public enum Tone: Sendable { case neutral, good, attention, problem }
    public var title: String
    public var detail: String
    public var next: String?
    public var symbol: String
    public var tone: Tone
    public var action: PrimaryAction
    public var actionEnabled: Bool

    init(_ title: String, _ detail: String, next: String? = nil, symbol: String, _ tone: Tone, _ action: PrimaryAction, enabled: Bool = true) {
        self.title = title; self.detail = detail; self.next = next; self.symbol = symbol; self.tone = tone; self.action = action; actionEnabled = enabled
    }

    public static func make(_ s: StatusInput) -> StatusPresentation {
        guard let i = s.inspection else {
            if s.checking { return .init("Checking this Mac", "Reading versions and boot information.", symbol: "magnifyingglass", .neutral, .checkNow, enabled: false) }
            if let e = s.error { return .init("Check failed", e, symbol: "exclamationmark.triangle", .problem, .checkNow) }
            return .init("Not checked yet", "XeBar has not looked at this Mac.", symbol: "questionmark.circle", .neutral, .checkNow)
        }
        if let j = i.journal {
            let kept = j.backupID.map { "Backup \($0) is intact." } ?? "Nothing on this Mac was changed."
            switch j.phase {
            case .awaitingDriverRestart where i.restartPending: return .init("Restart required", "The new extensions are on the boot disk but are not running yet. Graphics is installed after the restart.", symbol: "arrow.clockwise.circle", .attention, .restart)
            case .awaitingFinalRestart where i.restartPending: return .init("Restart required", "Graphics is installed. A restart loads it, then XeBar verifies the result.", symbol: "arrow.clockwise.circle", .attention, .restart)
            case .awaitingRestoreRestart where i.restartPending: return .init("Restart required", "The backup was put back. Restart to use it.", symbol: "arrow.clockwise.circle", .attention, .restart)
            case .awaitingDriverRestart, .awaitingRestoreRestart: return .init("Ready to continue", "The restart is done. The next step still has to run.", symbol: "play.circle", .attention, .finishUpdate)
            case .awaitingFinalRestart: return .init("Ready to verify", "XeBar will test Metal and ask you about the picture.", symbol: "checkmark.shield", .attention, .verifyDisplay)
            case .failed: return .init(j.backupID == nil ? "Update stopped" : "Verification failed", j.failure ?? "The update did not finish.", next: "\(kept) Restore it, or check again once the cause is fixed.", symbol: "exclamationmark.triangle", .problem, .showBackups)
            case .rolledBack: return .init("Previous version restored", j.failure ?? "The update did not finish.", next: kept, symbol: "arrow.uturn.backward.circle", .attention, .checkNow)
            case .cancelled where j.backupID == nil && j.failure != nil && j.failure != XeBarError.cancelled.localizedDescription:
                return .init("Backup incomplete", j.failure ?? "", next: "Nothing was replaced. Fix the cause, then try again.", symbol: "externaldrive.badge.exclamationmark", .problem, .checkNow)
            case .cancelled: return .init("Update cancelled", j.failure ?? "Nothing was replaced.", next: kept, symbol: "xmark.circle", .neutral, .checkNow)
            case .restored: return .init("Backup restored", "The restored drivers are running.", symbol: "arrow.uturn.backward.circle", .good, .checkNow)
            case .preparing, .backingUp, .staging, .swapping, .installingGraphics, .restoring: return .init("Working", "Keep this Mac switched on.", symbol: "gearshape.2", .neutral, .updateAll, enabled: false)
            case .knownGood: break
            }
        }
        let a = i.assessment
        if s.helper != .ready, !a.blockers.contains(where: { [.hardware, .operatingSystem].contains($0.code) }) {
            switch s.helper {
            case .unsigned: return .init("Inspection only", "This is a development build without a Developer ID signature. It can read this Mac but cannot change it.", next: "Install a signed release to use Update All.", symbol: "eye", .neutral, .checkNow)
            case .notInstalled: return .init("One step left", "XeBar needs its helper to read the boot disk and make backups. macOS will ask you to allow it.", symbol: "lock.shield", .attention, .setUp)
            case .needsApproval: return .init("Waiting for your approval", "Turn on XeBar under Login Items & Extensions in System Settings.", symbol: "lock.shield", .attention, .openLoginItems)
            default: return .init("Helper not responding", "The boot disk cannot be checked right now. Nothing was changed.", next: "Check again. If this continues, restart this Mac.", symbol: "exclamationmark.triangle", .problem, .checkNow)
            }
        }
        if i.selectionReason != nil { return .init("Choose the boot disk", i.selectionReason!, next: "Nothing is written until the disk is confirmed.", symbol: "externaldrive.badge.questionmark", .attention, .chooseDisk) }
        switch a.status {
        case .blocked:
            let b = a.blockers.first
            return .init("Update blocked", b?.reason ?? "This Mac cannot be updated right now.", next: "Nothing was changed. \(b?.next ?? "")", symbol: "hand.raised", .problem, .checkNow)
        case .restartRequired: return .init("Restart required", a.notes.last ?? "A newer extension is waiting for a restart.", symbol: "arrow.clockwise.circle", .attention, .restart)
        case .reviewMigration: return .init("Review migration", "This update replaces the older signing method. It needs your approval once.", symbol: "doc.text.magnifyingglass", .attention, .review, enabled: !s.offline)
        case .updateAvailable: return .init("Update available", s.offline ? "Connect to the internet to download it." : "A reviewed combination is ready to install.", symbol: "arrow.down.circle", .attention, .updateAll, enabled: !s.offline)
        case .upToDate:
            return s.offline ? .init("Up to date when last checked", "GitHub could not be reached, so newer releases may exist.", symbol: "wifi.slash", .neutral, .checkNow)
                : .init("Up to date", "This is the newest reviewed combination, and its files match.", symbol: "checkmark.circle", .good, .checkNow)
        }
    }
}

public struct ProgressStep: Equatable, Sendable, Identifiable {
    public enum State: Sendable { case done, active, waiting, failed }
    public var title: String
    public var state: State
    public var id: String { title }

    public static func steps(journal: Journal?, plan: UpdatePlan?, downloading: Bool, restartPending: Bool) -> [ProgressStep] {
        guard let plan = journal?.plan ?? plan else {
            guard let j = journal, [.restoring, .awaitingRestoreRestart, .restored].contains(j.phase) else { return [] }
            return [.init(title: "Put back the backup", state: j.phase == .restoring ? .active : .done),
                    .init(title: "Restart", state: j.phase == .restoring ? .waiting : restartPending ? .active : .done)]
        }
        var titles = ["Download and check files", "Back up the boot disk and Graphics"]
        if plan.touchesEFI { titles += ["Update the boot disk", "Restart"] }
        if plan.touchesGraphics { titles += ["Install Graphics", "Restart to load Graphics"] }
        titles.append("Verify graphics")
        func at(_ t: String) -> Int { titles.firstIndex(of: t) ?? titles.count - 1 }
        var active = 0, failed = false
        if !downloading, let j = journal {
            switch j.phase {
            case .preparing, .backingUp, .cancelled: active = 1; failed = j.phase == .cancelled
            case .staging, .swapping, .rolledBack: active = at("Update the boot disk"); failed = j.phase == .rolledBack
            case .awaitingDriverRestart: active = restartPending ? at("Restart") : at("Install Graphics")
            case .installingGraphics: active = at("Install Graphics")
            case .awaitingFinalRestart: active = restartPending ? at("Restart to load Graphics") : titles.count - 1
            case .failed: active = j.graphicsAttempted ? titles.count - 1 : at("Restart"); failed = true
            case .knownGood: active = titles.count
            default: active = 0
            }
        }
        return titles.enumerated().map { ProgressStep(title: $1, state: $0 < active ? .done : $0 == active ? (failed ? .failed : .active) : .waiting) }
    }
}

public struct ComponentRow: Equatable, Sendable, Identifiable {
    public var component: Component
    public var installed: String
    public var compatible: String
    /// Release seen upstream that has not been reviewed yet.
    public var awaitingReview: String?
    public var note: String?
    public var id: String { component.rawValue }

    public static func rows(_ i: Inspection?, upstream: [Component: UpstreamStatus]) -> [ComponentRow] {
        guard let i else { return [] }
        let stack = i.assessment.stack
        func row(_ c: Component, _ installed: String?, _ target: Version?, _ note: String?) -> ComponentRow {
            var pending: String?
            if let latest = upstream[c]?.latest, let target, latest > target { pending = latest.description }
            return ComponentRow(component: c, installed: installed ?? "Unknown", compatible: target?.description ?? "None", awaitingReview: pending, note: note)
        }
        let kernel = i.host.kernelVersion
        func onDisk(_ c: Component) -> String? { i.installed?.active(c, kernel: kernel).first?.version }
        let loaded = i.host.loadedVersion(.whateverXe)?.description
        let disk = onDisk(.whateverXe)
        let mismatch = disk != nil && loaded != nil && disk != loaded ? "\(loaded!) is running" : nil
        let graphicsNote = i.graphics.receiptsDisagree ? "Receipts disagree" : i.graphics.receiptVersion != nil && !i.graphics.isPresent ? "Files are missing" : nil
        var rows = [row(.whateverXe, disk ?? loaded, stack?.whateverXe, mismatch), row(.graphics, i.graphics.receiptVersion?.description ?? (i.graphics.isPresent ? nil : "Not installed"), stack?.graphics, graphicsNote)]
        for change in i.assessment.plan?.changes ?? [] where ![.whateverXe, .graphics].contains(change.component) {
            rows.append(ComponentRow(component: change.component, installed: change.from ?? "Not installed", compatible: change.to?.description ?? "Removed", awaitingReview: nil, note: nil))
        }
        return rows
    }
}
