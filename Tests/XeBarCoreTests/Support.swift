import XCTest
@testable import XeBarCore

struct PowerLoss: AbruptStop {}

class MachineTestCase: XCTestCase {
    var folder: URL!
    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("xebar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folder = folder.resolvingSymlinksInPath()
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    func machine(_ amfi: SimulatedMachine.AMFIVariant = .mod, wex: String = "0.7.0", graphics: String = "0.4.0") throws -> SimulatedMachine {
        try SimulatedMachine(at: folder.appendingPathComponent("m-\(UUID().uuidString.prefix(6))"), amfi: amfi, whateverXe: wex, graphics: graphics)
    }

    /// Everything on the boot partition, by content.
    func hashes(_ url: URL) throws -> [String: String] { try SafeFiles.inventory(url).mapValues(\.sha256) }
    func graphicsHashes(_ m: SimulatedMachine) throws -> [String: String] {
        try hashes(m.systemRoot).filter { $0.key.hasPrefix("Library/Extensions") || $0.key.hasPrefix("Library/GPUBundles") || $0.key.hasPrefix("private/") }
    }

    @discardableResult
    func begin(_ m: SimulatedMachine, _ e: UpdateEngine) async throws -> Journal {
        let plan = try await XCTUnwrapAsync(await e.inspect().assessment.plan)
        try await m.deliverPayloads(for: plan, to: e)
        return try await e.start(planDigest: plan.digest, trustApproved: true)
    }

    func XCTUnwrapAsync<T>(_ v: T?) async throws -> T { try XCTUnwrap(v) }

    func assertThrows(_ expected: (XeBarError) -> Bool, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
        do { try await body(); XCTFail("Expected an error", file: file, line: line) }
        catch let e as XeBarError { XCTAssertTrue(expected(e), "Unexpected error \(e)", file: file, line: line) }
        catch { XCTFail("Unexpected error \(error)", file: file, line: line) }
    }

    let goodMetal = MetalReport(deviceName: "Intel UHD Graphics 770", isIntel: true, workloadPassed: true, detail: "")
}
