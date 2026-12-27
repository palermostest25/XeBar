import SwiftUI
import XeBarCore
import XeBarSystem

extension StatusPresentation.Tone {
    var color: Color { switch self { case .neutral: return .secondary; case .good: return .green; case .attention: return .accentColor; case .problem: return .orange } }
}

/// The menu bar window. One page at a time, so nothing depends on sheets.
public struct PopoverView: View {
    @Bindable var model: AppModel
    @AppStorage("welcomed") private var welcomed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    public init(model: AppModel) { self.model = model }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.isSimulation {
                HStack {
                    Label("Simulation. This Mac is not being changed.", systemImage: "testtube.2")
                    Spacer()
                    Button("End") { model.endSimulation() }.buttonStyle(.link)
                }
                .font(.callout).padding(.horizontal, 16).padding(.vertical, 8).background(.yellow.opacity(0.25))
            }
            Group {
                switch model.page {
                case .main: if welcomed || model.isSimulation { MainPage(model: model) } else { WelcomePage(model: model) { welcomed = true } }
                case .review: ReviewPage(model: model)
                case .backups: BackupsPage(model: model)
                case .fallback: FallbackPage(model: model)
                case .verify: VerifyPage(model: model)
                case .chooseDisk: ChooseDiskPage(model: model)
                case .details: DetailsPage(model: model)
                }
            }
            .padding(16)
        }
        .frame(width: 360)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: model.page)
    }
}

struct PageHeader: View {
    let title: String, model: AppModel
    var back: Page = .main
    var body: some View {
        HStack(spacing: 8) {
            Button { model.page = back } label: { Image(systemName: "chevron.left") }
                .buttonStyle(.borderless).keyboardShortcut(.cancelAction).accessibilityLabel("Back")
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
        }
    }
}

struct WelcomePage: View {
    let model: AppModel
    let done: () -> Void
    @State private var login = true
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Welcome to XeBar").font(.headline).accessibilityAddTraits(.isHeader)
            Text("XeBar keeps the Intel graphics drivers on this Mac up to date and makes a full backup before every change.")
            Toggle("Open XeBar when I log in", isOn: $login)
            Text("Updates need restarts. When XeBar opens at login it continues by itself. Otherwise it continues the next time you open it.")
                .font(.callout).foregroundStyle(.secondary)
            Button { model.setLaunchAtLogin(login); done() } label: { Text("Continue").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct MainPage: View {
    let model: AppModel
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let status = model.status
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.inspection?.host.gpus.first?.name ?? "Graphics").font(.headline).accessibilityAddTraits(.isHeader)
                Text(model.inspection?.host.osName ?? "macOS version not read yet").font(.callout).foregroundStyle(.secondary)
            }
            if model.isBusy || !model.steps.isEmpty { ProgressSection(model: model) }
            if !model.isBusy { StatusSection(status: status, error: model.inspection == nil ? nil : model.error) }
            if !model.rows.isEmpty { VersionTable(rows: model.rows) }

            Button { model.perform(status.action) } label: { Text(model.isBusy ? (model.activity ?? "Working") : status.action.title).frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
                .disabled(model.isBusy || model.isChecking || !status.actionEnabled)

            VStack(alignment: .leading, spacing: 3) {
                LabeledContent("Last backup") { date(model.lastBackup?.createdAt, none: "None yet") }
                LabeledContent("Last check") { date(model.lastScan, none: "Never") }
            }
            .font(.callout).foregroundStyle(.secondary)

            if let v = model.newerApp { Link("XeBar \(v.description) is available", destination: XeBarIdentity.releasesPage).font(.callout) }
            Divider()
            VStack(alignment: .leading, spacing: 2) {
                if status.action != .checkNow { MenuRow("Check Now", key: "r") { model.perform(.checkNow) }.disabled(model.isBusy || model.isChecking) }
                MenuRow("Backups & Restore", key: "b") { model.page = .backups }.disabled(model.isBusy)
                MenuRow("Details", key: "i") { model.page = .details }
                MenuRow("Settings…", key: ",") { NSApp.activate(ignoringOtherApps: true); openSettings() }
                MenuRow("Quit XeBar", key: "q") { NSApp.terminate(nil) }.disabled(model.isBusy && !model.canCancel)
            }
        }
    }

    @ViewBuilder func date(_ d: Date?, none: String) -> some View {
        if let d { Text(d, format: .dateTime.day().month().hour().minute()) } else { Text(none) }
    }
}

struct MenuRow: View {
    let title: String, key: KeyEquivalent, action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled
    init(_ title: String, key: KeyEquivalent, action: @escaping () -> Void) { self.title = title; self.key = key; self.action = action }
    var body: some View {
        Button(action: action) {
            HStack { Text(title); Spacer(); Text("⌘\(String(key.character).uppercased())").foregroundStyle(.tertiary).accessibilityHidden(true) }
                .padding(.vertical, 4).padding(.horizontal, 6).contentShape(Rectangle())
                .background(hover && enabled ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain).keyboardShortcut(key).onHover { hover = $0 }.padding(.horizontal, -6)
        .opacity(enabled ? 1 : 0.4)
    }
}

struct StatusSection: View {
    let status: StatusPresentation
    var error: String?
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: status.symbol).foregroundStyle(status.tone.color).imageScale(.large).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(status.title).fontWeight(.semibold)
                Text(status.detail).fixedSize(horizontal: false, vertical: true)
                if let next = status.next, !next.isEmpty { Text(next).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                if let error, error != status.detail { Text(error).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct VersionTable: View {
    let rows: [ComponentRow]
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(row.component.title)
                        Spacer()
                        Text(row.installed)
                        if row.installed != row.compatible { Image(systemName: "arrow.right").foregroundStyle(.secondary).imageScale(.small); Text(row.compatible).fontWeight(.semibold) }
                    }
                    .monospacedDigit()
                    if let extra = extra(row) { Text(extra).font(.caption).foregroundStyle(.secondary) }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(row.component.title), installed \(row.installed), compatible \(row.compatible)\(extra(row).map { ". \($0)" } ?? "")")
            }
        }
    }
    func extra(_ row: ComponentRow) -> String? { row.note ?? row.awaitingReview.map { "\($0) is out and has not been reviewed yet" } }
}

struct ProgressSection: View {
    let model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(model.steps) { step in
                HStack(spacing: 8) {
                    Group {
                        switch step.state {
                        case .done: Image(systemName: "checkmark").foregroundStyle(.green)
                        case .active: if model.isBusy { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.right").foregroundStyle(.tint) }
                        case .waiting: Image(systemName: "circle").foregroundStyle(.tertiary)
                        case .failed: Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                        }
                    }
                    .frame(width: 18)
                    Text(step.title).fontWeight(step.state == .active ? .semibold : .regular).foregroundStyle(step.state == .waiting ? .secondary : .primary)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(step.title)
                .accessibilityValue(step.state == .done ? "Done" : step.state == .active ? "In progress" : step.state == .failed ? "Failed" : "Waiting")
            }
            if model.steps.isEmpty, model.isBusy { HStack { ProgressView().controlSize(.small); Text(model.activity ?? "Working") } }
            // Real bytes only; other steps have no meaningful percentage.
            if model.isBusy, model.liveJournal == nil, model.downloadTotal > 0, model.downloaded > 0, model.downloaded < model.downloadTotal {
                ProgressView(value: Double(model.downloaded), total: Double(model.downloadTotal)) {
                    Text("\(model.downloaded.formatted(.byteCount(style: .file))) of \(model.downloadTotal.formatted(.byteCount(style: .file)))").font(.caption)
                }
            }
            if model.canCancel { Button("Cancel") { model.cancel() }.controlSize(.small) }
        }
    }
}

struct ReviewPage: View {
    @Bindable var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PageHeader(title: "Review migration", model: model)
            if let plan = model.inspection?.assessment.plan {
                Text("Newer graphics drivers use a separate, visible trust file instead of the modified AMFIPass. This happens once.").fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        section("What changes") {
                            ForEach(plan.changes) { c in
                                Text(c.action == .remove ? "Stop using \(c.component.title) \(c.from ?? "")" : c.from == nil ? "Add \(c.component.title) \(c.to?.description ?? "")" : "Update \(c.component.title) \(c.from!) to \(c.to?.description ?? "")")
                            }
                        }
                        section("OpenCore configuration") { ForEach(Array(plan.configEdits.enumerated()), id: \.offset) { Text($1.summary) } }
                        section("What stays the same") { Text("Your display settings, USB mapping, Mac identity, security settings and other systems’ boot loaders.") }
                        if let note = model.inspection?.assessment.notes.first { section("Good to know") { Text(note) } }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 210)
                if let trust = plan.trustApproval {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("New system-wide trust", systemImage: "key").fontWeight(.semibold)
                        Text(trust.grants).fixedSize(horizontal: false, vertical: true)
                        Toggle("I trust \(trust.signer) with this access", isOn: $model.trustApproved)
                    }
                    .padding(12).background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                }
                Text("If the screen stays black after a restart, you will need a way back in. Prepare a fallback USB first.").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Prepare Fallback…") { model.page = .fallback }
                    Spacer()
                    Button("Approve & Update") { model.updateAll() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        .disabled(plan.trustApproval != nil && !model.trustApproved || model.isBusy)
                }
            } else { Text("There is nothing to review.") }
        }
    }
    func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 4) { Text(title).font(.callout).foregroundStyle(.secondary); content().fixedSize(horizontal: false, vertical: true) }
    }
}

struct BackupsPage: View {
    let model: AppModel
    @State private var confirming: BackupManifest?
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PageHeader(title: "Backups & Restore", model: model)
            if let b = confirming {
                Text("Restore \(b.summary)?").fontWeight(.semibold)
                Text("XeBar first backs up the current state, then puts back the graphics extensions, their OpenCore entries and the Graphics files from this backup. Unrelated changes you made since then are kept. A restart is needed.").fixedSize(horizontal: false, vertical: true)
                HStack { Button("Cancel") { confirming = nil }; Spacer(); Button("Restore") { model.restore(b.id) }.buttonStyle(.borderedProminent) }
            } else {
                let backups = model.inspection?.backups ?? []
                if backups.isEmpty {
                    Text("No backups yet. XeBar makes one before every update, or you can make one now.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(backups) { b in
                                HStack(alignment: .firstTextBaseline) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 4) {
                                            Text(b.createdAt, format: .dateTime.day().month().year().hour().minute()).fontWeight(.medium)
                                            if b.knownGood { Image(systemName: "checkmark.seal").foregroundStyle(.green).accessibilityLabel("Verified working") }
                                        }
                                        Text(b.summary).font(.callout)
                                        Text("\(b.reason) · \(b.totalSize.formatted(.byteCount(style: .file)))").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Menu {
                                        Button("Restore…") { confirming = b }
                                        Button("Export a Copy…") { model.exportBackup(b) }
                                        Button("Save Recovery Guide…") { model.openRecoveryGuide(b) }
                                    } label: { Image(systemName: "ellipsis.circle") }
                                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("Actions for this backup")
                                }
                            }
                        }
                    }
                    .frame(height: min(CGFloat(backups.count) * 62, 260))
                    Text("Backups are stored on this Mac. Export a copy to another disk so that it survives a disk failure.").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let e = model.error { Text(e).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
                HStack {
                    Button("Back Up Now") { model.backUpNow() }.disabled(model.isBusy || model.helper != .ready || model.inspection?.targetUUID == nil || model.hasPendingWork)
                    Button("Prepare Fallback…") { model.page = .fallback }.disabled(model.isBusy || model.helper != .ready)
                }
                if model.isBusy { ProgressSection(model: model) }
            }
        }
    }
}

struct DiskRow: View {
    let p: DiskPartition
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("\(p.diskName)\(p.volumeName.map { " (\($0))" } ?? "")")
            Text("\(p.device) · \(p.size.formatted(.byteCount(style: .file))) · \(p.isExternal ? "External" : "Internal")").font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct FallbackPage: View {
    let model: AppModel
    @State private var chosen: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PageHeader(title: "Prepare a fallback disk", model: model, back: .backups)
            Text("XeBar copies your working boot files and offline recovery instructions to a spare FAT32 USB drive. It never formats a drive and never replaces boot files that are already there.").fixedSize(horizontal: false, vertical: true)
            let spare = (model.inspection?.candidates ?? []).filter { $0.inventory == nil && $0.partition.uuid != model.inspection?.targetUUID && ($0.partition.isExternal || $0.partition.content != "EFI") }.map(\.partition)
            if let backup = model.lastBackup {
                if spare.isEmpty { Text("No suitable spare drive is connected. Connect one, then choose Check Now.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true); Button("Check Now") { Task { await model.check() } } }
                else {
                    Picker("Drive", selection: $chosen) { ForEach(spare) { DiskRow(p: $0).tag(Optional($0.uuid)) } }.pickerStyle(.radioGroup).labelsHidden()
                    Text("To use it, press F12 at the Dell logo and choose the USB drive.").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("Copy to This Drive") { if let chosen { model.createFallback(backup.id, on: chosen) } }.buttonStyle(.borderedProminent).disabled(chosen == nil || model.isBusy)
                }
            } else {
                Text("Make a backup first. The fallback is a copy of it.").foregroundStyle(.secondary)
                Button("Back Up Now") { model.backUpNow() }.disabled(model.isBusy || model.helper != .ready)
            }
            if model.isBusy { ProgressSection(model: model) }
        }
    }
}

struct VerifyPage: View {
    let model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PageHeader(title: "Verify graphics", model: model)
            if let m = model.metal {
                Label(m.workloadPassed && m.isIntel ? "Metal test passed on \(m.deviceName)" : "Metal test failed", systemImage: m.workloadPassed && m.isIntel ? "checkmark.circle" : "exclamationmark.triangle")
                Text(m.detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text("Is the picture on your display normal?").fontWeight(.semibold)
                Text("Look for flicker, wrong colors or a wrong resolution.").foregroundStyle(.secondary)
                HStack { Button("No") { model.finishVerification(displayUsable: false) }; Spacer(); Button("Yes, It Looks Right") { model.finishVerification(displayUsable: true) }.buttonStyle(.borderedProminent) }
            } else { HStack { ProgressView().controlSize(.small); Text("Testing Metal") } }
        }
    }
}

struct ChooseDiskPage: View {
    let model: AppModel
    @State private var chosen: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PageHeader(title: "Choose the boot disk", model: model)
            Text(model.inspection?.selectionReason ?? "Which disk does this Mac start from?").fixedSize(horizontal: false, vertical: true)
            Picker("Disk", selection: $chosen) {
                ForEach((model.inspection?.candidates ?? []).filter { $0.inventory != nil }) { c in
                    VStack(alignment: .leading, spacing: 1) {
                        DiskRow(p: c.partition)
                        Text("OpenCore \(c.inventory?.openCoreVersion?.description ?? "version unknown"), WhateverXe \(c.inventory?.active(.whateverXe, kernel: model.inspection?.host.kernelVersion ?? "").first?.version ?? "not found")").font(.caption).foregroundStyle(.secondary)
                    }.tag(Optional(c.id))
                }
            }.pickerStyle(.radioGroup).labelsHidden()
            Text("If you are not sure, press F12 when the computer starts and compare the disk name.").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Use This Disk") { if let chosen { model.confirmTarget(chosen) } }.buttonStyle(.borderedProminent).disabled(chosen == nil)
        }
    }
}

struct DetailsPage: View {
    let model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PageHeader(title: "Details", model: model)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let i = model.inspection {
                        group("Boot disk") {
                            if let p = i.candidates.first(where: { $0.partition.uuid == i.targetUUID })?.partition { DiskRow(p: p); Text(i.evidence?.rawValue ?? "").font(.caption).foregroundStyle(.secondary) } else { Text("Not identified") }
                            HStack { Button("Show in Finder") { model.revealBootDisk() }; Button("Eject") { model.ejectBootDisk() } }.controlSize(.small).disabled(model.helper != .ready || i.targetUUID == nil || model.isBusy)
                        }
                        group("This Mac") {
                            line("Processor", i.host.cpuBrand)
                            line("Graphics ID", i.host.gpus.first.map { "0x\($0.deviceID)" } ?? "Unknown")
                            line("macOS build", i.host.osBuild)
                            line("Lilu", i.host.loadedKexts["as.vit9696.Lilu"]?.version ?? "Not running")
                            line("AMFIPass", i.host.loadedKexts["com.dhinakg.AMFIPass"]?.version ?? "Not running")
                            line("SIP setting", i.host.sip.map { String(format: "0x%X", $0) } ?? "Unknown")
                        }
                        if !i.assessment.blockers.isEmpty { group("What is blocking updates") { ForEach(i.assessment.blockers) { Text("\($0.reason) \($0.next)").fixedSize(horizontal: false, vertical: true) } } }
                        if !i.assessment.notes.isEmpty { group("Notes") { ForEach(i.assessment.notes, id: \.self) { Text($0).fixedSize(horizontal: false, vertical: true) } } }
                    }
                    group("Reported separately, never installed by Update All") {
                        line("OpenCore installed", model.inspection?.installed?.openCoreVersion?.description ?? "Unknown")
                        line("OpenCore latest", model.upstream[.openCore]?.latest?.description ?? "Unknown")
                        Button("Open Software Update for macOS") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Software-Update-Settings.extension")!) }.buttonStyle(.link)
                    }
                    if !model.upstream.isEmpty { group("Release notes") {
                        ForEach(ReleaseMonitor.repositories.map(\.0), id: \.self) { c in
                            if let s = model.upstream[c], let u = s.notesURL.flatMap(URL.init(string:)), u.host == "github.com" { Link("\(c.title) \(s.latest?.description ?? "")", destination: u) }
                        }
                        if let problem = model.upstream.values.compactMap(\.problem).first { Text(problem).font(.caption).foregroundStyle(.secondary) }
                    } }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 380)
            Button("Export Diagnostics…") { model.exportDiagnostics() }
            Text("Serial numbers, disk identifiers and names are removed.").font(.caption).foregroundStyle(.secondary)
        }
    }
    func group<C: View>(_ title: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 4) { Text(title).font(.callout).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader); c() }
    }
    func line(_ a: String, _ b: String) -> some View { HStack(alignment: .firstTextBaseline) { Text(a); Spacer(); Text(b).textSelection(.enabled).multilineTextAlignment(.trailing) }.accessibilityElement(children: .combine) }
}

public struct SettingsView: View {
    let model: AppModel
    @State private var login = false
    @AppStorage("notifications") private var notifications = true
    public init(model: AppModel) { self.model = model }
    public var body: some View {
        Form {
            Section {
                Toggle("Open XeBar when I log in", isOn: $login).onChange(of: login) { _, v in if v != model.launchesAtLogin { model.setLaunchAtLogin(v); login = model.launchesAtLogin } }
                Text("Lets XeBar continue an update after a restart. When it is off, open XeBar yourself after restarting.").font(.callout).foregroundStyle(.secondary)
                Toggle("Notify me about updates", isOn: $notifications)
            }
            Section("Helper") {
                LabeledContent("Status", value: ["unsigned": "Not available in this build", "notInstalled": "Not installed", "needsApproval": "Waiting for approval", "ready": "Ready", "unreachable": "Not responding"][model.helper.rawValue]!)
                Text("The helper reads the boot disk, makes backups and installs updates. It runs only while it is needed.").font(.callout).foregroundStyle(.secondary)
                switch model.helper {
                case .notInstalled: Button("Install Helper") { model.setUpHelper() }
                case .needsApproval: Button("Open Login Items") { HelperClient.openLoginItems() }
                case .ready, .unreachable: Button("Remove Helper") { model.removeHelper() }.disabled(model.isBusy || model.hasPendingWork)
                case .unsigned: EmptyView()
                }
            }
            Section("Simulation") {
                Text("Try a complete update on a disposable copy of a Dell OptiPlex setup. Nothing on this Mac is changed.").font(.callout).foregroundStyle(.secondary)
                if model.isSimulation { Button("End Simulation") { model.endSimulation() } } else {
                    HStack { Button("Migration") { model.startSimulation(.mod) }; Button("Unknown AMFIPass") { model.startSimulation(.unknown) } }.disabled(model.isBusy || model.hasPendingWork)
                }
            }
            Section("About") {
                LabeledContent("Version", value: AppModel.version)
                Link("Latest release", destination: XeBarIdentity.releasesPage)
                Text("XeBar sends no usage data. It contacts GitHub only.").font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped).frame(width: 460, height: 560)
        .onAppear { login = model.launchesAtLogin }
    }
}

/// Monochrome chip for the menu bar.
public struct MenuBarIcon: View {
    let status: StatusPresentation, busy: Bool
    public init(status: StatusPresentation, busy: Bool) { self.status = status; self.busy = busy }
    public var body: some View {
        Image(systemName: status.tone == .problem ? "exclamationmark.triangle" : "cpu").accessibilityLabel("XeBar: \(busy ? "working" : status.title)")
    }
}
