import Foundation
import Security
import ServiceManagement
import XeBarCore

@objc public protocol XeBarHelperXPC {
    /// `request` is an encoded `HelperRequest`; `authorization` is an AuthorizationExternalForm.
    func handle(_ request: Data, authorization: Data, reply: @escaping @Sendable (Data) -> Void)
    func importPayload(_ sha256: String, file: FileHandle, authorization: Data, reply: @escaping @Sendable (Data) -> Void)
}

public enum CodeIdentity {
    public static func signer() -> Signer? {
        var code: SecCode?, staticCode: SecStaticCode?, info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code, SecCodeCheckValidity(code, [], nil) == errSecSuccess,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let facts = info as? [String: Any], let identifier = facts[kSecCodeInfoIdentifier as String] as? String else { return nil }
        if let team = facts[kSecCodeInfoTeamIdentifier as String] as? String { return .developerID(team: team) }
        var personal: SecRequirement?
        guard [XeBarIdentity.appID, XeBarIdentity.helperID].contains(identifier),
              SecRequirementCreateWithString(XeBarIdentity.personalRequirement(identifier: identifier) as CFString, [], &personal) == errSecSuccess,
              SecCodeCheckValidity(code, [], personal) == errSecSuccess else { return nil }
        return .personal
    }
}

/// Administrator authorization, granted in the app and checked again in the helper.
public final class AdminAuthorization {
    private var ref: AuthorizationRef?
    public init() {}
    deinit { if let ref { AuthorizationFree(ref, [.destroyRights]) } }

    private static func copy(_ ref: AuthorizationRef, _ flags: AuthorizationFlags) -> OSStatus {
        XeBarIdentity.authorizationRight.withCString { name in
            var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &item) { p in
                var rights = AuthorizationRights(count: 1, items: p)
                return AuthorizationCopyRights(ref, &rights, nil, flags, nil)
            }
        }
    }

    /// Shows the macOS authentication dialog when needed. XeBar never sees the password.
    public func request() throws -> Data {
        if ref == nil { guard AuthorizationCreate(nil, nil, [], &ref) == errAuthorizationSuccess else { throw XeBarError.unauthorized } }
        guard let ref, Self.copy(ref, [.interactionAllowed, .extendRights, .preAuthorize]) == errAuthorizationSuccess else { throw XeBarError.unauthorized }
        var form = AuthorizationExternalForm()
        guard AuthorizationMakeExternalForm(ref, &form) == errAuthorizationSuccess else { throw XeBarError.unauthorized }
        return withUnsafeBytes(of: &form) { Data($0) }
    }

    /// Helper side. Never shows a dialog.
    public static func verify(_ data: Data) -> Bool {
        guard data.count == MemoryLayout<AuthorizationExternalForm>.size else { return false }
        var form = AuthorizationExternalForm(), ref: AuthorizationRef?
        withUnsafeMutableBytes(of: &form) { _ = data.copyBytes(to: $0) }
        guard AuthorizationCreateFromExternalForm(&form, &ref) == errAuthorizationSuccess, let ref else { return false }
        defer { AuthorizationFree(ref, []) }
        return copy(ref, [.extendRights]) == errAuthorizationSuccess
    }

    /// Defines the right: an administrator must authenticate, and the grant lapses after five minutes.
    public static func defineRight() {
        var ref: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &ref) == errAuthorizationSuccess, let ref else { return }
        defer { AuthorizationFree(ref, []) }
        let rule: [String: Any] = ["class": "user", "group": "admin", "timeout": 300, "shared": false, "allow-root": false, "authenticate-user": true, "version": 1]
        AuthorizationRightSet(ref, XeBarIdentity.authorizationRight, rule as CFDictionary, "XeBar wants to update or restore your graphics setup." as CFString, nil, nil)
    }
}

/// App side of the connection.
public final class HelperClient: @unchecked Sendable {
    private let lock = NSLock()
    private var connection: NSXPCConnection?
    public init() {}

    static var service: SMAppService { .daemon(plistName: XeBarIdentity.helperPlist) }

    /// The install command puts the helper here; only the system can write to this folder.
    static let personalPlist = "/Library/LaunchDaemons/\(XeBarIdentity.helperPlist)"

    public func state() -> HelperState {
        guard let signer = CodeIdentity.signer() else { return .unsigned }
        if signer == .personal { return FileManager.default.fileExists(atPath: Self.personalPlist) ? .ready : .notInstalled }
        switch Self.service.status {
        case .enabled: return .ready
        case .requiresApproval: return .needsApproval
        default: return .notInstalled
        }
    }

    public func register() throws {
        guard let signer = CodeIdentity.signer() else { throw XeBarError.unsupported("This development build cannot install its helper.") }
        if signer == .personal { throw XeBarError.unsupported("The helper is missing. Run this command in Terminal to install it: \(XeBarIdentity.installCommand)") }
        try Self.service.register()
    }
    public func unregister() async throws {
        if CodeIdentity.signer() == .personal { throw XeBarError.unsupported("Run this command in Terminal to remove XeBar: \(XeBarIdentity.installCommand) -s -- --uninstall") }
        close()
        try await Self.service.unregister()
    }
    public static func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }

    private func close() { lock.withLock { connection?.invalidate(); connection = nil } }

    private func proxy(_ onError: @escaping @Sendable (Error) -> Void) throws -> XeBarHelperXPC {
        guard let requirement = CodeIdentity.signer()?.requirement(identifier: XeBarIdentity.helperID) else { throw XeBarError.unsupported("This development build cannot use the helper.") }
        let c = lock.withLock { () -> NSXPCConnection in
            if let connection { return connection }
            let c = NSXPCConnection(machServiceName: XeBarIdentity.helperID, options: .privileged)
            c.remoteObjectInterface = NSXPCInterface(with: XeBarHelperXPC.self)
            c.setCodeSigningRequirement(requirement)
            c.invalidationHandler = { [weak self] in self?.lock.withLock { self?.connection = nil } }
            c.interruptionHandler = { [weak self] in self?.close() }
            c.resume()
            connection = c
            return c
        }
        guard let p = c.remoteObjectProxyWithErrorHandler(onError) as? XeBarHelperXPC else { throw XeBarError.unsupported("The helper is not available.") }
        return p
    }

    private func call(_ body: (XeBarHelperXPC, @escaping @Sendable (Data) -> Void) -> Void) async throws -> HelperResponse {
        let data: Data = try await withCheckedThrowingContinuation { c in
            let once = Once(c)
            do { try body(proxy { once.fail(XeBarError.unsupported("The helper stopped responding. \($0.localizedDescription)")) }) { once.succeed($0) } } catch { once.fail(error) }
        }
        let response = try HelperCodec.decode(HelperResponse.self, data)
        if case .failure(let message) = response { throw XeBarError.unsupported(message) }
        return response
    }

    public func send(_ request: HelperRequest, authorization: Data = Data()) async throws -> HelperResponse {
        let data = try HelperCodec.encode(request)
        return try await call { $0.handle(data, authorization: authorization, reply: $1) }
    }

    public func deliver(_ file: URL, sha256: String, authorization: Data) async throws {
        let handle = try FileHandle(forReadingFrom: file)
        _ = try await call { $0.importPayload(sha256, file: handle, authorization: authorization, reply: $1) }
    }

    /// XPC can report an error after a reply; a continuation must only ever be resumed once.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var c: CheckedContinuation<Data, Error>?
        init(_ c: CheckedContinuation<Data, Error>) { self.c = c }
        private func take() -> CheckedContinuation<Data, Error>? { lock.withLock { defer { c = nil }; return c } }
        func succeed(_ d: Data) { take()?.resume(returning: d) }
        func fail(_ e: Error) { take()?.resume(throwing: e) }
    }
}
