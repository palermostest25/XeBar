import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

public enum Component: String, Codable, CaseIterable, Sendable, Comparable {
    case whateverXe, graphics, lilu, amfiAnchor, amfiAnchorInjector, amfiPass, openCore

    public var title: String {
        switch self {
        case .whateverXe: return "WhateverXe"
        case .graphics: return "Graphics"
        case .lilu: return "Lilu"
        case .amfiAnchor: return "AMFIAnchor"
        case .amfiAnchorInjector: return "AMFIAnchorInjector"
        case .amfiPass: return "AMFIPass"
        case .openCore: return "OpenCore"
        }
    }

    public var bundleID: String? {
        switch self {
        case .whateverXe: return "org.b00t0x.WhateverXe"
        case .lilu: return "as.vit9696.Lilu"
        case .amfiAnchor: return "org.b00t0x.AMFIAnchor"
        case .amfiAnchorInjector: return "org.b00t0x.AMFIAnchorInjector"
        case .amfiPass: return "com.dhinakg.AMFIPass"
        case .graphics, .openCore: return nil
        }
    }

    public static func < (a: Component, b: Component) -> Bool {
        allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
    }
}

/// One reviewed upstream asset, bound to its repository, tag, asset ID and digest.
public struct CatalogRelease: Codable, Equatable, Sendable {
    public var component: Component
    public var version: Version
    /// "stock" or "mod" for AMFIPass; nil elsewhere.
    public var variant: String?
    public var repository: String
    public var tag: String
    public var assetID: Int?
    public var assetName: String
    /// Used only for files that live in a source tree. Always pinned to a commit.
    public var url: String?
    public var size: Int64
    public var sha256: String
    /// Folder inside the ZIP that holds the bundle.
    public var archivePath: String?
    /// SHA-256 of every installed file, relative to the bundle (kexts) or to `/` (Graphics).
    public var files: [String: String]
    public var notesURL: String?

    public var filesDigest: String { SafeFiles.digest(of: files) }

    public var downloadURL: URL? {
        if let assetID { return URL(string: "https://api.github.com/repos/\(repository)/releases/assets/\(assetID)") }
        return url.flatMap(URL.init(string:))
    }

    /// The public address of the same release file. GitHub limits anonymous API requests per network address, but not these.
    public var alternateURL: URL? {
        guard assetID != nil else { return nil }
        return URL(string: "https://github.com/\(repository)/releases/download")?.appendingPathComponent(tag).appendingPathComponent(assetName)
    }
}

public struct OSRange: Codable, Equatable, Sendable {
    public var name: String
    public var receiptID: String
    public var minimum: Version
    public var before: Version
    public func contains(_ v: Version) -> Bool { v >= minimum && v < before }
}

/// A reviewed combination that XeBar may install together.
public struct CompatibleStack: Codable, Equatable, Sendable {
    public var id: String
    public var whateverXe: Version
    public var graphics: Version
    public var minimumLilu: Version
    public var lilu: Version
    public var amfiAnchor: Version
    public var amfiAnchorInjector: Version
    public var os: OSRange
    public var gpuIDs: [String]
    public var cpuBrands: [String]
    public var requiredBootArgs: [String]
    public var requiredSIP: UInt32
    public var evidence: [String]
}

public struct OpenCoreIdentity: Codable, Equatable, Sendable {
    public var version: Version
    public var efiSHA256: [String]
    public var archive: CatalogRelease
    public var validatorPath: String
    public var validatorSHA256: String
}

public struct TrustAnchor: Codable, Equatable, Sendable {
    public var id: String
    public var spkiSHA256: String
    public var signer: String
    public var grants: String
}

public struct Catalog: Codable, Equatable, Sendable {
    public var schema: Int
    public var sequence: Int
    public var issuedAt: Date
    public var expiresAt: Date
    public var trustAnchor: TrustAnchor
    public var stacks: [CompatibleStack]
    public var releases: [CatalogRelease]
    public var openCore: [OpenCoreIdentity]
    public var revokedSHA256: [String]

    public func release(_ component: Component, _ version: Version, variant: String? = nil) -> CatalogRelease? {
        releases.first { $0.component == component && $0.version == version && $0.variant == variant && !revokedSHA256.contains($0.sha256) }
    }

    /// Identifies a bundle by the content of every file, never by its version string alone.
    public func identify(_ component: Component, files: [String: String]) -> CatalogRelease? {
        // Signature resources can be absent from hand-copied kexts, so the executable and Info.plist decide.
        func core(_ f: [String: String]) -> [String: String] { f.filter { !$0.key.contains("_CodeSignature/") && !$0.key.hasSuffix(".DS_Store") && !$0.key.contains("/._") && !$0.key.hasPrefix("._") } }
        return releases.first { $0.component == component && !$0.files.isEmpty && core($0.files) == core(files) }
    }

    static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

    func validate() throws {
        guard schema == 1 else { throw XeBarError.catalogMalformed("Schema \(schema) needs a newer version of XeBar.") }
        guard expiresAt > issuedAt else { throw XeBarError.catalogMalformed("Its dates are invalid.") }
        let hexDigits = Set("0123456789abcdef")
        for r in releases + openCore.map(\.archive) {
            guard r.sha256.count == 64, r.sha256.allSatisfy(hexDigits.contains), r.size > 0, r.size < 1 << 30,
                  let url = r.downloadURL, url.scheme == "https", DownloadPolicy.allows(url) else {
                throw XeBarError.catalogMalformed("\(r.assetName) has no usable source or digest.")
            }
            for path in r.files.keys { try SafeFiles.relative(path) }
            if let p = r.archivePath { try SafeFiles.relative(p) }
        }
        for s in stacks {
            guard release(.whateverXe, s.whateverXe) != nil, release(.graphics, s.graphics) != nil, release(.lilu, s.lilu) != nil,
                  release(.amfiAnchor, s.amfiAnchor) != nil, release(.amfiAnchorInjector, s.amfiAnchorInjector) != nil else {
                throw XeBarError.catalogMalformed("Combination \(s.id) refers to a missing release.")
            }
        }
    }
}

public enum DownloadPolicy {
    /// GitHub's API, its asset storage and commit-pinned raw files. Nothing else is ever contacted for payloads.
    static let hosts: Set<String> = [
        "api.github.com", "github.com", "raw.githubusercontent.com",
        "objects.githubusercontent.com", "release-assets.githubusercontent.com",
    ]
    public static func allows(_ url: URL) -> Bool {
        url.scheme == "https" && url.user == nil && url.port == nil && hosts.contains(url.host?.lowercased() ?? "")
    }
}

/// Signed wrapper: the signature covers the exact payload bytes.
public struct CatalogEnvelope: Codable, Sendable {
    public var keyID: String
    public var payload: Data
    public var signature: Data

    static let context = Data("XeBar compatibility catalog v1\n".utf8)

    /// Public halves of the catalog signing keys. The private halves are never in this repository.
    public static let pinnedKeys: [String: String] = [
        "2026-12": "3c5OzEemOKNinm3el9z2JavHqcVeUFiCVQT3ySGYWGw=",
    ]

    public static func open(_ data: Data, keys: [String: String] = pinnedKeys) throws -> Catalog {
        guard data.count < 16 << 20, let envelope = try? JSONDecoder().decode(CatalogEnvelope.self, from: data) else {
            throw XeBarError.catalogMalformed("It is not a signed catalog.")
        }
        guard let encoded = keys[envelope.keyID], let raw = Data(base64Encoded: encoded),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw),
              key.isValidSignature(envelope.signature, for: context + envelope.payload) else { throw XeBarError.catalogSignature }
        let catalog: Catalog
        do { catalog = try Catalog.decoder.decode(Catalog.self, from: envelope.payload) } catch { throw XeBarError.catalogMalformed("\(error)") }
        try catalog.validate()
        return catalog
    }

    public static func sign(payload: Data, keyID: String, privateKey: Data) throws -> Data {
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: privateKey)
        let envelope = CatalogEnvelope(keyID: keyID, payload: payload, signature: try key.signature(for: context + payload))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return try encoder.encode(envelope)
    }

    public static func makeKey() -> (privateKey: Data, publicKey: Data) {
        let key = Curve25519.Signing.PrivateKey()
        return (key.rawRepresentation, key.publicKey.rawRepresentation)
    }
}

/// Holds the newest verified catalog and refuses to go backwards.
public struct CatalogStore: Sendable {
    let file: URL
    let keys: [String: String]
    let bundled: Data?

    public init(directory: URL, keys: [String: String] = CatalogEnvelope.pinnedKeys, bundled: Data? = CatalogStore.bundledData()) {
        file = directory.appendingPathComponent("catalog.signed.json")
        self.keys = keys
        self.bundled = bundled
    }

    public static func bundledData() -> Data? {
        // Bundle.module traps if resources are missing, so look in the app's own Resources first.
        for base in [Bundle.main.resourceURL, Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("Resources")] {
            if let base, let data = try? Data(contentsOf: base.appendingPathComponent("catalog.signed.json")) { return data }
        }
        #if XEBAR_APP_BUNDLE
        return nil
        #else
        return Bundle.module.url(forResource: "catalog.signed", withExtension: "json").flatMap { try? Data(contentsOf: $0) }
        #endif
    }

    public func current() -> (catalog: Catalog, data: Data)? {
        [try? SafeFiles.read(file), bundled].compactMap { $0 }
            .compactMap { data in (try? CatalogEnvelope.open(data, keys: keys)).map { ($0, data) } }
            .max { $0.0.sequence < $1.0.sequence }
    }

    /// Verifies and stores a candidate. The last verified catalog survives any failure.
    @discardableResult
    public func accept(_ data: Data, now: Date = Date()) throws -> Catalog {
        let candidate = try CatalogEnvelope.open(data, keys: keys)
        guard candidate.issuedAt < now.addingTimeInterval(86_400) else { throw XeBarError.catalogMalformed("It is dated in the future.") }
        if let existing = current() {
            if candidate.sequence < existing.catalog.sequence { throw XeBarError.catalogRollback }
            if candidate.sequence == existing.catalog.sequence, candidate != existing.catalog { throw XeBarError.catalogRollback }
        }
        try SafeFiles.makeDirectory(file.deletingLastPathComponent())
        try SafeFiles.writeAtomically(data, to: file, mode: 0o644)
        return candidate
    }
}
