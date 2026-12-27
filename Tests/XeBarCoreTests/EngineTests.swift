import XCTest
@testable import XeBarCore

final class EngineTests: MachineTestCase {
    func testCompleteMigrationAcrossRestartsAndRelaunches() async throws {
        let m = try machine(.mod), original = try PlistValue(data: Data(contentsOf: m.efi.appendingPathComponent(EFIInventory.configPath)))
        var j = try await begin(m, m.engine())
        XCTAssertEqual(j.phase, .awaitingDriverRestart)
        XCTAssertEqual(m.installCount, 0, "Graphics must wait for the new drivers to be running")
        // The app quits and relaunches without a restart: nothing repeats.
        j = try await XCTUnwrapAsync(await m.engine().resume())
        XCTAssertEqual(j.phase, .awaitingDriverRestart)
        m.reboot()
        XCTAssertEqual(m.host.loadedKexts["org.b00t0x.WhateverXe"]?.version, "0.9.0")
        XCTAssertNil(m.host.loadedKexts["com.dhinakg.AMFIPass"])
        XCTAssertEqual(m.host.anchor?.loadedAnchors, ["b00t0x"])
        _ = try await m.engine().recover()
        j = try await XCTUnwrapAsync(await m.engine().resume())
        XCTAssertEqual(j.phase, .awaitingFinalRestart, j.failure ?? "")
        XCTAssertEqual(m.installCount, 1)
        for _ in 0..<3 { _ = try await m.engine().resume() }
        XCTAssertEqual(m.installCount, 1, "The installer never runs twice")
        await assertThrows({ if case .wrongPhase = $0 { return true } else { return false } }) { _ = try await m.engine().complete(metal: self.goodMetal, displayUsable: true) }
        m.reboot()
        j = try await m.engine().complete(metal: goodMetal, displayUsable: true)
        XCTAssertEqual(j.phase, .knownGood, j.failure ?? "")

        let engine = m.engine(), i = try await engine.inspect()
        XCTAssertEqual(i.assessment.status, .upToDate, "\(i.assessment)")
        XCTAssertNil(i.assessment.plan)
        XCTAssertEqual(i.backups.filter(\.knownGood).count, 1)
        XCTAssertEqual(m.openMounts, 0, "Everything XeBar mounted was ejected")
        XCTAssertEqual(Set(m.writableMounts), [SimulatedMachine.bootUUID])
        let config = try PlistValue(data: Data(contentsOf: m.efi.appendingPathComponent(EFIInventory.configPath)))
        for key in ["DeviceProperties", "Misc", "PlatformInfo"] { XCTAssertEqual(config[key], original[key]) }
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: m.efi.path).contains { $0.hasPrefix(".XeBar") })
        XCTAssertFalse(SafeFiles.exists(m.storeRoot.appendingPathComponent("Payloads")))
    }

    func testRollbackRestoresExactFilesAfterCompletedUpdate() async throws {
        let m = try machine(.mod), engine = m.engine(), efi = try hashes(m.efi), graphics = try graphicsHashes(m)
        try await begin(m, engine)
        m.reboot(); _ = try await engine.resume(); m.reboot()
        _ = try await engine.complete(metal: goodMetal, displayUsable: true)
        let first = try await XCTUnwrapAsync(await engine.inspect().backups.last)
        var j = try await engine.restore(first.id)
        XCTAssertEqual(j.phase, .awaitingRestoreRestart)
        XCTAssertEqual(j.warnings, [])
        var now = try hashes(m.efi)
        // New files are no longer loaded and stay on disk; everything that existed before is identical.
        now = now.filter { !$0.key.contains("AMFIAnchor") }
        XCTAssertEqual(now, efi)
        XCTAssertEqual(try graphicsHashes(m), graphics)
        m.reboot()
        j = try await XCTUnwrapAsync(await engine.resume())
        XCTAssertEqual(j.phase, .restored, j.failure ?? "")
        XCTAssertEqual(m.host.loadedKexts["org.b00t0x.WhateverXe"]?.version, "0.7.0")
        XCTAssertNotNil(m.host.loadedKexts["com.dhinakg.AMFIPass"])
    }

    func testRestoreKeepsUnrelatedLaterEditsAndReportsConflicts() async throws {
        let m = try machine(.mod), engine = m.engine(), url = m.efi.appendingPathComponent(EFIInventory.configPath)
        try await begin(m, engine)
        m.reboot(); _ = try await engine.resume(); m.reboot()
        _ = try await engine.complete(metal: goodMetal, displayUsable: true)
        var p = try PlistValue(data: Data(contentsOf: url))
        p[path: ["Misc", "Boot"]] = .dictionary(["Timeout": .integer(9)])
        p[path: ["NVRAM", "Add", EFIInventory.appleNVRAM, "prev-lang:kbd"]] = .string("en-GB:2")
        try p.xml().write(to: url)
        let first = try await XCTUnwrapAsync(await engine.inspect().backups.last)
        _ = try await engine.restore(first.id)
        let after = try PlistValue(data: Data(contentsOf: url))
        XCTAssertEqual(after[path: ["Misc", "Boot", "Timeout"]], .integer(9))
        XCTAssertEqual(after[path: ["NVRAM", "Add", EFIInventory.appleNVRAM, "prev-lang:kbd"]], .string("en-GB:2"))
        let names = after[path: ["Kernel", "Add"]]!.array!.compactMap { $0["BundlePath"]?.string }
        XCTAssertEqual(names, ["Lilu.kext", "VirtualSMC.kext", "AMFIPass.kext", "WhateverXe.kext", "USBMap.kext"])
    }

    func testPowerLossAtEveryPointOfTheSwapRecovers() async throws {
        for point in ["staged-0", "staged-2", "before-swap-0", "mid-swap-0", "after-swap-0", "mid-swap-1", "after-swap-2", "before-swap-3", "mid-swap-3", "after-swap-3"] {
            let m = try machine(.mod), before = try hashes(m.efi), engine = m.engine()
            await engine.setCheckpoint { if $0 == point { throw PowerLoss() } }
            do { try await begin(m, engine); XCTFail("\(point) was not reached") } catch is PowerLoss {}
            XCTAssertEqual(m.engine().currentJournal()?.phase, .swapping, point)
            // A fresh helper process starts after the restart.
            let j = try await XCTUnwrapAsync(await m.engine().recover())
            XCTAssertEqual(j.phase, .rolledBack, point)
            XCTAssertEqual(try hashes(m.efi), before, point)
            m.reboot()
            XCTAssertEqual(m.host.loadedKexts["org.b00t0x.WhateverXe"]?.version, "0.7.0")
        }
    }

    func testPowerLossDuringGraphicsInstallation() async throws {
        for point in ["installer", "installed"] {
            let m = try machine(.mod), graphics = try graphicsHashes(m), engine = m.engine()
            try await begin(m, engine)
            m.reboot()
            await engine.setCheckpoint { if $0 == point { throw PowerLoss() } }
            do { _ = try await engine.resume(); XCTFail("not reached") } catch is PowerLoss {}
            m.reboot()
            let j = try await XCTUnwrapAsync(await m.engine().recover())
            XCTAssertEqual(j.phase, .failed)
            XCTAssertEqual(try graphicsHashes(m), graphics)
            XCTAssertGreaterThan(m.rebuildCount, 0)
        }
    }

    func testFailedAndCorruptInstallersRestoreGraphics() async throws {
        for corrupt in [false, true] {
            let m = try machine(.mod), graphics = try graphicsHashes(m), engine = m.engine()
            m.failInstaller = !corrupt
            m.corruptInstaller = corrupt
            try await begin(m, engine)
            m.reboot()
            let j = try await XCTUnwrapAsync(await engine.resume())
            XCTAssertEqual(j.phase, .failed)
            XCTAssertFalse(j.phase.needsRestart, "Never ask for a restart after a failed installer")
            XCTAssertEqual(try graphicsHashes(m), graphics)
            m.reboot()
            _ = try await engine.resume()
            XCTAssertEqual(m.installCount, 1)
        }
    }

    func testPostBootFailuresAreNotMarkedGood() async throws {
        func verified(_ metal: MetalReport, _ display: Bool, _ change: (SimulatedMachine) -> Void = { _ in }) async throws -> Journal {
            let m = try machine(.mod), engine = m.engine()
            try await begin(m, engine)
            m.reboot(); _ = try await engine.resume(); m.reboot()
            change(m)
            let j = try await engine.complete(metal: metal, displayUsable: display)
            let good = try await engine.inspect().backups.contains(where: \.knownGood)
            XCTAssertEqual(good, j.phase == .knownGood)
            return j
        }
        var bad = goodMetal
        bad.workloadPassed = false
        var other = goodMetal
        other.isIntel = false
        var j = try await verified(bad, true)
        XCTAssertEqual(j.phase, .failed)
        j = try await verified(other, true)
        XCTAssertEqual(j.phase, .failed)
        j = try await verified(goodMetal, false)
        XCTAssertEqual(j.phase, .failed)
        j = try await verified(goodMetal, true) { $0.host.loadedKexts["org.b00t0x.WhateverXe"]?.version = "0.7.0" }
        XCTAssertEqual(j.phase, .failed)
        j = try await verified(goodMetal, true) { $0.host.openCoreBootUUID = SimulatedMachine.otherUUID }
        XCTAssertEqual(j.phase, .failed)
        j = try await verified(goodMetal, true) { $0.host.anchor = AnchorStatus(installStatus: 4, loadedAnchors: []) }
        XCTAssertEqual(j.phase, .failed)
    }

    func testWrongDriverAfterFirstRestartStopsBeforeInstaller() async throws {
        let m = try machine(.mod), engine = m.engine()
        try await begin(m, engine)
        m.reboot()
        m.host.loadedKexts["org.b00t0x.WhateverXe"]?.version = "0.7.0"
        var j = try await XCTUnwrapAsync(await engine.resume())
        XCTAssertEqual(j.phase, .failed)
        XCTAssertEqual(m.installCount, 0)
        // A different macOS installation must not receive the package either.
        let n = try machine(.mod), second = n.engine()
        try await begin(n, second)
        n.reboot()
        n.host.systemVolumeUUID = "ANOTHER"
        j = try await XCTUnwrapAsync(await second.resume())
        XCTAssertEqual(j.phase, .failed)
        XCTAssertEqual(n.installCount, 0)
    }

    func testPlanAndTargetChangesAreRefused() async throws {
        let m = try machine(.mod), engine = m.engine()
        let plan = try await XCTUnwrapAsync(await engine.inspect().assessment.plan)
        await assertThrows({ if case .payloadMissing = $0 { return true } else { return false } }) { _ = try await engine.start(planDigest: plan.digest, trustApproved: true) }
        try await m.deliverPayloads(for: plan, to: engine)
        await assertThrows({ $0 == .approvalRequired }) { _ = try await engine.start(planDigest: plan.digest, trustApproved: false) }
        let url = m.efi.appendingPathComponent(EFIInventory.configPath), original = try Data(contentsOf: url)
        var p = try PlistValue(data: original)
        p[path: ["Misc", "Note"]] = .string("changed")
        try p.xml().write(to: url)
        await assertThrows({ $0 == .planChanged }) { _ = try await engine.start(planDigest: plan.digest, trustApproved: true) }
        try original.write(to: url)
        // Changed between backup and swap.
        let efi = m.efi
        await engine.setCheckpoint { if $0 == "swap" { try Data("tampered".utf8).write(to: efi.appendingPathComponent("EFI/OC/Kexts/WhateverXe.kext/Contents/MacOS/WhateverXe")) } }
        await assertThrows({ if case .targetChanged = $0 { return true } else { return false } }) { _ = try await engine.start(planDigest: plan.digest, trustApproved: true) }
        XCTAssertEqual(engine.currentJournal()?.phase, .cancelled)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testPayloadIntegrity() async throws {
        let m = try machine(.mod), engine = m.engine()
        let plan = try await XCTUnwrapAsync(await engine.inspect().assessment.plan), sha = plan.changes.first { $0.component == .whateverXe }!.payloadSHA256!
        let url = folder.appendingPathComponent("p")
        var data = m.payloads[sha]!
        data[data.count / 2] ^= 1
        for bad in [data, m.payloads[sha]! + Data([0]), Data()] {
            try bad.write(to: url)
            do { try await engine.importPayload(sha256: sha, from: FileHandle(forReadingFrom: url)); XCTFail("accepted") } catch {}
        }
        await assertThrows({ if case .digestMismatch = $0 { return true } else { return false } }) { try await engine.importPayload(sha256: String(repeating: "0", count: 64), from: FileHandle(forReadingFrom: url)) }
        try await m.deliverPayloads(for: plan, to: engine)
        // Changed after verification.
        try Data("evil".utf8).write(to: m.storeRoot.appendingPathComponent("Payloads/\(sha)"))
        await assertThrows({ if case .payloadMissing = $0 { return true } else { return false } }) { _ = try await engine.start(planDigest: plan.digest, trustApproved: true) }
        // Revoked upstream.
        try m.rebuildCatalog(now: Date(), sequence: 2) { c in c.stacks.removeFirst(); c.revokedSHA256 = [sha] }
        let revoked = m.engine()
        await assertThrows({ if case .digestMismatch = $0 { return true } else { return false } }) { try await revoked.importPayload(sha256: sha, from: FileHandle(forReadingFrom: url)) }
    }

    func testCancelValidatorFailureAndConcurrency() async throws {
        var m = try machine(.mod), before = try hashes(m.efi), engine = m.engine()
        let cancelling = engine
        await engine.setCheckpoint { if $0 == "staging" { cancelling.requestCancel() } }
        await assertThrows({ $0 == .cancelled }) { try await self.begin(m, engine) }
        XCTAssertEqual(engine.currentJournal()?.phase, .cancelled)
        XCTAssertEqual(try hashes(m.efi), before)
        XCTAssertTrue(m.writableMounts.isEmpty)
        await engine.setCheckpoint { _ in }
        let retry = try await begin(m, engine)
        XCTAssertEqual(retry.phase, .awaitingDriverRestart, "A cancelled update can be started again")
        await assertThrows({ if case .wrongPhase = $0 { return true } else { return false } }) { _ = try await engine.start(planDigest: "x", trustApproved: true) }

        m = try machine(.mod); before = try hashes(m.efi); engine = m.engine()
        m.failValidator = true
        do { try await begin(m, engine); XCTFail("accepted an invalid configuration") } catch {}
        XCTAssertEqual(try hashes(m.efi), before)

        // A second process holding the lock.
        let lock = try SafeFiles.open(m.storeRoot.appendingPathComponent("lock"), O_RDWR | O_CREAT)
        XCTAssertEqual(flock(lock.fileDescriptor, LOCK_EX | LOCK_NB), 0)
        await assertThrows({ $0 == .busy }) { _ = try await engine.backupOnly() }
        try lock.close()
    }

    func testBackupTamperingIsDetected() async throws {
        let m = try machine(.mod), engine = m.engine(), backup = try await engine.backupOnly()
        let file = m.storeRoot.appendingPathComponent("Backups/\(backup.id)/efi/EFI/OC/Kexts/WhateverXe.kext/Contents/MacOS/WhateverXe")
        try Data("evil".utf8).write(to: file)
        let before = try hashes(m.efi)
        await assertThrows({ if case .backupTampered = $0 { return true } else { return false } }) { _ = try await engine.restore(backup.id) }
        for id in ["../x", "/etc", ""] { do { _ = try await engine.restore(id); XCTFail(id) } catch {} }
        XCTAssertEqual(try hashes(m.efi), before)
        XCTAssertThrowsError(try BackupStore(root: folder.appendingPathComponent("b")).load("none"))
    }

    func testFallbackNeverOverwrites() async throws {
        let m = try machine(.mod), engine = m.engine(), backup = try await engine.backupOnly()
        try await engine.createFallback(backupID: backup.id, partitionUUID: SimulatedMachine.spareUUID)
        let spare = m.volume(SimulatedMachine.spareUUID)
        XCTAssertEqual(try hashes(spare.appendingPathComponent("EFI")), try hashes(m.efi.appendingPathComponent("EFI")))
        XCTAssertTrue(try String(contentsOf: spare.appendingPathComponent("XeBar Recovery/RECOVERY.txt"), encoding: .utf8).contains(backup.id))
        let before = try hashes(m.volume(SimulatedMachine.otherUUID))
        for uuid in [SimulatedMachine.spareUUID, SimulatedMachine.otherUUID, SimulatedMachine.bootUUID] {
            do { try await engine.createFallback(backupID: backup.id, partitionUUID: uuid); XCTFail("overwrote \(uuid)") } catch {}
        }
        XCTAssertEqual(try hashes(m.volume(SimulatedMachine.otherUUID)), before)
    }

    func testPruneKeepsKnownGood() throws {
        let m = try machine(.mod), store = BackupStore(root: folder.appendingPathComponent("b")), catalog = m.catalogs.current()!.catalog
        let inventory = try EFIInventory.scan(root: m.efi, partitionUUID: "u", catalog: catalog), graphics = try GraphicsState.scan(systemRoot: m.systemRoot, receipts: [], catalog: catalog)
        var ids: [String] = []
        for i in 0..<6 { ids.append(try store.create(reason: "t", efiRoot: m.efi, inventory: inventory, graphics: graphics, host: m.host, systemRoot: m.systemRoot, now: Date(timeIntervalSince1970: Double(1_800_000_000 + i * 60))).id) }
        try store.prune(keep: 2)
        XCTAssertEqual(store.list().count, 6, "Nothing is removed before a known-good copy exists")
        try store.markKnownGood(ids[0])
        try store.prune(keep: 2)
        XCTAssertEqual(Set(store.list().map(\.id)), [ids[0], ids[4], ids[5]])
        XCTAssertNoThrow(try store.verify(ids[0]))
    }
}
