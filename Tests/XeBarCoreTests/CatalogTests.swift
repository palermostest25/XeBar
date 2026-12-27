import XCTest
@testable import XeBarCore

final class CatalogTests: MachineTestCase {
    func testShippedCatalogIsSignedAndCoherent() throws {
        let catalog = try CatalogEnvelope.open(try XCTUnwrap(CatalogStore.bundledData()))
        // Dated fixtures from the build brief, checked against reviewed upstream data.
        let stack = try XCTUnwrap(catalog.stacks.first { $0.whateverXe == Version("0.9.0")! })
        XCTAssertEqual(stack.graphics, Version("0.4.6")!)
        XCTAssertEqual(stack.minimumLilu, Version("1.7.2")!)
        let mod = try XCTUnwrap(catalog.release(.amfiPass, Version("1.4.1")!, variant: "mod")), stock = try XCTUnwrap(catalog.release(.amfiPass, Version("1.4.1")!, variant: "stock"))
        XCTAssertEqual(mod.files["Contents/Info.plist"], stock.files["Contents/Info.plist"], "The two builds declare the same version")
        XCTAssertNotEqual(mod.files["Contents/MacOS/AMFIPass"], stock.files["Contents/MacOS/AMFIPass"])
        for r in catalog.releases {
            XCTAssertFalse(r.assetName.contains("DEBUG") || r.assetName.contains("AutoPkg"), r.assetName)
            XCTAssertFalse(r.files.isEmpty)
        }
        XCTAssertNotNil(catalog.release(.whateverXe, Version("0.7.0")!), "Rollback identity for the reference Dell")
    }

    func testSignatureTamperingAndUnknownKey() throws {
        let m = try machine()
        let keys = ["simulation": m.publicKey]
        XCTAssertNoThrow(try CatalogEnvelope.open(m.catalogData, keys: keys))
        XCTAssertThrowsError(try CatalogEnvelope.open(m.catalogData)) { XCTAssertEqual($0 as? XeBarError, .catalogSignature) }
        var envelope = try JSONDecoder().decode(CatalogEnvelope.self, from: m.catalogData)
        envelope.payload = Data(String(decoding: envelope.payload, as: UTF8.self).replacingOccurrences(of: "0.9.0", with: "0.9.9").utf8)
        XCTAssertThrowsError(try CatalogEnvelope.open(JSONEncoder().encode(envelope), keys: keys)) { XCTAssertEqual($0 as? XeBarError, .catalogSignature) }
        XCTAssertThrowsError(try CatalogEnvelope.open(Data("{}".utf8), keys: keys))
    }

    func testRollbackIsRefusedAndLastGoodCatalogKept() throws {
        let m = try machine()
        try m.rebuildCatalog(now: Date(), sequence: 5)
        let newer = m.catalogData, store = CatalogStore(directory: folder, keys: ["simulation": m.publicKey], bundled: nil)
        try store.accept(newer)
        try m.rebuildCatalog(now: Date(), sequence: 4)
        XCTAssertThrowsError(try store.accept(m.catalogData)) { XCTAssertEqual($0 as? XeBarError, .catalogRollback) }
        XCTAssertThrowsError(try store.accept(Data("junk".utf8)))
        XCTAssertEqual(store.current()?.catalog.sequence, 5)
        try m.rebuildCatalog(now: Date(), sequence: 5) { $0.revokedSHA256 = ["x"] }
        XCTAssertThrowsError(try store.accept(m.catalogData), "Same sequence, different content")
        try m.rebuildCatalog(now: Date().addingTimeInterval(86_400 * 30), sequence: 9)
        XCTAssertThrowsError(try store.accept(m.catalogData), "Dated in the future")
    }

    func testCatalogRejectsForeignHostsAndMissingReleases() throws {
        let m = try machine()
        try m.rebuildCatalog(now: Date()) { $0.releases[0].assetID = nil; $0.releases[0].url = "https://example.com/x.zip" }
        XCTAssertNil(m.catalogs.current())
        try m.rebuildCatalog(now: Date()) { $0.releases.removeAll { $0.component == .graphics } }
        XCTAssertNil(m.catalogs.current())
        for bad in ["http://github.com/x", "https://github.com.evil.test/x", "https://user@github.com/x", "https://github.com:8443/x"] { XCTAssertFalse(DownloadPolicy.allows(URL(string: bad)!), bad) }
    }
}

final class ReleaseTests: MachineTestCase {
    final class FakeHTTP: HTTPFetching, @unchecked Sendable {
        var handler: (URL, [String: String]) throws -> HTTPResponse
        var calls = 0
        init(_ h: @escaping (URL, [String: String]) throws -> HTTPResponse) { handler = h }
        func get(_ url: URL, headers: [String: String]) async throws -> HTTPResponse { calls += 1; return try handler(url, headers) }
    }

    func release(_ tag: String, draft: Bool = false, pre: Bool = false, assets: [String]) -> UpstreamRelease {
        UpstreamRelease(tag_name: tag, draft: draft, prerelease: pre, html_url: "https://github.com/x", published_at: nil, assets: assets.enumerated().map { UpstreamAsset(id: $0.offset, name: $0.element, size: 1, digest: nil) })
    }

    func testSelection() {
        let graphics = [release("v0.5.0", draft: true, assets: []), release("v0.4.9", pre: true, assets: []), release("nightly", assets: []),
                        release("v0.4.6", assets: ["AutoPkg-Assets.pkg", "SHA256SUMS", "WhateverXe-Graphics-0.4.6.pkg"]), release("v0.4.10", assets: ["AutoPkg-Assets.pkg"])]
        let newest = AssetSelector.newest(graphics, for: .graphics)
        XCTAssertEqual(newest?.1, Version("0.4.10")!)
        XCTAssertNil(newest?.2, "AutoPkg must never stand in for a missing standard package")
        let wex = AssetSelector.newest([release("0.9.0", assets: ["WhateverXe-0.9.0-DEBUG.zip", "WhateverXe-0.9.0-RELEASE.zip", "WhateverXe-0.9.0.dSYM.zip"])], for: .whateverXe)
        XCTAssertEqual(wex?.2?.name, "WhateverXe-0.9.0-RELEASE.zip")
    }

    func testETagRateLimitBackoffAndOfflineCache() async throws {
        let body = try JSONEncoder().encode([release("0.9.0", assets: ["WhateverXe-0.9.0-RELEASE.zip"])])
        let http = FakeHTTP { _, _ in HTTPResponse(status: 200, headers: ["ETag": "abc"], body: body) }
        nonisolated(unsafe) var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let monitor = ReleaseMonitor(http: http, directory: folder, now: { clock })
        var status = await monitor.refresh()
        XCTAssertEqual(status[.whateverXe]?.latest, Version("0.9.0")!)
        XCTAssertNil(status[.whateverXe]?.problem)
        http.handler = { _, h in XCTAssertEqual(h["If-None-Match"], "abc"); return HTTPResponse(status: 304) }
        clock += 100
        status = await monitor.refresh()
        XCTAssertEqual(status[.whateverXe]?.checkedAt, clock)
        http.handler = { _, _ in HTTPResponse(status: 403, headers: ["Retry-After": "600"]) }
        http.calls = 0
        status = await monitor.refresh()
        XCTAssertEqual(http.calls, 1, "One refusal stops the remaining requests")
        XCTAssertEqual(status[.whateverXe]?.latest, Version("0.9.0")!)
        XCTAssertNotNil(status[.whateverXe]?.problem)
        // A new session starts from the disk cache while offline.
        clock += 10_000
        http.handler = { _, _ in throw URLError(.notConnectedToInternet) }
        let offline = await ReleaseMonitor(http: http, directory: folder, now: { clock }).refresh()
        XCTAssertEqual(offline[.whateverXe]?.latest, Version("0.9.0")!)
        XCTAssertNotNil(offline[.whateverXe]?.problem)
    }
}
