import CryptoKit
import Foundation

// V3_REMOTE_IDENTITY_FROM_COMPUTER_V1
// Apple refuses most new identities but keeps taking one it has taken before. iLoader on the
// person's own computer usually holds such an identity, made on the same server. They can copy it
// into SideStore's Documents folder as a file, over USB or with the Files app. The app fetches
// nothing by itself, reads the file only when they submit a Remote Mac sign-in, and removes it
// once its content is safely stored.
enum V3ComputerIdentityFile {
    static let name = "RemoteMacIdentity.json"
    static let format = "ssa-remote-mac-identity"
    enum State: String { case ready, unusable }

    // What the credentials form says about the file. Nil without one.
    static func state() -> State? {
        do { return try load() == nil ? nil : .ready } catch { return .unusable }
    }

    // An unusable file stays where it is: the form names it, and sign-in works without it.
    static func take() {
        guard let kept = try? load() else { return }
        do {
            try Keychain.shared.keepRemoteIdentity(kept)
            try FileManager.default.removeItem(at: FileManager.default.documentsDirectory.appendingPathComponent(name))
            debugLog("[V3_AUTH] computer_identity stored")
        } catch { debugLog("[V3_AUTH] computer_identity not_stored") }
    }

    private static func load() throws -> V3KeptRemoteIdentity? {
        guard let folder = try? V3PlacedPairingDirectory(root: FileManager.default.documentsDirectory),
              let file = try folder.read(name) else { return nil }
        return try identity(from: file.data)
    }

    static func identity(from data: Data) throws -> V3KeptRemoteIdentity {
        struct Content: Decodable {
            let format: String, version: Int, server: String
            let identifier: Data, adi_pb: Data
            let client_info: String, user_agent: String
        }
        guard let content = try? JSONDecoder().decode(Content.self, from: data),
              content.format == format, content.version == 1 else { throw V3RemoteIdentityError.invalidRecord }
        // The same identity always gets the same ID, so copying it twice is not a second one.
        let id = Array(SHA256.hash(data: content.identifier + content.adi_pb).prefix(16))
        let kept = V3KeptRemoteIdentity(source: .computer, record: V3RemoteIdentityRecord(schemaVersion: 1,
            identityID: id.withUnsafeBytes { UUID(uuid: $0.load(as: uuid_t.self)).uuidString },
            endpoint: content.server, identity: content.identifier, adiPB: content.adi_pb.base64EncodedString(),
            routeBinding: nil), clientInfo: content.client_info, userAgent: content.user_agent)
        try kept.validated()
        _ = try kept.madeAs()
        return kept
    }
}
