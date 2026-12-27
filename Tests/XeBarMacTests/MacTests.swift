import AppKit
import SwiftUI
import XCTest
@testable import XeBarCore
@testable import XeBarSystem
@testable import XeBarUI

/// Nothing here writes outside temporary folders and disk images created by the test itself.
@MainActor
final class MacTests: XCTestCase {
    var folder: URL!
    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("xebar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    func testProbeReadsThisMac() async throws {
        let s = try await LiveProbe().snapshot()
        XCTAssertNotNil(Version(s.osVersion))
        XCTAssertNotEqual(s.osBuild, "unknown")
        XCTAssertNotNil(UUID(uuidString: s.bootSession))
        XCTAssertNotNil(s.sip)
        XCTAssertNotNil(s.systemVolumeUUID)
        XCTAssertFalse(s.loadedKexts.isEmpty)
        XCTAssertTrue(["x86_64", "arm64"].contains(s.architecture))
        XCTAssertTrue(s.receipts.isEmpty)
        print("Observed: \(s.osVersion) \(s.osBuild) \(s.architecture) \(s.cpuBrand) gpus=\(s.gpus) recovery=\(String(describing: s.recoveryAvailable)) pending=\(String(describing: s.osUpdatePending)) partitions=\(s.partitions.count)")
        // This is not the supported Dell, so the planner must refuse it.
        let catalog = try CatalogEnvelope.open(XCTUnwrap(CatalogStore.bundledData()))
        let graphics = try GraphicsState.scan(systemRoot: URL(fileURLWithPath: "/"), receipts: s.receipts, catalog: catalog)
        XCTAssertEqual(Planner.assess(host: s, efi: nil, graphics: graphics, catalog: catalog).status, .blocked)
    }

    func testMetalCheckReportsHonestly() {
        let r = MetalCheck.run()
        print("Metal: \(r)")
        XCTAssertFalse(r.detail.isEmpty)
        if r.deviceName == "None" { XCTAssertFalse(r.workloadPassed) }
    }

    func testUnsignedBuildCannotInstallOrReachHelper() async {
        XCTAssertNil(CodeIdentity.signer())
        let client = HelperClient()
        XCTAssertEqual(client.state(), .unsigned)
        XCTAssertThrowsError(try client.register())
        do { _ = try await client.send(.inspect); XCTFail("reached a helper") } catch {}
    }

    private func service(_ m: SimulatedMachine, allow: Bool) -> HelperService {
        HelperService(store: m.storeRoot, engine: m.engine(), catalogs: m.catalogs, volumes: LiveVolumes(mounts: m.base), authorize: { _ in allow })
    }

    private func call(_ s: HelperService, _ data: Data, authorization: Data = Data()) async throws -> HelperResponse {
        try HelperCodec.decode(HelperResponse.self, await withCheckedContinuation { c in s.handle(data, authorization: authorization) { c.resume(returning: $0) } })
    }

    func testHelperRefusesUnauthorizedAndMalformedCalls() async throws {
        let m = try SimulatedMachine(at: folder.appendingPathComponent("m"), amfi: .mod), before = try SafeFiles.inventory(m.efi)
        let denied = service(m, allow: false)
        for r: HelperRequest in [.backup, .resume, .start(planDigest: "x", trustApproved: true), .restore(backupID: "x"), .confirmTarget(uuid: SimulatedMachine.bootUUID), .acknowledge, .createFallback(backupID: "x", partitionUUID: "x"), .revealBootDisk, .ejectBootDisk] {
            guard case .failure(let why) = try await call(denied, HelperCodec.encode(r)) else { return XCTFail("\(r) ran without authorization") }
            XCTAssertEqual(why, XeBarError.unauthorized.localizedDescription)
        }
        let file = folder.appendingPathComponent("p")
        try Data("x".utf8).write(to: file)
        let handle = try FileHandle(forReadingFrom: file)
        let reply = await withCheckedContinuation { c in denied.importPayload("x", file: handle, authorization: Data()) { c.resume(returning: $0) } }
        guard case .failure = try HelperCodec.decode(HelperResponse.self, reply) else { return XCTFail() }
        for junk in [Data(), Data("{}".utf8), Data(#"{"run":{"command":"/bin/sh"}}"#.utf8)] {
            guard case .failure = try await call(denied, junk) else { return XCTFail("accepted junk") }
        }
        guard case .inspection = try await call(denied, HelperCodec.encode(HelperRequest.inspect)) else { return XCTFail("reading is allowed") }
        XCTAssertEqual(try SafeFiles.inventory(m.efi), before)
        XCTAssertFalse(AdminAuthorization.verify(Data()))
        XCTAssertFalse(AdminAuthorization.verify(Data(repeating: 0, count: MemoryLayout<AuthorizationExternalForm>.size)))
    }

    func testUnauthenticatedXPCCallerIsRejected() async throws {
        let m = try SimulatedMachine(at: folder.appendingPathComponent("m"), amfi: .mod), s = service(m, allow: true)
        let listener = NSXPCListener.anonymous()
        listener.delegate = s
        listener.resume()
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        connection.remoteObjectInterface = NSXPCInterface(with: XeBarHelperXPC.self)
        connection.resume()
        let request = try HelperCodec.encode(HelperRequest.inspect), refused = expectation(description: "refused")
        let proxy = connection.remoteObjectProxyWithErrorHandler { _ in refused.fulfill() } as? XeBarHelperXPC
        proxy?.handle(request, authorization: Data()) { _ in XCTFail("An unauthenticated caller was answered") }
        await fulfillment(of: [refused], timeout: 10)
        connection.invalidate()
        listener.invalidate()
    }

    func testDownloadPolicyAndRealDownload() async throws {
        let http = LiveHTTP()
        do { _ = try await http.get(URL(string: "https://example.com/")!, headers: [:]); XCTFail("contacted a foreign host") } catch {}
        guard ProcessInfo.processInfo.environment["XEBAR_NETWORK_TESTS"] == "1" else { return }
        let catalog = try CatalogEnvelope.open(XCTUnwrap(CatalogStore.bundledData()))
        var release = try XCTUnwrap(catalog.release(.amfiAnchor, Version("0.1.2")!))
        let file = try await http.download(release, to: folder.appendingPathComponent("d")) { _ in }
        XCTAssertEqual(try SafeFiles.hash(file).sha256, release.sha256)
        var limited = release
        limited.assetID = nil
        limited.url = release.alternateURL?.absoluteString
        let same = try await http.download(limited, to: folder.appendingPathComponent("g")) { _ in }
        XCTAssertEqual(try SafeFiles.hash(same).sha256, release.sha256, "The public address serves the same file")
        release.sha256 = String(repeating: "0", count: 64)
        do { _ = try await http.download(release, to: folder.appendingPathComponent("e")) { _ in }; XCTFail("accepted a wrong digest") } catch XeBarError.digestMismatch {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("e").path), [])
        release.size = 10
        do { _ = try await http.download(release, to: folder.appendingPathComponent("f")) { _ in }; XCTFail("accepted an oversized file") } catch {}
    }

    func testToolTimeoutsAndBackgroundChildren() async throws {
        let shell = URL(fileURLWithPath: "/bin/sh")
        let big = try await Tool.launch(shell, ["-c", "head -c 300000 /dev/zero; echo problem >&2; exit 3"], timeout: 30)
        XCTAssertEqual([big.output.count, Int(big.status)], [300_000, 3])
        XCTAssertEqual(big.errorText, "problem\n")
        var start = Date()
        let r = try await Tool.launch(shell, ["-c", "sleep 60 & echo done"], timeout: 30)
        XCTAssertEqual(r.text, "done\n")
        XCTAssertLessThan(Date().timeIntervalSince(start), 25, "A background child must not hold up XeBar")
        start = Date()
        do { _ = try await Tool.launch(shell, ["-c", "trap '' TERM; while :; do :; done"], timeout: 1); XCTFail("did not time out") } catch {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 25, "A tool that ignores the first signal is still stopped")
    }

    // MARK: Real FAT volume

    /// Uses the real mount code for the boot partition and the simulation for everything else.
    struct ImageVolumes: EFIVolumeManaging {
        let live: LiveVolumes, partition: DiskPartition, other: SimulatedMachine
        func mount(_ p: DiskPartition, writable: Bool) async throws -> MountedVolume {
            p.uuid == SimulatedMachine.bootUUID ? try await live.mount(partition, writable: writable) : try await other.mount(p, writable: writable)
        }
        func unmount(_ v: MountedVolume) async throws { v.uuid == partition.uuid ? try await live.unmount(v) : try await other.unmount(v) }
    }

    func testEngineOnRealFATImage() async throws {
        let image = folder.appendingPathComponent("efi.dmg")
        func hdiutil(_ a: [String]) async throws -> Data {
            let r = try await Tool.launch(URL(fileURLWithPath: "/usr/bin/hdiutil"), a, timeout: 120)
            guard r.status == 0 else { throw XeBarError.tool(r.errorText) }
            return r.output
        }
        _ = try await hdiutil(["create", "-size", "120m", "-fs", "MS-DOS FAT32", "-layout", "GPTSPUD", "-volname", "XETEST", image.path])
        let attached = try PlistValue(data: await hdiutil(["attach", "-nomount", "-plist", image.path]))
        let devices = (attached["system-entities"]?.array ?? []).compactMap { $0["dev-entry"]?.string?.replacingOccurrences(of: "/dev/", with: "") }
        let whole = try XCTUnwrap(devices.min { $0.count < $1.count })
        do {
            let list = try Parsers.partitionDevices(await Tool.diskutil.run(["list", "-plist"]))
            let device = try XCTUnwrap(devices.first(where: list.contains), "\(devices) \(list)")
            let partition = try XCTUnwrap(Disks.partition(device))
            let reference = try PlistValue(data: await Tool.diskutil.run(["info", "-plist", device]))
            XCTAssertEqual(partition.uuid, reference["DiskUUID"]?.string)
            XCTAssertEqual(partition.content, reference["Content"]?.string)
            XCTAssertEqual(partition.size, reference["Size"]?.int)
            XCTAssertEqual(partition.volumeName, "XETEST")
            XCTAssertNil(partition.mountPoint)
            XCTAssertNil(Disks.partition("disk99s9"))
            let live = LiveVolumes(mounts: folder.appendingPathComponent("mounts"))

            let m = try SimulatedMachine(at: folder.appendingPathComponent("m"), amfi: .mod)
            var volume = try await live.mount(partition, writable: true)
            try SafeFiles.copyFiles(SafeFiles.inventory(m.efi), from: m.efi, to: volume.url)
            let original = try SafeFiles.inventory(volume.url, skipVolatile: true).mapValues(\.sha256)
            try await live.unmount(volume)

            volume = try await live.mount(partition, writable: false)
            XCTAssertThrowsError(try Data("x".utf8).write(to: volume.url.appendingPathComponent("x")), "Inspection mounts are read-only")
            try await live.unmount(volume)
            var stale = partition
            stale.uuid = "99999999-AAAA-4BBB-8CCC-000000000009"
            do { _ = try await live.mount(stale, writable: true); XCTFail("mounted a partition whose identity changed") } catch XeBarError.targetChanged {}

            let deps = UpdateEngine.Dependencies(probe: m, volumes: ImageVolumes(live: live, partition: partition, other: m), installer: m, validator: m)
            func engine() -> UpdateEngine { UpdateEngine(store: m.storeRoot, systemRoot: m.systemRoot, catalogs: m.catalogs, dependencies: deps) }
            func contents() async throws -> [String: String] {
                let v = try await live.mount(partition, writable: false)
                let c = try SafeFiles.inventory(v.url, skipVolatile: true).mapValues(\.sha256)
                try await live.unmount(v)
                return c
            }
            struct PowerLoss: AbruptStop {}
            let plan = try await engine().inspect().assessment.plan
            for point in ["mid-swap-0", "after-swap-2", "mid-swap-3"] {
                let e = engine()
                try await m.deliverPayloads(for: XCTUnwrap(plan), to: e)
                await e.setCheckpoint { if $0 == point { throw PowerLoss() } }
                do { _ = try await e.start(planDigest: plan!.digest, trustApproved: true); XCTFail(point) } catch is PowerLoss {}
                let j = try await engine().recover()
                XCTAssertEqual(j?.phase, .rolledBack, point)
                let now = try await contents()
                XCTAssertEqual(now, original, point)
            }
            let e = engine()
            let j = try await e.start(planDigest: plan!.digest, trustApproved: true)
            XCTAssertEqual(j.phase, .awaitingDriverRestart)
            let after = try await contents()
            XCTAssertNotEqual(after, original)
            XCTAssertFalse(after.keys.contains { $0.contains("/._") || $0.hasPrefix(".XeBar") })
            let first = try await engine().inspect().backups.last
            _ = try await engine().restore(XCTUnwrap(first).id)
            let restored = try await contents()
            XCTAssertEqual(restored.filter { !$0.key.contains("AMFIAnchor") }, original)
            XCTAssertNil(try XCTUnwrap(Disks.partition(device)).mountPoint, "The volume was ejected")
        } catch { _ = try? await hdiutil(["detach", "-force", whole]); throw error }
        // macOS can keep a disk image busy for a moment after its volume has been ejected.
        for delay in [2, 5, 10, 20, 0] {
            do { _ = try await hdiutil(["detach", "-force", whole]); break } catch {
                if delay == 0 { throw error }
                try await Task.sleep(for: .seconds(delay))
            }
        }
    }

    // MARK: Interface

    func testInterfaceStatesRender() async throws {
        UserDefaults.standard.set(true, forKey: "welcomed")
        let output = ProcessInfo.processInfo.environment["XEBAR_SCREENSHOTS"].map { URL(fileURLWithPath: $0) }
        if let output { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }
        func render<V: View>(_ name: String, _ view: V) throws {
            for dark in [false, true] {
                let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                host.frame = NSRect(origin: .zero, size: host.fittingSize)
                window.setContentSize(host.fittingSize)
                RunLoop.main.run(until: Date().addingTimeInterval(0.2))
                XCTAssertGreaterThan(host.fittingSize.height, 80, name)
                XCTAssertLessThan(host.fittingSize.height, 760, "\(name) must fit a small display")
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                try output.map { try rep.representation(using: .png, properties: [:])?.write(to: $0.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png")) }
            }
        }
        func machine(_ v: SimulatedMachine.AMFIVariant) throws -> SimulatedMachine { try SimulatedMachine(at: folder.appendingPathComponent(UUID().uuidString), amfi: v) }
        func popover(_ m: SimulatedMachine, _ helper: HelperState = .ready, _ page: Page = .main) async throws -> PopoverView {
            let i = try await m.engine().inspect()
            return PopoverView(model: AppModel(preview: i, helper: helper, machine: m, page: page))
        }
        let unknown = try machine(.unknown), mod = try machine(.mod)
        try render("blocked", await popover(unknown))
        try render("inspection-only", await popover(mod, .unsigned))
        try render("setup", await popover(mod, .notInstalled))
        try render("migration", await popover(mod))
        try render("review", await popover(mod, .ready, .review))
        try render("details", await popover(mod, .ready, .details))
        let e = mod.engine(), plan = try await e.inspect().assessment.plan!
        try await mod.deliverPayloads(for: plan, to: e)
        _ = try await e.start(planDigest: plan.digest, trustApproved: true)
        try render("restart", await popover(mod))
        try render("backups", await popover(mod, .ready, .backups))
        try render("fallback", await popover(mod, .ready, .fallback))
        mod.reboot(); _ = try await e.resume(); mod.reboot()
        try render("ready-to-verify", await popover(mod))
        _ = try await e.complete(metal: MetalReport(deviceName: "Intel UHD Graphics 770", isIntel: true, workloadPassed: true, detail: ""), displayUsable: true)
        try render("up-to-date", await popover(mod))
        try render("empty", PopoverView(model: AppModel(preview: nil, helper: .notInstalled)))
        UserDefaults.standard.set(false, forKey: "welcomed")
        try render("welcome", PopoverView(model: AppModel(preview: nil, helper: .notInstalled)))
        try render("settings", SettingsView(model: AppModel(preview: nil, helper: .ready)))
    }
}
