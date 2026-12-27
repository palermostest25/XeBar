import XCTest
@testable import XeBarCore

final class PresentationTests: MachineTestCase {
    func title(_ i: Inspection?, helper: HelperState = .ready, offline: Bool = false, checking: Bool = false, error: String? = nil) -> String {
        StatusPresentation.make(.init(inspection: i, helper: helper, offline: offline, checking: checking, error: error)).title
    }

    func testStates() async throws {
        XCTAssertEqual(title(nil), "Not checked yet")
        XCTAssertEqual(title(nil, checking: true), "Checking this Mac")
        var m = try machine(.unknown)
        var i = try await m.engine().inspect()
        let blocked = StatusPresentation.make(.init(inspection: i, helper: .ready))
        XCTAssertEqual(blocked.title, "Update blocked")
        XCTAssertTrue(blocked.next!.hasPrefix("Nothing was changed."))
        XCTAssertEqual(title(i, helper: .unsigned), "Inspection only")
        XCTAssertEqual(title(i, helper: .needsApproval), "Waiting for your approval")

        m = try machine(.mod)
        let engine = m.engine()
        i = try await engine.inspect()
        XCTAssertEqual(title(i), "Review migration")
        XCTAssertFalse(StatusPresentation.make(.init(inspection: i, helper: .ready, offline: true)).actionEnabled)
        var rows = ComponentRow.rows(i, upstream: [.whateverXe: UpstreamStatus(latest: Version("0.9.1")!)])
        XCTAssertEqual(rows.map(\.component), [.whateverXe, .graphics, .amfiAnchor, .amfiAnchorInjector, .amfiPass])
        XCTAssertEqual(rows[0].installed, "0.7.0")
        XCTAssertEqual(rows[0].compatible, "0.9.0")
        XCTAssertEqual(rows[0].awaitingReview, "0.9.1")

        try await begin(m, engine)
        i = try await engine.inspect()
        XCTAssertEqual(title(i), "Restart required")
        rows = ComponentRow.rows(i, upstream: [:])
        XCTAssertEqual(rows[0].note, "0.7.0 is running", "A pending restart is not shown as a finished installation")
        var steps = ProgressStep.steps(journal: i.journal, plan: nil, downloading: false, restartPending: i.restartPending)
        XCTAssertEqual(steps.filter { $0.state == .active }.map(\.title), ["Restart"])
        m.reboot()
        i = try await engine.inspect()
        XCTAssertEqual(title(i), "Ready to continue")
        _ = try await engine.resume()
        i = try await engine.inspect()
        steps = ProgressStep.steps(journal: i.journal, plan: nil, downloading: false, restartPending: i.restartPending)
        XCTAssertEqual(steps.filter { $0.state == .active }.map(\.title), ["Restart to load Graphics"])
        m.reboot()
        i = try await engine.inspect()
        XCTAssertEqual(title(i), "Ready to verify")
        _ = try await engine.complete(metal: goodMetal, displayUsable: true)
        i = try await engine.inspect()
        XCTAssertEqual(title(i), "Up to date")
        XCTAssertEqual(title(i, offline: true), "Up to date when last checked")
        XCTAssertTrue(ProgressStep.steps(journal: i.journal, plan: nil, downloading: false, restartPending: false).allSatisfy { $0.state == .done })
    }

    func testHelperRequestsThatWriteNeedAuthorization() throws {
        for r: HelperRequest in [.backup, .resume, .start(planDigest: "", trustApproved: true), .restore(backupID: ""), .confirmTarget(uuid: ""), .createFallback(backupID: "", partitionUUID: ""), .acknowledge, .revealBootDisk] {
            XCTAssertTrue(r.needsAuthorization)
            XCTAssertEqual(try HelperCodec.decode(HelperRequest.self, HelperCodec.encode(r)), r)
        }
        XCTAssertThrowsError(try HelperCodec.decode(HelperRequest.self, Data(#"{"run":{"command":"rm"}}"#.utf8)))
    }

    func testPersonalBuildIdentity() throws {
        XCTAssertEqual(XeBarIdentity.personalCertificate.count, 40)
        XCTAssertTrue(XeBarIdentity.personalCertificate.allSatisfy { "0123456789abcdef".contains($0) })
        XCTAssertTrue(try XCTUnwrap(Signer.personal.requirement(identifier: "a.b")).contains("certificate leaf = H\"\(XeBarIdentity.personalCertificate)\""))
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = try String(contentsOf: root.appendingPathComponent("install.sh"), encoding: .utf8)
        XCTAssertNotNil(XeBarIdentity.installerVersion(script))
        XCTAssertTrue(script.contains("CERTIFICATE=\(XeBarIdentity.personalCertificate)\n"), "The installer and the app must expect the same signer")
        XCTAssertTrue(script.contains(XeBarIdentity.installCommand))
    }
}
