import AppKit
import Foundation
import Observation
import SwiftUI
import ServiceManagement
@preconcurrency import UserNotifications
import XeBarCore
import XeBarSystem

/// Where operations run: the real helper, or a disposable simulated computer.
protocol Backend: Sendable {
    func state() -> HelperState
    func send(_ request: HelperRequest, authorization: Data) async throws -> HelperResponse
    func deliver(_ releases: [CatalogRelease], authorization: Data, progress: @escaping @Sendable (Int64) -> Void) async throws
}

struct LiveBackend: Backend {
    let helper: HelperClient, http: LiveHTTP, downloads: URL
    func state() -> HelperState { helper.state() }
    func send(_ request: HelperRequest, authorization: Data) async throws -> HelperResponse { try await helper.send(request, authorization: authorization) }
    func deliver(_ releases: [CatalogRelease], authorization: Data, progress: @escaping @Sendable (Int64) -> Void) async throws {
        var finished: Int64 = 0
        for r in releases {
            if case .flag(true) = try await helper.send(.hasPayload(sha256: r.sha256)) {} else {
                let base = finished
                let file = try await http.download(r, to: downloads) { progress(base + $0) }
                try Task.checkCancellation()
                try await helper.deliver(file, sha256: r.sha256, authorization: authorization)
            }
            finished += r.size
            progress(finished)
        }
        try? FileManager.default.removeItem(at: downloads)
    }
}

struct SimulationBackend: Backend {
    let machine: SimulatedMachine
    func state() -> HelperState { .ready }
    func send(_ request: HelperRequest, authorization: Data) async throws -> HelperResponse {
        let e = machine.engine()
        switch request {
        case .inspect: return .inspection(try await e.inspect())
        case .journal: return .journal(e.currentJournal())
        case .cancel: return .done
        case .resume: return .journal(try await e.resume())
        case .hasPayload(let s): return .flag(await e.hasPayload(sha256: s))
        case .importCatalog: return .done
        case .confirmTarget(let u): return .inspection(try await e.confirmTarget(u))
        case .backup: return .backup(try await e.backupOnly())
        case .start(let d, let t): return .journal(try await e.start(planDigest: d, trustApproved: t))
        case .complete(let m, let d): return .journal(try await e.complete(metal: m, displayUsable: d))
        case .restore(let id): return .journal(try await e.restore(id))
        case .createFallback(let b, let p): try await e.createFallback(backupID: b, partitionUUID: p); return .done
        case .acknowledge: try await e.acknowledge(); return .done
        case .revealBootDisk: return .path(machine.efi.path)
        case .ejectBootDisk: return .done
        }
    }
    func deliver(_ releases: [CatalogRelease], authorization: Data, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let engine = machine.engine()
        guard let plan = try await engine.inspect().assessment.plan else { return }
        try await machine.deliverPayloads(for: plan, to: engine)
        progress(releases.reduce(0) { $0 + $1.size })
    }
}

public enum Page: Equatable, Sendable { case main, review, backups, fallback, verify, chooseDisk, details }

@MainActor @Observable
public final class AppModel {
    public private(set) var inspection: Inspection?
    public private(set) var upstream: [Component: UpstreamStatus] = [:]
    public private(set) var helper: HelperState
    public private(set) var isChecking = false
    /// Non-nil while something is running. Every action that writes is disabled meanwhile.
    public private(set) var activity: String?
    public private(set) var liveJournal: Journal?
    public private(set) var downloaded: Int64 = 0
    public private(set) var downloadTotal: Int64 = 0
    public private(set) var lastScan: Date?
    public private(set) var log: [String] = []
    public private(set) var newerApp: Version?
    public private(set) var isSimulation = false
    public var error: String?
    public var page: Page = .main
    public var trustApproved = false
    public private(set) var metal: MetalReport?

    private var backend: Backend
    private let client = HelperClient()
    private let http = LiveHTTP()
    private var monitor: ReleaseMonitor
    private var catalogs: CatalogStore
    private let support: URL
    private let authorization = AdminAuthorization()
    private var work: Task<Void, Never>?
    private var schedule: Task<Void, Never>?
    private var simulated: SimulatedMachine?

    public static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"

    public init() {
        support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("XeBar")
        let live = LiveBackend(helper: client, http: http, downloads: support.appendingPathComponent("Downloads"))
        backend = live
        helper = live.state()
        catalogs = CatalogStore(directory: support)
        monitor = ReleaseMonitor(http: http, directory: support)
    }

    /// For previews and tests: a fixed state, with nothing running.
    init(preview inspection: Inspection?, helper: HelperState, machine: SimulatedMachine? = nil, page: Page = .main) {
        support = FileManager.default.temporaryDirectory
        backend = LiveBackend(helper: client, http: http, downloads: support)
        self.inspection = inspection
        self.helper = helper
        self.page = page
        catalogs = machine?.catalogs ?? CatalogStore(directory: support)
        monitor = ReleaseMonitor(http: http, directory: support)
        lastScan = Date()
        if let machine { simulated = machine; backend = SimulationBackend(machine: machine); isSimulation = true }
    }

    // MARK: Derived state

    public var isOffline: Bool { !upstream.isEmpty && upstream.values.allSatisfy { $0.problem?.hasPrefix("Network error") == true } }
    public var status: StatusPresentation { .make(.init(inspection: inspection, helper: helper, offline: isOffline && !isSimulation, checking: isChecking, error: error)) }
    public var isBusy: Bool { activity != nil }
    public var rows: [ComponentRow] { ComponentRow.rows(inspection, upstream: upstream) }
    public var steps: [ProgressStep] {
        let journal = isBusy ? liveJournal : inspection?.journal
        guard isBusy || journal.map({ !$0.phase.isFinished }) == true else { return [] }
        return ProgressStep.steps(journal: journal, plan: inspection?.assessment.plan, downloading: isBusy && journal == nil, restartPending: isBusy ? false : inspection?.restartPending ?? false)
    }
    public var lastBackup: BackupManifest? { inspection?.backups.first }
    /// Cancelling stays possible until the first file is replaced.
    public var canCancel: Bool { isBusy && work != nil && [nil, .preparing, .backingUp, .staging].contains(liveJournal?.phase) }
    public var hasPendingWork: Bool { inspection?.journal.map { !$0.phase.isFinished } ?? false }

    func note(_ s: String) {
        log.append("\(Date().formatted(.iso8601)) \(s)")
        if log.count > 500 { log.removeFirst(log.count - 500) }
    }

    // MARK: Lifecycle

    public func start() {
        guard schedule == nil else { return }
        schedule = Task { [weak self] in
            await self?.check()
            await self?.resumeAfterRestart()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(86_400))
                await self?.check()
            }
        }
    }

    public func check() async {
        guard !isChecking, !isBusy else { return }
        isChecking = true
        error = nil
        defer { isChecking = false }
        if !isSimulation { upstream = await monitor.refresh(); await refreshCatalog(); await checkForNewApp() }
        await inspect()
        notifyIfNeeded()
    }

    private func refreshCatalog() async {
        do {
            let r = try await http.get(XeBarIdentity.catalogURL, headers: ["User-Agent": "XeBar"])
            if r.status == 200 { try catalogs.accept(r.body); note("Compatibility catalog verified") } else { note("Catalog answered with status \(r.status)") }
        } catch { note("Catalog: \(error.localizedDescription)") }
        // The helper verifies the same signed bytes again before using them.
        if backend.state() == .ready, let data = catalogs.current()?.data {
            do { _ = try await backend.send(.importCatalog(data), authorization: Data()) } catch { note("Helper catalog: \(error.localizedDescription)") }
        }
    }

    static let isPersonal = CodeIdentity.signer() == .personal
    public static let appPage = isPersonal ? XeBarIdentity.installPage : XeBarIdentity.releasesPage

    private func checkForNewApp() async {
        if Self.isPersonal {
            // The install command names the version it installs.
            guard let r = try? await http.get(XeBarIdentity.installerURL, headers: ["User-Agent": "XeBar"]), r.status == 200,
                  let v = XeBarIdentity.installerVersion(String(decoding: r.body, as: UTF8.self)), let mine = Version(Self.version) else { return }
            newerApp = v > mine ? v : nil
            return
        }
        let url = URL(string: "https://api.github.com/repos/\(XeBarIdentity.repository)/releases/latest")!
        guard let r = try? await http.get(url, headers: ["Accept": "application/vnd.github+json", "User-Agent": "XeBar"]), r.status == 200,
              let release = try? JSONDecoder().decode(UpstreamRelease.self, from: r.body), let v = release.version, let mine = Version(Self.version) else { return }
        newerApp = v > mine && release.assets.contains { $0.name == "XeBar.dmg" } ? v : nil
    }

    private func inspect() async {
        helper = backend.state()
        do {
            if helper == .ready {
                guard case .inspection(let i) = try await backend.send(.inspect, authorization: Data()) else { return }
                inspection = i
            } else {
                // Without the helper: read what an ordinary app can read, and never write.
                let probe = LiveProbe()
                let engine = UpdateEngine(store: support, systemRoot: URL(fileURLWithPath: "/"), catalogs: catalogs,
                                          dependencies: .init(probe: probe, volumes: MountedOnlyVolumes(), installer: LiveInstaller(), validator: LiveValidator(store: support)))
                var i = try await engine.inspect()
                i.journal = nil
                inspection = i
            }
            lastScan = Date()
            note("Checked: \(status.title)")
        } catch {
            if helper == .ready { helper = .unreachable }
            self.error = error.localizedDescription
            note(error.localizedDescription)
        }
    }

    // MARK: Actions

    public func perform(_ action: PrimaryAction) {
        switch action {
        case .setUp: setUpHelper()
        case .openLoginItems: HelperClient.openLoginItems()
        case .updateAll: updateAll()
        case .review: trustApproved = false; page = .review
        case .restart: restart()
        case .finishUpdate: run("Continuing the update") { try await self.request(.resume) }
        case .verifyDisplay: metal = nil; page = .verify; Task { metal = await Task.detached { MetalCheck.run() }.value }
        case .checkNow: Task { if inspection?.journal?.phase.isFinished == true { await clearFinished() }; await check() }
        case .chooseDisk: page = .chooseDisk
        case .showBackups: page = .backups
        }
    }

    private func clearFinished() async {
        guard helper == .ready, let phase = inspection?.journal?.phase, phase != .knownGood else { return }
        do { try await request(.acknowledge) } catch { self.error = error.localizedDescription }
    }

    public func setUpHelper() {
        do { try client.register() } catch {
            note("Helper registration: \(error.localizedDescription)")
            if Self.isPersonal { self.error = error.localizedDescription; return }
        }
        helper = client.state()
        if helper == .needsApproval { HelperClient.openLoginItems() }
        Task {
            // Pick up the approval without asking the owner to come back and press a button.
            for _ in 0..<60 where helper != .ready { try? await Task.sleep(for: .seconds(2)); helper = client.state() }
            if helper == .ready { await check() } else if helper == .notInstalled { error = "macOS did not install the helper. Move XeBar to the Applications folder and try again." }
        }
    }

    public func removeHelper() { Task { do { try await client.unregister(); helper = client.state(); await inspect() } catch { self.error = error.localizedDescription } } }

    @discardableResult
    private func request(_ r: HelperRequest) async throws -> HelperResponse {
        let token = isSimulation || !r.needsAuthorization ? Data() : try authorization.request()
        return try await backend.send(r, authorization: token)
    }

    /// Runs one operation at a time and mirrors the helper's journal while it works.
    private func run(_ title: String, _ body: @escaping @MainActor () async throws -> Void) {
        guard !isBusy else { return }
        activity = title
        error = nil
        liveJournal = nil
        note(title)
        let startedAt = Date()
        work = Task {
            let poll = Task { [backend] in
                while !Task.isCancelled {
                    if case .journal(let j)? = try? await backend.send(.journal, authorization: Data()), let j, j.updatedAt > startedAt.addingTimeInterval(-1) { liveJournal = j }
                    try? await Task.sleep(for: .milliseconds(700))
                }
            }
            do { try await body() } catch is CancellationError { self.error = XeBarError.cancelled.localizedDescription } catch {
                self.error = error.localizedDescription
                note(error.localizedDescription)
            }
            poll.cancel()
            work = nil
            await inspect()
            activity = nil
            liveJournal = nil
            announce(status)
        }
    }

    public func updateAll() {
        guard let plan = inspection?.assessment.plan, inspection?.assessment.blockers.isEmpty == true, let catalog = catalogs.current()?.catalog else { return }
        guard plan.trustApproval == nil || trustApproved else { page = .review; return }
        let approved = trustApproved
        page = .main
        let releases = plan.payloads(in: catalog)
        downloadTotal = releases.reduce(0) { $0 + $1.size }
        downloaded = 0
        run("Updating") { [self] in
            let token = isSimulation ? Data() : try authorization.request()
            try await backend.deliver(releases, authorization: token) { n in Task { @MainActor in self.downloaded = n } }
            try Task.checkCancellation()
            try await request(.start(planDigest: plan.digest, trustApproved: approved))
        }
    }

    public func cancel() {
        guard canCancel else { return }
        note("Cancel requested")
        Task { _ = try? await backend.send(.cancel, authorization: Data()) }
        if liveJournal == nil { work?.cancel() }
    }

    private func resumeAfterRestart() async {
        guard helper == .ready, let i = inspection, let j = i.journal, j.phase.needsRestart, !i.restartPending else { return }
        if j.phase == .awaitingFinalRestart { perform(.verifyDisplay); notify("Check your display", "XeBar needs one answer to finish verifying the graphics update.") }
        else { perform(.finishUpdate) }
    }

    public func backUpNow() { run("Backing up") { try await self.request(.backup) } }
    public func restore(_ id: String) { page = .main; run("Restoring the backup") { try await self.request(.restore(backupID: id)) } }
    public func confirmTarget(_ uuid: String) { page = .main; run("Confirming the boot disk") { try await self.request(.confirmTarget(uuid: uuid)) } }
    public func createFallback(_ backup: String, on uuid: String) { page = .backups; run("Preparing the fallback disk") { try await self.request(.createFallback(backupID: backup, partitionUUID: uuid)) } }
    public func finishVerification(displayUsable: Bool) {
        guard let metal else { return }
        page = .main
        run("Verifying") { try await self.request(.complete(metal, displayUsable: displayUsable)) }
    }

    public func revealBootDisk() {
        Task { do { if case .path(let p) = try await request(.revealBootDisk) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)]) } } catch { self.error = error.localizedDescription } }
    }
    public func ejectBootDisk() { Task { do { try await request(.ejectBootDisk) } catch { self.error = error.localizedDescription } } }

    /// Asks macOS to restart. macOS shows its own dialog, and open apps can still object.
    public func restart() {
        if let simulated { simulated.reboot(); Task { await inspect(); await resumeAfterRestart() }; return }
        let alert = NSAlert()
        alert.messageText = "Restart this Mac now?"
        alert.informativeText = "Save your work first. Keep the recovery guide open on another device. XeBar continues after you log in\(launchesAtLogin ? "." : " and open it again.")"
        alert.addButton(withTitle: "Restart")
        alert.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        var failure: NSDictionary?
        NSAppleScript(source: "tell application \"System Events\" to restart")?.executeAndReturnError(&failure)
        if failure != nil { error = "macOS did not allow XeBar to restart. Choose Restart from the Apple menu." }
    }

    // MARK: Files

    private func save(_ name: String, _ write: @escaping (URL) throws -> Void) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try write(url); NSWorkspace.shared.activateFileViewerSelecting([url]) } catch { self.error = error.localizedDescription }
    }

    public func exportDiagnostics() {
        let text = Diagnostics.report(inspection, upstream: upstream, appVersion: Self.version, log: log)
        save("XeBar diagnostics.txt") { try Data(text.utf8).write(to: $0) }
    }

    private var backupStore: BackupStore { BackupStore(root: (simulated?.storeRoot ?? URL(fileURLWithPath: XeBarIdentity.storePath)).appendingPathComponent("Backups")) }

    /// Administrators can read backups, so exporting needs no elevated privileges.
    public func exportBackup(_ backup: BackupManifest) {
        let store = backupStore
        save("XeBar backup \(backup.id)") { url in
            try store.verify(backup.id)
            try SafeFiles.copyTree(store.folder(backup.id), to: url)
        }
    }

    public func openRecoveryGuide(_ backup: BackupManifest) {
        save("XeBar recovery guide.txt") { try Data(RecoveryGuide.text(backup).utf8).write(to: $0) }
    }

    // MARK: Login item and notices

    public var launchesAtLogin: Bool { SMAppService.mainApp.status == .enabled }
    public func setLaunchAtLogin(_ on: Bool) {
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch { self.error = error.localizedDescription }
    }

    private func announce(_ s: StatusPresentation) {
        AccessibilityNotification.Announcement("\(s.title). \(s.detail)").post()
    }

    private func notifyIfNeeded() {
        guard !isSimulation, let plan = inspection?.assessment.plan, inspection?.assessment.blockers.isEmpty == true else { return }
        let key = "notifiedPlan"
        guard UserDefaults.standard.string(forKey: key) != plan.stackID else { return }
        UserDefaults.standard.set(plan.stackID, forKey: key)
        notify("Graphics update available", "WhateverXe \(plan.whateverXe) with Graphics \(plan.graphics) is ready to review.")
    }

    private func notify(_ title: String, _ body: String) {
        guard !isSimulation, Bundle.main.bundleIdentifier != nil, UserDefaults.standard.object(forKey: "notifications") as? Bool ?? true else { return }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert]) { ok, _ in
            guard ok else { return }
            let c = UNMutableNotificationContent()
            c.title = title
            c.body = body
            center.add(UNNotificationRequest(identifier: title, content: c, trigger: nil))
        }
    }

    // MARK: Simulation

    /// Replaces the real computer with a disposable one until the app quits.
    public func startSimulation(_ variant: SimulatedMachine.AMFIVariant) {
        guard !isBusy, !hasPendingWork || isSimulation else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("XeBar Simulation \(UUID().uuidString)")
        do {
            let m = try SimulatedMachine(at: folder, amfi: variant)
            simulated = m
            backend = SimulationBackend(machine: m)
            catalogs = m.catalogs
            upstream = [:]
            isSimulation = true
            page = .main
            Task { await inspect() }
        } catch { self.error = error.localizedDescription }
    }

    public func endSimulation() {
        if let simulated { try? FileManager.default.removeItem(at: simulated.base) }
        simulated = nil
        isSimulation = false
        catalogs = CatalogStore(directory: support)
        backend = LiveBackend(helper: client, http: http, downloads: support.appendingPathComponent("Downloads"))
        page = .main
        inspection = nil
        Task { await check() }
    }
}
