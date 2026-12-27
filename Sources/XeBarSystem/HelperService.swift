import Foundation
import os
import XeBarCore

/// Privileged side. Accepts connections only from the XeBar app signed by the same Developer ID team.
public final class HelperService: NSObject, NSXPCListenerDelegate, XeBarHelperXPC, @unchecked Sendable {
    static let log = Logger(subsystem: XeBarIdentity.helperID, category: "helper")
    let store: URL
    let engine: UpdateEngine
    let catalogs: CatalogStore
    let volumes: LiveVolumes
    let authorize: @Sendable (Data) -> Bool
    private let startup: Task<Void, Never>
    private let lock = NSLock()
    private var active = 0
    private var lastUse = Date()

    public init(store: URL, engine: UpdateEngine, catalogs: CatalogStore, volumes: LiveVolumes, authorize: @escaping @Sendable (Data) -> Bool) {
        self.store = store
        self.engine = engine
        self.catalogs = catalogs
        self.volumes = volumes
        self.authorize = authorize
        startup = Task {
            do { try await engine.recover() } catch { Self.log.error("Recovery is waiting: \(error.localizedDescription, privacy: .public)") }
        }
    }

    public static func live() -> HelperService {
        let store = URL(fileURLWithPath: XeBarIdentity.storePath), catalogs = CatalogStore(directory: store)
        let volumes = LiveVolumes(mounts: store.appendingPathComponent("Mounts"))
        let engine = UpdateEngine(store: store, systemRoot: URL(fileURLWithPath: "/"), catalogs: catalogs,
                                  dependencies: .init(probe: LiveProbe(), volumes: volumes, installer: LiveInstaller(), validator: LiveValidator(store: store)))
        return HelperService(store: store, engine: engine, catalogs: catalogs, volumes: volumes, authorize: AdminAuthorization.verify)
    }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // The listener's code requirement has already been set; this repeats it per connection.
        guard let team = CodeIdentity.team(), let requirement = XeBarIdentity.requirement(identifier: XeBarIdentity.appID, team: team) else { return false }
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with: XeBarHelperXPC.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    public var isIdle: Bool { lock.withLock { active == 0 && Date().timeIntervalSince(lastUse) > 90 } }

    private func track(_ delta: Int) { lock.withLock { active += delta; lastUse = Date() } }

    private func answer(_ reply: @escaping @Sendable (Data) -> Void, _ body: @escaping @Sendable () async throws -> HelperResponse) {
        track(1)
        Task {
            let response: HelperResponse
            do { response = try await body() } catch {
                Self.log.error("\(error.localizedDescription, privacy: .public)")
                response = .failure(error.localizedDescription)
            }
            reply((try? HelperCodec.encode(response)) ?? Data())
            track(-1)
        }
    }

    public func handle(_ request: Data, authorization: Data, reply: @escaping @Sendable (Data) -> Void) {
        answer(reply) { [self] in
            guard request.count < 32 << 20 else { throw XeBarError.unsupported("The request is too large.") }
            let r = try HelperCodec.decode(HelperRequest.self, request)
            if r.needsAuthorization, !authorize(authorization) { throw XeBarError.unauthorized }
            return try await perform(r)
        }
    }

    public func importPayload(_ sha256: String, file: FileHandle, authorization: Data, reply: @escaping @Sendable (Data) -> Void) {
        nonisolated(unsafe) let file = file
        answer(reply) { [self] in
            guard authorize(authorization) else { throw XeBarError.unauthorized }
            await startup.value
            try await engine.importPayload(sha256: sha256, from: file)
            return .done
        }
    }

    private var revealed: URL { store.appendingPathComponent("revealed-mount") }

    private func perform(_ request: HelperRequest) async throws -> HelperResponse {
        // These two must answer while an operation is running.
        if case .journal = request { return .journal(engine.currentJournal()) }
        if case .cancel = request { engine.requestCancel(); return .done }
        await startup.value
        switch request {
        case .journal, .cancel: return .done
        case .inspect: return .inspection(try await engine.inspect())
        case .resume: return .journal(try await engine.resume())
        case .hasPayload(let sha): return .flag(await engine.hasPayload(sha256: sha))
        case .importCatalog(let data): try catalogs.accept(data); return .done
        case .confirmTarget(let uuid): return .inspection(try await engine.confirmTarget(uuid))
        case .backup:
            let backup = try await engine.backupOnly()
            allowAdministratorsToRead()
            return .backup(backup)
        case .start(let digest, let trust):
            defer { allowAdministratorsToRead() }
            return .journal(try await engine.start(planDigest: digest, trustApproved: trust))
        case .complete(let metal, let usable):
            defer { allowAdministratorsToRead() }
            return .journal(try await engine.complete(metal: metal, displayUsable: usable))
        case .restore(let id):
            defer { allowAdministratorsToRead() }
            return .journal(try await engine.restore(id))
        case .createFallback(let backup, let partition): try await engine.createFallback(backupID: backup, partitionUUID: partition); return .done
        case .acknowledge: try await engine.acknowledge(); return .done
        case .revealBootDisk:
            let i = try await engine.inspect()
            guard let p = i.host.partitions.first(where: { $0.uuid == i.targetUUID }) else { throw XeBarError.targetChanged("The boot disk has not been identified.") }
            let v = try await volumes.reveal(p)
            if v.mountedByXeBar { try SafeFiles.writeAtomically(Data(v.url.path.utf8), to: revealed) }
            return .path(v.url.path)
        case .ejectBootDisk:
            guard let path = (try? SafeFiles.read(revealed)).map({ String(decoding: $0, as: UTF8.self) }), path.hasPrefix("/Volumes/") else {
                throw XeBarError.unsupported("XeBar did not mount the boot disk, so it will not eject it.")
            }
            try await volumes.unmount(MountedVolume(uuid: "", url: URL(fileURLWithPath: path), mountedByXeBar: true))
            try SafeFiles.remove(revealed)
            return .done
        }
    }

    /// Backups belong to root. Administrators may read and export them; nobody else can, because they contain identifiers.
    private func allowAdministratorsToRead() {
        guard geteuid() == 0, let admin = getgrnam("admin")?.pointee.gr_gid else { return }
        chown(store.path, 0, admin)
        let backups = store.appendingPathComponent("Backups")
        chown(backups.path, 0, admin)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: backups.path)) ?? [] {
            let folder = backups.appendingPathComponent(name)
            chown(folder.path, 0, admin)
            chmod(folder.path, 0o750)
            chown(folder.appendingPathComponent("manifest.json").path, 0, admin)
        }
    }
}
