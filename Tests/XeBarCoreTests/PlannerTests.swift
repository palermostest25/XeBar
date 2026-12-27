import XCTest
@testable import XeBarCore

final class PlannerTests: MachineTestCase {
    func codes(_ m: SimulatedMachine) async throws -> [Blocker.Code] { try await m.engine().inspect().assessment.blockers.map(\.code) }

    func testReferenceDellWithUnknownAMFIPassIsBlockedAndUntouched() async throws {
        let m = try machine(.unknown), before = try hashes(m.efi), engine = m.engine()
        let i = try await engine.inspect()
        XCTAssertEqual(i.assessment.status, .blocked)
        XCTAssertEqual(i.assessment.blockers.map(\.code), [.legacyTrustUnknown])
        let digest = i.assessment.plan?.digest ?? ""
        await assertThrows({ if case .blocked = $0 { return true } else { return false } }) { _ = try await engine.start(planDigest: digest, trustApproved: true) }
        XCTAssertEqual(try hashes(m.efi), before)
        XCTAssertTrue(m.writableMounts.isEmpty)
        let backup = try await engine.backupOnly()
        XCTAssertEqual(backup.efi.mapValues(\.sha256), before, "A backup is still allowed, and includes sibling boot loaders")
        XCTAssertTrue(m.writableMounts.isEmpty)
    }

    func testMigrationPlan() async throws {
        let m = try machine(.mod)
        let a = try await m.engine().inspect().assessment, plan = try XCTUnwrap(a.plan)
        XCTAssertEqual(a.status, .reviewMigration)
        XCTAssertEqual(plan.whateverXe, Version("0.9.0")!)
        XCTAssertEqual(plan.graphics, Version("0.4.6")!)
        XCTAssertNil(plan.changes.first { $0.component == .lilu }, "Lilu 1.7.3 meets the minimum and is newer than the catalog's copy")
        XCTAssertEqual(plan.changes.first { $0.component == .amfiPass }?.action, .remove)
        XCTAssertNotNil(plan.trustApproval)
        XCTAssertNotNil(plan.validatorVersion)
    }

    func testOCLPKeepsStockAMFIPassAfterInjector() async throws {
        let m = try machine(.mod)
        m.host.oclpPatched = true
        let engine = m.engine()
        let plan = try await XCTUnwrapAsync(await engine.inspect().assessment.plan)
        XCTAssertEqual(plan.changes.first { $0.component == .amfiPass }?.action, .update)
        try await begin(m, engine)
        let catalog = m.catalogs.current()!.catalog, efi = try EFIInventory.scan(root: m.efi, partitionUUID: "x", catalog: catalog)
        XCTAssertEqual(efi.entries.prefix(4).map(\.bundlePath), ["Lilu.kext", "AMFIAnchor.kext", "AMFIAnchorInjector.kext", "AMFIPass.kext"])
        XCTAssertEqual(catalog.identify(.amfiPass, files: efi.entries[3].files!)?.variant, "stock")
        XCTAssertTrue(efi.configBootArgs!.contains("-amfipassbeta"))
        m.host.oclpPatched = nil
        let unknown = try machine(.mod)
        unknown.host.oclpPatched = nil
        let blocked = try await codes(unknown)
        XCTAssertEqual(blocked, [.systemPatches])
    }

    func testBootTargetSelection() async throws {
        // A second OpenCore on another disk must not be chosen by position.
        let m = try machine(.mod)
        try SafeFiles.copyTree(m.efi.appendingPathComponent("EFI/OC"), to: m.volume(SimulatedMachine.otherUUID).appendingPathComponent("EFI/OC"))
        m.host.partitions.swapAt(0, 1)
        var i = try await m.engine().inspect()
        XCTAssertEqual(i.targetUUID, SimulatedMachine.bootUUID)
        XCTAssertEqual(i.evidence, .openCore)
        // Firmware evidence alone.
        m.host.openCoreBootUUID = nil
        i = try await m.engine().inspect()
        XCTAssertEqual(i.evidence, .firmware)
        // USB boot.
        try SafeFiles.copyTree(m.efi.appendingPathComponent("EFI"), to: m.volume(SimulatedMachine.spareUUID).appendingPathComponent("EFI"))
        m.host.openCoreBootUUID = SimulatedMachine.spareUUID
        m.host.firmwareBootUUID = nil
        i = try await m.engine().inspect()
        XCTAssertEqual(i.targetUUID, SimulatedMachine.spareUUID)
        // Conflicting evidence and no evidence both require a person.
        m.host.firmwareBootUUID = SimulatedMachine.bootUUID
        i = try await m.engine().inspect()
        XCTAssertNil(i.targetUUID)
        XCTAssertNotNil(i.selectionReason)
        m.host.openCoreBootUUID = nil
        m.host.firmwareBootUUID = nil
        let engine = m.engine()
        i = try await engine.inspect()
        XCTAssertNil(i.targetUUID)
        XCTAssertEqual(i.assessment.blockers.map(\.code), [.bootDisk])
        i = try await engine.confirmTarget(SimulatedMachine.bootUUID)
        XCTAssertEqual(i.evidence, .confirmed)
        // The remembered choice is revalidated, not trusted.
        m.host.loadedKexts["org.b00t0x.WhateverXe"] = LoadedKext(version: "0.6.0", uuid: nil)
        i = try await engine.inspect()
        XCTAssertNil(i.targetUUID)
        await assertThrows({ if case .targetChanged = $0 { return true } else { return false } }) { _ = try await engine.confirmTarget("44444444-0000-0000-0000-000000000000") }
    }

    func testStaleBootUUIDIsNotReplacedByAnotherDisk() async throws {
        let m = try machine(.mod)
        m.host.openCoreBootUUID = "99999999-AAAA-4BBB-8CCC-000000000009"
        let i = try await m.engine().inspect()
        XCTAssertNil(i.targetUUID)
        XCTAssertEqual(i.assessment.blockers.map(\.code), [.bootDisk])
    }

    func testHardwareAndSystemGates() async throws {
        func check(_ expected: Blocker.Code, line: UInt = #line, _ change: (SimulatedMachine) -> Void) async throws {
            let m = try machine(.mod)
            change(m)
            let i = try await m.engine().inspect()
            XCTAssertTrue(i.assessment.blockers.map(\.code).contains(expected), "\(i.assessment.blockers)", line: line)
            XCTAssertEqual(i.assessment.status, .blocked, line: line)
        }
        try await check(.hardware) { $0.host.cpuBrand = "Intel(R) Core(TM) i5-9500" }
        try await check(.hardware) { $0.host.gpus[0].deviceID = "7d55" }
        try await check(.hardware) { $0.host.gpus = [GPU(vendorID: "1002", deviceID: "73ff", name: "Radeon")] }
        try await check(.hardware) { $0.host.architecture = "arm64"; $0.host.cpuBrand = "Apple M4" }
        try await check(.operatingSystem) { $0.host.osVersion = "27.0" }
        try await check(.operatingSystem) { $0.host.osVersion = "26.6" }
        try await check(.sip) { $0.host.sip = 0x3 }
        try await check(.sip) { $0.host.sip = nil }
        try await check(.power) { $0.host.onACPower = false }
        try await check(.osUpdatePending) { $0.host.osUpdatePending = true }
        try await check(.recovery) { $0.host.recoveryAvailable = false }
        try await check(.systemPatches) { $0.host.legacySystemPatches = ["AppleIntelTGLGraphics.kext"] }
    }

    func edit(_ m: SimulatedMachine, _ body: (inout PlistValue) -> Void) throws {
        let url = m.efi.appendingPathComponent(EFIInventory.configPath)
        var p = try PlistValue(data: Data(contentsOf: url))
        body(&p)
        try p.xml().write(to: url)
        m.reboot()
    }

    func testConfigurationGates() async throws {
        var m = try machine(.mod)
        try edit(m) { $0[path: ["Misc", "Security", "Vault"]] = .string("Secure") }
        var c = try await codes(m)
        XCTAssertEqual(c, [.vault])
        m = try machine(.mod)
        try edit(m) { $0[path: ["NVRAM", "Add", EFIInventory.appleNVRAM, "boot-args"]] = .string("-allow3d amfi=0x80") }
        c = try await codes(m)
        XCTAssertEqual(c, [.amfiDisabled])
        m = try machine(.mod)
        try Data("custom build".utf8).write(to: m.efi.appendingPathComponent(EFIInventory.openCorePath))
        c = try await codes(m)
        XCTAssertEqual(c, [.validatorUnavailable])
        m = try machine(.mod)
        try FileManager.default.removeItem(at: m.efi.appendingPathComponent("EFI/OC/Kexts/VirtualSMC.kext"))
        c = try await codes(m)
        XCTAssertEqual(c, [.configuration])
        m = try machine(.mod)
        try m.rebuildCatalog(now: Date().addingTimeInterval(-86_400 * 400))
        c = try await codes(m)
        XCTAssertEqual(c, [.catalogExpired])
    }

    func testNewerInstalledVersionsAreNeverDowngraded() async throws {
        var i = try await machine(.mod, wex: "0.9.5", graphics: "0.4.6").engine().inspect()
        XCTAssertEqual(i.assessment.blockers.map(\.code), [.newerThanReviewed])
        i = try await machine(.mod, wex: "0.9.0", graphics: "0.5.0").engine().inspect()
        XCTAssertEqual(i.assessment.blockers.map(\.code), [.newerThanReviewed])
    }

    func testMismatchedPairOnlyRepairsWhatDiffers() async throws {
        // Already migrated, WhateverXe current, Graphics behind.
        let m = try machine(.mod), engine = m.engine()
        try await finish(m, engine)
        try FileManager.default.removeItem(at: m.systemRoot.appendingPathComponent("Library/Extensions"))
        let old = SimulatedMachine.graphics("0.4.0")
        for (p, d) in old { let u = m.systemRoot.appendingPathComponent(p); try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true); try d.write(to: u) }
        for id in ["Common", "Tahoe"] {
            try SimulatedMachine.plist(["pkgid": .string("org.b00t0x.WhateverXe.\(id)"), "pkg-version": .string("0.4.0")]).write(to: m.systemRoot.appendingPathComponent("private/var/db/receipts/org.b00t0x.WhateverXe.\(id).plist"))
        }
        let a = try await engine.inspect().assessment
        XCTAssertEqual(a.status, .updateAvailable)
        XCTAssertEqual(a.plan?.changes.map(\.component), [.graphics])
        XCTAssertEqual(a.plan?.touchesEFI, false)
        try await engine.acknowledge()
        let j = try await begin(m, engine)
        XCTAssertEqual(j.phase, .awaitingFinalRestart, "No boot disk change means no first restart")
    }

    func finish(_ m: SimulatedMachine, _ engine: UpdateEngine) async throws {
        try await begin(m, engine)
        m.reboot()
        _ = try await engine.resume()
        m.reboot()
        _ = try await engine.resume()
        let j = try await engine.complete(metal: goodMetal, displayUsable: true)
        XCTAssertEqual(j.phase, .knownGood, j.failure ?? "")
    }

    func testDisagreeingReceiptsAndIncompleteFiles() async throws {
        let m = try machine(.mod)
        try SimulatedMachine.plist(["pkgid": .string("org.b00t0x.WhateverXe.Tahoe"), "pkg-version": .string("0.3.2")]).write(to: m.systemRoot.appendingPathComponent("private/var/db/receipts/org.b00t0x.WhateverXe.Tahoe.plist"))
        var i = try await m.engine().inspect()
        XCTAssertNil(i.graphics.receiptVersion)
        XCTAssertTrue(i.graphics.receiptsDisagree)
        let missing = try machine(.mod)
        try FileManager.default.removeItem(at: missing.systemRoot.appendingPathComponent("Library/GPUBundles/AppleIntelTGLGraphicsMTLDriver.bundle"))
        i = try await missing.engine().inspect()
        XCTAssertEqual(i.assessment.blockers.map(\.code), [.missingRollback])
    }

    func testEditsKeepUnrelatedValues() throws {
        let m = try machine(.mod)
        let before = try PlistValue(data: Data(contentsOf: m.efi.appendingPathComponent(EFIInventory.configPath)))
        let after = try ConfigEditor.apply([.setBootArguments("-a"), .removeKext(bundlePath: "AMFIPass.kext")], to: before)
        for key in ["DeviceProperties", "Misc", "PlatformInfo"] { XCTAssertEqual(before[key], after[key]) }
        XCTAssertEqual(before[path: ["Kernel", "Quirks"]], after[path: ["Kernel", "Quirks"]])
        XCTAssertEqual(before[path: ["NVRAM", "Add", EFIInventory.appleNVRAM, "csr-active-config"]], after[path: ["NVRAM", "Add", EFIInventory.appleNVRAM, "csr-active-config"]])
        XCTAssertThrowsError(try ConfigEditor.apply([.removeKext(bundlePath: "Nope.kext")], to: before))
        XCTAssertThrowsError(try ConfigEditor.apply([.setKext(bundlePath: "../x", executablePath: "", minKernel: "", maxKernel: "", after: nil)], to: before))
    }
}
