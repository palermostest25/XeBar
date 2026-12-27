import XCTest
import ZIPFoundation
@testable import XeBarCore

/// Runs the boot-disk stage with the shipped catalog, the real upstream downloads and OpenCore's real validator.
/// Needs the files fetched by `Tools/catalog.py build`; point CATALOG_CACHE at them. Skipped otherwise.
final class RealPayloadTests: MachineTestCase {
    struct RealValidator: ConfigValidating {
        let cache: URL, linuxTool: URL
        func issues(config: URL, validator: URL) async throws -> [String] {
            let p = Process(), out = Pipe()
            #if os(macOS)
            p.executableURL = validator
            #else
            p.executableURL = linuxTool
            #endif
            p.arguments = [config.path]
            p.standardOutput = out
            try p.run()
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            return OCValidate.issues(output: text, status: p.terminationStatus)
        }
    }

    func testMigrationWithRealUpstreamFiles() async throws {
        guard let path = ProcessInfo.processInfo.environment["CATALOG_CACHE"] else { throw XCTSkip("CATALOG_CACHE is not set") }
        let cache = URL(fileURLWithPath: path)
        let m = try machine(.mod), catalogs = CatalogStore(directory: folder.appendingPathComponent("c")), catalog = try XCTUnwrap(catalogs.current()).catalog
        let guid = EFIInventory.appleNVRAM

        // A real OpenCore 1.0.8 folder with the real extensions that the reference computer uses.
        let oc = try XCTUnwrap(catalog.openCore.first { $0.version == Version("1.0.8")! }), ocZip = cache.appendingPathComponent(oc.archive.sha256)
        try FileManager.default.removeItem(at: m.efi)
        try ArchiveExtractor.extract(ocZip, folder: "X64/EFI", to: m.efi.appendingPathComponent("EFI"))
        let docs = folder.appendingPathComponent("docs"), tools = folder.appendingPathComponent("tools")
        try ArchiveExtractor.extract(ocZip, folder: "Docs", to: docs)
        try ArchiveExtractor.extract(ocZip, folder: "Utilities/ocvalidate", to: tools)
        chmod(tools.appendingPathComponent("ocvalidate.linux").path, 0o755)
        let kexts = m.efi.appendingPathComponent("EFI/OC/Kexts")
        var entries: [PlistValue] = []
        func add(_ c: Component, _ v: String, _ variant: String? = nil) throws {
            let r = try XCTUnwrap(catalog.release(c, Version(v)!, variant: variant))
            try ArchiveExtractor.extract(cache.appendingPathComponent(r.sha256), folder: r.archivePath!, to: kexts.appendingPathComponent("\(c.title).kext"))
            entries.append(.dictionary(["Arch": .string("Any"), "BundlePath": .string("\(c.title).kext"), "Comment": .string(""), "Enabled": .bool(true), "ExecutablePath": .string("Contents/MacOS/\(c.title)"),
                                        "MaxKernel": .string(""), "MinKernel": .string(""), "PlistPath": .string("Contents/Info.plist")]))
        }
        try add(.lilu, "1.7.2"); try add(.amfiPass, "1.4.1", "mod"); try add(.whateverXe, "0.7.0")
        var config = try PlistValue(data: Data(contentsOf: docs.appendingPathComponent("Sample.plist")))
        config[path: ["Kernel", "Add"]] = .array(entries)
        config[path: ["Misc", "Security", "Vault"]] = .string("Optional")
        config[path: ["Misc", "Tools"]] = .array([])
        config[path: ["ACPI", "Add"]] = .array([])
        config[path: ["UEFI", "Drivers"]] = .array((config[path: ["UEFI", "Drivers"]]?.array ?? []).filter { $0["Path"]?.string == "OpenRuntime.efi" })
        config[path: ["NVRAM", "Add", guid, "boot-args"]] = .string("keepsyms=1")
        config[path: ["NVRAM", "Add", guid, "csr-active-config"]] = .data(Data([3, 8, 0, 0]))
        let configURL = m.efi.appendingPathComponent(EFIInventory.configPath)
        try config.xml().write(to: configURL)
        // The simulated Graphics files are not in the shipped catalog, so start without any.
        for path in ["Library/Extensions", "Library/GPUBundles"] { try FileManager.default.removeItem(at: m.systemRoot.appendingPathComponent(path)) }
        for f in try FileManager.default.contentsOfDirectory(at: m.systemRoot.appendingPathComponent("private/var/db/receipts"), includingPropertiesForKeys: nil) { try FileManager.default.removeItem(at: f) }
        m.reboot()

        let validator = RealValidator(cache: cache, linuxTool: tools.appendingPathComponent("ocvalidate.linux"))
        let engine = UpdateEngine(store: m.storeRoot, systemRoot: m.systemRoot, catalogs: catalogs, dependencies: .init(probe: m, volumes: m, installer: m, validator: validator))
        let before = try await validator.issues(config: configURL, validator: tools.appendingPathComponent("ocvalidate"))
        XCTAssertEqual(before, [])
        let a = try await engine.inspect().assessment
        XCTAssertEqual(a.blockers, [])
        let plan = try XCTUnwrap(a.plan)
        for r in plan.payloads(in: catalog) { try await engine.importPayload(sha256: r.sha256, from: FileHandle(forReadingFrom: cache.appendingPathComponent(r.sha256))) }
        let j = try await engine.start(planDigest: plan.digest, trustApproved: true)
        XCTAssertEqual(j.phase, .awaitingDriverRestart)
        let after = try EFIInventory.scan(root: m.efi, partitionUUID: "x", catalog: catalog)
        XCTAssertEqual(after.entries.map(\.bundlePath), ["Lilu.kext", "AMFIAnchor.kext", "AMFIAnchorInjector.kext", "WhateverXe.kext"])
        XCTAssertEqual(after.entries.last?.version, "0.9.0")
        XCTAssertEqual(after.entries[2].anchorKeys, [catalog.trustAnchor.spkiSHA256])
        XCTAssertEqual(after.configBootArgs, "keepsyms=1 -allow3d -disablegfxfirmware")
        let issues = try await validator.issues(config: configURL, validator: tools.appendingPathComponent("ocvalidate"))
        XCTAssertEqual(issues, [])
        try Data("<plist><dict/></plist>".utf8).write(to: folder.appendingPathComponent("bad.plist"))
        let bad = try await validator.issues(config: folder.appendingPathComponent("bad.plist"), validator: tools.appendingPathComponent("ocvalidate"))
        XCTAssertFalse(bad.isEmpty)
        let final = try PlistValue(data: Data(contentsOf: configURL))
        for key in ["ACPI", "Booter", "DeviceProperties", "Misc", "PlatformInfo", "UEFI"] { XCTAssertEqual(final[key], config[key], key) }
    }
}
