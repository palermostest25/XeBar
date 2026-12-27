import XCTest
import ZIPFoundation
@testable import XeBarCore

final class FoundationTests: MachineTestCase {
    func testVersions() {
        let v = { Version($0)! }
        XCTAssertEqual(v("v0.4.6"), v("0.4.6"))
        XCTAssertLessThan(v("0.9.0"), v("0.10.0"))
        XCTAssertLessThan(v("1.0.0-beta.2"), v("1.0.0-beta.11"))
        XCTAssertLessThan(v("1.0.0-rc.1"), v("1.0.0"))
        XCTAssertEqual(v("26.7"), v("26.7.0"))
        XCTAssertEqual(v("1.2.3.0").hashValue, v("1.2.3").hashValue)
        for bad in ["", "latest", "1..2", "1.x", "v", "1.2.3.4.5", "1.0-"] { XCTAssertNil(Version(bad), bad) }
    }

    func testPlistKeepsTypes() throws {
        let original: PlistValue = .dictionary(["b": .bool(true), "i": .integer(1), "r": .real(1), "d": .data(Data([1])), "s": .string("1"), "n": .integer(-1), "big": .integer(2_147_483_648), "e": .array([])])
        XCTAssertEqual(try PlistValue(data: original.xml()), original)
    }

    func testUnsafePaths() throws {
        for bad in ["", "/etc/passwd", "../x", "a/../b", "a//b", "a/./b", "a\\b", "a:b", "a\u{0}b", "a/"] { XCTAssertThrowsError(try SafeFiles.relative(bad), bad) }
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link"), withDestinationURL: URL(fileURLWithPath: "/etc"))
        XCTAssertThrowsError(try SafeFiles.resolve("link/hosts", in: folder))
        XCTAssertThrowsError(try SafeFiles.inventory(folder))
        XCTAssertThrowsError(try SafeFiles.read(folder.appendingPathComponent("link")))
    }

    func testArchiveRejectsTraversalLinksAndDuplicates() throws {
        func archive(_ name: String, _ build: (Archive) throws -> Void) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try build(Archive(url: url, accessMode: .create))
            return url
        }
        func put(_ a: Archive, _ path: String, _ type: Entry.EntryType = .file) throws {
            let d = Data("x".utf8)
            try a.addEntry(with: path, type: type, uncompressedSize: Int64(1)) { (_: Int64, _: Int) in d }
        }
        let out = folder.appendingPathComponent("out")
        for (name, path) in [("a.zip", "K.kext/../../evil"), ("b.zip", "/K.kext/evil")] {
            let url = try archive(name) { try put($0, "K.kext/ok"); try put($0, path) }
            XCTAssertThrowsError(try ArchiveExtractor.extract(url, folder: "K.kext", to: out))
        }
        let link = try archive("c.zip") { try put($0, "K.kext/ok"); try put($0, "K.kext/link", .symlink) }
        XCTAssertThrowsError(try ArchiveExtractor.extract(link, folder: "K.kext", to: out))
        let duplicate = try archive("d.zip") { try put($0, "K.kext/ok"); try put($0, "K.kext/OK") }
        XCTAssertThrowsError(try ArchiveExtractor.extract(duplicate, folder: "K.kext", to: out))
        let big = try archive("e.zip") { try put($0, "K.kext/ok") }
        XCTAssertThrowsError(try ArchiveExtractor.extract(big, folder: "K.kext", to: out, maxTotal: 0))
        XCTAssertThrowsError(try ArchiveExtractor.extract(big, folder: "Other.kext", to: out))
        try Data("not a zip".utf8).write(to: folder.appendingPathComponent("f.zip"))
        XCTAssertThrowsError(try ArchiveExtractor.extract(folder.appendingPathComponent("f.zip"), folder: "K.kext", to: out))
        XCTAssertFalse(SafeFiles.exists(out), "Nothing may be written from a rejected archive")
    }

    func testParsers() throws {
        let text = try String(contentsOf: Bundle.module.url(forResource: "Fixtures/showloaded", withExtension: "txt")!, encoding: .utf8)
        let kexts = Parsers.loadedKexts(text)
        XCTAssertEqual(kexts["org.b00t0x.WhateverXe"]?.version, "0.7.0")
        XCTAssertEqual(kexts["as.vit9696.Lilu"]?.version, "1.7.3")
        XCTAssertEqual(kexts["com.dhinakg.AMFIPass"]?.uuid, "0A1B2C3D-1111-3222-8333-444455558888")
        XCTAssertEqual(Parsers.partitionUUID(devicePath: #"PciRoot(0x0)/Pci(0x1D,0x0)/NVMe(0x1,AA-BB)/HD(1,GPT,11111111-AAAA-4BBB-8CCC-000000000001,0x28,0x64000)/\EFI\OC\OpenCore.efi"#), "11111111-AAAA-4BBB-8CCC-000000000001")
        XCTAssertNil(Parsers.partitionUUID(devicePath: "HD(1,MBR,0xDEADBEEF,0x28,0x64000)"))
        XCTAssertEqual(Parsers.littleEndian(Data([3, 8, 0, 0])), 0x803)

        // EFI_LOAD_OPTION: attributes, list length, "OC", PCI node, hard drive node, end.
        var drive: [UInt8] = [4, 1, 42, 0, 1, 0, 0, 0] + [UInt8](repeating: 0, count: 16)
        drive += [0x11, 0x11, 0x11, 0x11, 0xAA, 0xAA, 0xBB, 0x4B, 0x8C, 0xCC, 0, 0, 0, 0, 0, 1, 2, 2]
        let list: [UInt8] = [1, 1, 6, 0, 0, 0] + drive + [0x7F, 0xFF, 4, 0]
        let option = Data([1, 0, 0, 0, UInt8(list.count), 0, 0x4F, 0, 0x43, 0, 0, 0] + list)
        XCTAssertEqual(Parsers.partitionUUID(loadOption: option), "11111111-AAAA-4BBB-8CCC-000000000001")
        for n in 0..<option.count { _ = Parsers.partitionUUID(loadOption: option.prefix(n)) }

        let list1: PlistValue = .array([.dictionary(["InstallStatus": .integer(1), "LoadedAnchors": .array([.dictionary(["Identifier": .string("b00t0x"), "Provider": .string("p")])])])])
        XCTAssertEqual(Parsers.anchorStatus(ioreg: try list1.xml()), AnchorStatus(installStatus: 1, loadedAnchors: ["b00t0x"]))
        let pci: PlistValue = .array([.dictionary(["class-code": .data(Data([0, 0, 3, 0])), "vendor-id": .data(Data([0x86, 0x80, 0, 0])), "device-id": .data(Data([0x80, 0x46, 0, 0])), "model": .data(Data("Intel UHD Graphics 770\0".utf8))]),
                                      .dictionary(["class-code": .data(Data([0, 0, 2, 0])), "vendor-id": .data(Data([0x86, 0x80, 0, 0])), "device-id": .data(Data([1, 2, 0, 0]))])])
        XCTAssertEqual(Parsers.gpus(ioreg: try pci.xml()), [GPU(vendorID: "8086", deviceID: "4680", name: "Intel UHD Graphics 770")])
    }

    func testMachO() {
        XCTAssertEqual(MachO.architectures(SimulatedMachine.macho("x")), [MachO.x86_64])
        let fat = Data([0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, 1, 1, 0, 0, 12] + [UInt8](repeating: 0, count: 40))
        XCTAssertFalse(MachO.architectures(fat).contains(MachO.x86_64))
        XCTAssertEqual(MachO.architectures(Data("#!/bin/sh".utf8)), [])
    }

    func testRedaction() {
        let text = "SystemSerialNumber = C02ABCDEFGHJ id 11111111-AAAA-4BBB-8CCC-000000000001 and 11111111-aaaa-4bbb-8ccc-000000000001 at 192.168.1.20 aa:bb:cc:dd:ee:ff /Users/jane/x /Volumes/Jane's Disk/a WhateverXe 0.9.0 26.7.2 jane"
        let out = Diagnostics.redact(text, userName: "jane", hostName: "janes-mac")
        for secret in ["C02ABCDEFGHJ", "11111111", "192.168", "aa:bb", "jane", "Jane"] { XCTAssertFalse(out.contains(secret), "\(secret) in \(out)") }
        XCTAssertEqual(out.components(separatedBy: "<uuid-1>").count, 3, "The same UUID keeps the same label")
        XCTAssertTrue(out.contains("WhateverXe 0.9.0 26.7.2"))
    }

    func testRequirementNeedsRealTeam() {
        XCTAssertNil(XeBarIdentity.requirement(identifier: "x", team: ""))
        XCTAssertNil(XeBarIdentity.requirement(identifier: "x", team: "ABC\" or true"))
        XCTAssertTrue(XeBarIdentity.requirement(identifier: XeBarIdentity.appID, team: "ABCDE12345")!.contains("subject.OU] = \"ABCDE12345\""))
    }
}
