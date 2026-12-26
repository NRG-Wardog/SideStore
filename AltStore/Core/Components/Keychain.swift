//
//  Keychain.swift
//  AltStore
//
//  Created by Riley Testut on 6/4/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

import Foundation
import CryptoKit
import Security
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
private import KeychainAccess
import SideSign

@propertyWrapper
public struct KeychainItem<Value>
{
    public let key: String
    
    public var wrappedValue: Value? {
        get {
            switch Value.self
            {
            case is Data.Type: return LCEmbeddedSharedKeychain.read(self.key, client: Keychain.shared.keychain) as? Value
            case is String.Type: return LCEmbeddedSharedKeychain.readString(self.key, client: Keychain.shared.keychain) as? Value
            default: return nil
            }
        }
        set {
            switch Value.self
            {
            case is Data.Type: LCEmbeddedSharedKeychain.write(self.key, data: newValue as? Data, client: Keychain.shared.keychain)
            case is String.Type: LCEmbeddedSharedKeychain.write(self.key, data: (newValue as? String).map { Data($0.utf8) }, client: Keychain.shared.keychain)
            default: break
            }
        }
    }
    
    public init(key: String)
    {
        self.key = key
    }
}

public class Keychain
{
    public static let shared = Keychain()
    func pendingCertificateCreation() throws -> V3PendingCertificateCreation? {
        try LCEmbeddedSharedKeychain.pendingCertificateCreation()
    }
    func beginPendingCertificateCreation(ownerDSID: String, teamID: String, request: CertificateRequest, type: CertificateType, purpose: V3CertificateCreationPurpose) throws -> V3PendingCertificateCreation {
        try LCEmbeddedSharedKeychain.beginPendingCertificateCreation(ownerDSID: ownerDSID, teamID: teamID, request: request, type: type, purpose: purpose)
    }
    func advancePendingCertificateCreation(_ record: V3PendingCertificateCreation, certificateDER: Data? = nil) throws -> V3PendingCertificateCreation {
        try LCEmbeddedSharedKeychain.advancePendingCertificateCreation(record, certificateDER: certificateDER)
    }
    func clearPreparedCertificateCreation(_ record: V3PendingCertificateCreation) throws {
        try LCEmbeddedSharedKeychain.clearPreparedCertificateCreation(record, client: self.keychain)
    }
    func completePendingCertificateCreation(_ record: V3PendingCertificateCreation, certificateSerial: String, storedCopyIsVerified: (Data, String?) throws -> Bool) throws {
        try LCEmbeddedSharedKeychain.completePendingCertificateCreation(record, certificateSerial: certificateSerial, client: self.keychain, storedCopyIsVerified: storedCopyIsVerified)
    }

    
    fileprivate let keychain = LCEmbeddedSharedKeychain.makeClient()
    
    @KeychainItem(key: "appleIDEmailAddress")
    public var appleIDEmailAddress: String?
    
    @KeychainItem(key: "appleIDPassword")
    public var appleIDPassword: String?
    
    @KeychainItem(key: "appleIDAdsid")
    public var appleIDAdsid: String?
    
    @KeychainItem(key: "appleIDXcodeToken")
    public var appleIDXcodeToken: String?
    
    @KeychainItem(key: "signingCertificate")
    public var signingCertificate: Data?
    
    @KeychainItem(key: "signingCertificatePassword")
    public var signingCertificatePassword: String?
    
    // TODO: mahee96: remove legacy keys in later versions after 0.6.4 coz by now our migrations should be effectively moved all
    // Legacy
    @KeychainItem(key: "signingCertificatePrivateKey")
    public var signingCertificatePrivateKey: Data?
    
    // TODO: mahee96: remove legacy keys in later versions after 0.6.4 coz by now our migrations should be effectively moved all
    // Legacy
    @KeychainItem(key: "signingCertificateSerialNumber")
    public var signingCertificateSerialNumber: String?
    
    @KeychainItem(key: "identifier")
    public var identifier: String?
    
    @KeychainItem(key: "adiPb")
    public var adiPb: String?

    @KeychainItem(key: "deviceUDID")
    public var deviceUDID: String?

    // MARK: - Dynamic Imported Certificates Storage

    public subscript(certificateSerial serial: String) -> Data? {
        get { LCEmbeddedSharedKeychain.read("importedCert_" + serial, client: self.keychain) }
        set {
            LCEmbeddedSharedKeychain.write("importedCert_" + serial, data: newValue, client: self.keychain)
        }
    }
    
    private init()
    {
        LCEmbeddedSharedKeychain.prepare(self.keychain)
        if LCEmbeddedSharedKeychain.isReady(self.keychain) { self.migrateLegacyKeychainItems() }
    }
    
    private func migrateLegacyKeychainItems()
    {
        let signingCertificateKey   = "signingCertificate"
        let privateKeyKey           = "signingCertificatePrivateKey"
        let serialNumberKey         = "signingCertificateSerialNumber"
        
        // 1. Check if signingCertificate contains data and is NOT a PKCS#12 archive
        guard let certData = try? self.keychain.getData(signingCertificateKey), !certData.isPKCS12 else { return }
        
        // 2. Check if we have the private key
        guard let privateKey = try? self.keychain.getData(privateKeyKey) else { return }
        
        // 3. Load the raw certificate and pair with private key
        guard let x509 = ALTX509Certificate(data: certData) else { return }
        let cert = ALTCertificate(x509: x509, privateKey: privateKey)
        
        // 4. Create PKCS12 data structure
        do {
            let p12Data = try cert.unencryptedP12Data()
            // 5. Store the new PKCS12 format in signingCertificate slot
            try LCEmbeddedSharedKeychain.writeSigningCertificate(p12Data: p12Data, password: nil,
                serial: cert.serialNumber, client: self.keychain) { storedData, _ in
                let parsed = try ALTCertificate(p12Data: storedData)
                guard parsed.serialNumber == cert.serialNumber else {
                    throw NSError(domain: "com.SideStore.Keychain", code: 1009)
                }
            }
            
            // 6. Clear legacy keys
            try self.keychain.remove(privateKeyKey)
            try self.keychain.remove(serialNumberKey)
            
            debugLog("[Keychain] Successfully migrated legacy certificate and private key to PKCS12 format and cleared legacy keys.")
        } catch {
            debugLog("[Keychain] Failed to migrate legacy certificate to PKCS12 format: \(error)")
        }
    }
    
    public func clearCertificates()
    {
        // Legacy
        self.signingCertificatePrivateKey = nil
        self.signingCertificateSerialNumber = nil

        self.signingCertificate = nil
        self.signingCertificatePassword = nil
        
        debugLog("[Keychain] Cleared signing certificate & private key from Keychain.")
    }
    
    public func clearSignInInfo(keepAnisetteData: Bool = true)
    {
        debugLog("[Keychain] Clearing sign-in info from Keychain (keepAnisetteData: \(keepAnisetteData))...")
        
        self.appleIDEmailAddress = nil
        self.appleIDPassword = nil
        self.appleIDAdsid = nil
        self.appleIDXcodeToken = nil
        debugLog("[Keychain] Cleared Apple ID credentials & tokens (email, password, adsid, xcodeToken).")

        if !keepAnisetteData {
            self.adiPb = nil
            debugLog("[Keychain] Cleared Anisette ADI data (adiPb).")
        } else {
            debugLog("[Keychain] Preserved Anisette ADI data (adiPb).")
        }
        
        debugLog("[Keychain] Cleared sign-in info from Keychain.")
    }

    public func clearAll()
    {
        debugLog("[Keychain] Clearing all Keychain items related to this instance...")
        AuthManager.shared.v3BeginIdentityTransition()
        defer { AuthManager.shared.v3CompleteIdentityTransition() }
        V3RemoteRequestLeases.invalidateManualAttempts()
        LCEmbeddedSharedKeychain.clearAll(self.keychain)
        debugLog("[Keychain] All Keychain items cleared.")
    }
}

// LC_EMBEDDED_SHARED_KEYCHAIN_V1. Only injected into the combined product.
// Keep credentials in Keychain, never in UserDefaults, app-group files, or XPC.
// Host and LiveProcess already share an App Group, but not necessarily their
// DEFAULT keychain access group. Explicitly select an entitled common Keychain
// group; the App Group container identifier is not a Keychain access group.
// The app and patched LiveProcess serialize migration/sign-out with an app-group
// flock. An already-running older SideStore binary does not participate in
// that lock or write the shared tombstone, so no client-side protocol can
// exclude a credential snapshot it already took before this patch was active.

// LC_ANISETTE_PAIR_PRECONDITION_V1: a stored blob must retain its own valid
// identity. This policy never repairs, deletes, logs, or borrows either value.
struct LCAnisetteStoredPair: Equatable, Sendable {
    let identifier: Data?
    let blob: Data?

    static func read(_ read: (String) throws -> Data?) throws -> Self {
        Self(identifier: try read("identifier"), blob: try read("adiPb"))
    }

    func validated() throws -> (identifier: UUID?, blob: Data?) {
        var parsed: UUID?
        if let identifier, let text = String(data: identifier, encoding: .utf8) {
            parsed = UUID(uuidString: text)
            if parsed == nil, let bytes = Data(base64Encoded: text), bytes.count == 16 {
                var value: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
                _ = withUnsafeMutableBytes(of: &value) { bytes.copyBytes(to: $0) }
                parsed = UUID(uuid: value)
            }
        }
        if blob != nil && parsed == nil { throw LCAnisettePairError.orphanedBlob }
        if identifier != nil && parsed == nil { throw LCAnisettePairError.invalidIdentifier }
        var decoded: Data?
        if let blob {
            guard let text = String(data: blob, encoding: .utf8),
                  let value = Data(base64Encoded: text, options: .ignoreUnknownCharacters), !value.isEmpty else {
                throw LCAnisettePairError.invalidBlob
            }
            decoded = value
        }
        return (parsed, decoded)
    }

    static func validateMigration(source: [String: Data], read: (String) throws -> Data?) throws {
        let selected = try Self.read(read)
        // Neither an orphan in selected storage nor an orphan in the legacy
        // source may acquire an identity from the other namespace.
        _ = try selected.validated()
        let candidate = Self(identifier: source["identifier"], blob: source["adiPb"])
        do { _ = try candidate.validated() }
        catch { throw LCAnisettePairError.migrationPairConflict }
    }
}

struct LCEmbeddedAnisetteSnapshot: Sendable {
    let identifier: UUID
    let adiBlob: Data?
    let stored: LCAnisetteStoredPair
}

// DEBUG TEMPORARY: read-only per-key comparison, never a recovery candidate.
// UUID-only history must not be described as a complete matching legacy pair.
struct LCAnisetteLegacyComparison: Equatable, Sendable {
    enum Status: String, Sendable { case missing, equal, different, ambiguous, unavailable }
    let identifier: Status
    let blob: Status
    static let unavailable = Self(identifier: .unavailable, blob: .unavailable)

    static func compare(selected: LCAnisetteStoredPair, selectedGroup: String,
                        items: [LCLegacyKeychainItem]) -> Self {
        // Bound diagnostic decoding and hashing independently from normal use.
        guard items.count <= 64, (selected.identifier?.count ?? 0) <= 128,
              (selected.blob?.count ?? 0) <= 1_398_104 else { return .unavailable }
        var remaining = 4_194_304 - (selected.identifier?.count ?? 0) - (selected.blob?.count ?? 0)
        for item in items where ["identifier", "adiPb"].contains(item.key) {
            let limit = item.key == "identifier" ? 128 : 1_398_104
            guard item.data.count <= limit, item.data.count <= remaining else { return .unavailable }
            remaining -= item.data.count
        }
        guard let current = try? selected.validated(),
              let currentID = current.identifier, let currentBlob = current.blob else { return .unavailable }
        let legacy = items.filter { $0.group != selectedGroup && ["identifier", "adiPb"].contains($0.key) }
        let groups = Set(legacy.map(\.group))
        let ids = legacy.filter { $0.key == "identifier" }
        let blobs = legacy.filter { $0.key == "adiPb" }
        let parsedIDs = ids.compactMap { item -> UUID? in
            (try? LCAnisetteStoredPair(identifier: item.data, blob: nil).validated())?.identifier
        }
        let parsedBlobs = blobs.compactMap { item -> Data? in
            (try? LCAnisetteStoredPair(identifier: selected.identifier, blob: item.data).validated())?.blob
        }
        func status<T: Hashable>(_ values: [T], items: [LCLegacyKeychainItem], current: T) -> Status {
            if items.isEmpty { return .missing }
            guard values.count == items.count else { return .unavailable }
            guard Set(values).count == 1, Set(items.map(\.group)) == groups else { return .ambiguous }
            return values[0] == current ? .equal : .different
        }
        return Self(identifier: status(parsedIDs, items: ids, current: currentID),
                    blob: status(parsedBlobs, items: blobs, current: currentBlob))
    }
}

// LC_ANISETTE_VERIFIED_LEGACY_RECOVERY_V1: an alternative identifier is only
// a probe candidate. It never becomes a normal pair before isolated native OTP
// validation succeeds and the exact stored/source snapshots still match.
struct LCAnisetteRecoveryCandidate: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    fileprivate let selected: LCAnisetteStoredPair
    fileprivate let selectedGroup: String
    fileprivate let sources: [String: LCAnisetteStoredPair]
    fileprivate let identifier: UUID
    fileprivate let blob: Data
    var description: String { "Anisette recovery candidate" }
    var debugDescription: String { description }

    // The caller owns an isolated native-only OTP probe. A thrown error or
    // cancellation cannot produce the commit proof; no Boolean bypass exists.
    func validateNativeOTP<T>(_ probe: (UUID, Data) async throws ->
        (result: T, oneTimePassword: String, machineID: String)) async throws
        -> (proof: LCAnisetteRecoveryProof, result: T) {
        try Task.checkCancellation()
        let response = try await probe(identifier, blob)
        try Task.checkCancellation()
        try LCAnisetteRecoveryPolicy.validateNativeOTP(oneTimePassword: response.oneTimePassword,
            machineID: response.machineID)
        return (LCAnisetteRecoveryProof(candidate: self), response.result)
    }
}

struct LCAnisetteRecoveryProof: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    fileprivate let candidate: LCAnisetteRecoveryCandidate
    fileprivate init(candidate: LCAnisetteRecoveryCandidate) { self.candidate = candidate }
    var description: String { "Validated Anisette recovery proof" }
    var debugDescription: String { description }
}

enum LCAnisetteRecoveryError: Error, Equatable {
    case invalidLegacyPair, ambiguousLegacyIdentity, legacyBlobMismatch, invalidNativeProof
    case automaticRecoveryDisabled
}

enum LCAnisetteRecoveryPolicy {
    // Controlled experiments only. Normal sign-in must preserve the selected
    // identity and native context while checked staging evidence is collected.
    static let automaticRecoveryEnabled = false
    static func validateNativeOTP(oneTimePassword: String, machineID: String) throws {
        for text in [oneTimePassword, machineID] {
            guard let decoded = Data(base64Encoded: text), !decoded.isEmpty,
                  decoded.base64EncodedString() == text else { throw LCAnisetteRecoveryError.invalidNativeProof }
        }
    }
    // Pure admission: all legacy groups must agree on one canonical UUID.
    // UUID-only sources remain untrusted until native OTP validates the exact
    // existing blob against that UUID. Never use account keys to guess a pair.
    static func candidate(selected: LCAnisetteStoredPair, selectedGroup: String,
                          items: [LCLegacyKeychainItem]) throws -> LCAnisetteRecoveryCandidate? {
        let current = try selected.validated()
        guard let currentID = current.identifier, let blob = current.blob else { return nil }
        var raw: [String: [String: Data]] = [:]
        for item in items where item.group != selectedGroup && ["identifier", "adiPb"].contains(item.key) {
            if let prior = raw[item.group]?[item.key], prior != item.data { throw LCAnisetteRecoveryError.ambiguousLegacyIdentity }
            raw[item.group, default: [:]][item.key] = item.data
        }
        var identifier: UUID?
        var sources: [String: LCAnisetteStoredPair] = [:]
        for (group, values) in raw {
            let stored = LCAnisetteStoredPair(identifier: values["identifier"], blob: values["adiPb"])
            guard let decoded = try? stored.validated(), let candidateID = decoded.identifier else {
                throw LCAnisetteRecoveryError.invalidLegacyPair
            }
            guard decoded.blob == nil || decoded.blob == blob else { throw LCAnisetteRecoveryError.legacyBlobMismatch }
            if let prior = identifier, prior != candidateID { throw LCAnisetteRecoveryError.ambiguousLegacyIdentity }
            identifier = candidateID
            sources[group] = stored
        }
        guard let identifier, identifier != currentID else { return nil }
        return LCAnisetteRecoveryCandidate(selected: selected, selectedGroup: selectedGroup, sources: sources,
            identifier: identifier, blob: blob)
    }
}

// LC_SHARED_MIGRATION_POLICY_BEGIN
struct LCLegacyKeychainItem {
    let group: String
    let key: String
    let data: Data
}

enum LCSharedKeychainMigration {
    static let marker = "LCSharedKeychainReadyV1"
    static let ready = Data("1".utf8)
    static let signedOut = Data("signed-out-v1".utf8)
    static let pending = Data("pending-v1".utf8)
    static let authKeys = ["appleIDEmailAddress", "appleIDPassword", "appleIDAdsid", "appleIDXcodeToken"]
    static let knownKeys = Set(authKeys + ["signingCertificate", "signingCertificatePassword",
        "signingCertificatePrivateKey", "signingCertificateSerialNumber", "identifier", "adiPb"])

    static func supported(_ key: String) -> Bool {
        knownKeys.contains(key) || (key.hasPrefix("importedCert_") && key.count <= 256)
    }

    static func supportsLegacyCertificateFallback(_ key: String) -> Bool {
        ["signingCertificatePrivateKey", "signingCertificateSerialNumber"].contains(key) ||
            (key.hasPrefix("importedCert_") && key.count <= 256)
    }

    static func complete(_ values: [String: Data]) -> Bool {
        func present(_ key: String) -> Bool {
            guard let data = values[key], let value = String(data: data, encoding: .utf8) else { return false }
            return !value.isEmpty
        }
        return (present("appleIDEmailAddress") && present("appleIDPassword")) ||
            (present("appleIDAdsid") && present("appleIDXcodeToken"))
    }

    static func readAuthenticationValues(read: (String) throws -> Data?) throws -> [String: Data] {
        var values: [String: Data] = [:]
        for key in authKeys {
            if let value = try read(key) { values[key] = value }
        }
        return values
    }

    /// Returns true only after a verified migration, or an existing committed
    /// namespace. No mixing credentials from different legacy access groups.
    static func prepare(group: String, items: () throws -> [LCLegacyKeychainItem],
                        read: (String) throws -> Data?, write: (String, Data) throws -> Void,
                        afterSnapshot: () throws -> Void = {}) throws -> Bool {
        let initialMarker = try read(marker)
        if initialMarker == ready {
            let current = try readAuthenticationValues(read: read)
            guard complete(current) else {
                // A ready marker is meaningful only when a complete auth route
                // is present in this namespace. Repair old partial markers by
                // failing closed, never by treating one credential item as ready.
                try write(marker, signedOut)
                guard try read(marker) == signedOut else {
                    throw NSError(domain: "com.SideStore.Keychain", code: 1009)
                }
                return false
            }
            return true
        }
        if initialMarker == signedOut { return false }
        if initialMarker == pending { throw NSError(domain: "com.SideStore.Keychain", code: 1010) }
        guard initialMarker == nil else {
            throw NSError(domain: "com.SideStore.Keychain", code: 1009)
        }
        // Existing selected-namespace values are an uncommitted recovery
        // candidate, never a destination to fill from a different namespace.
        // Apple identity verification and a compare-and-commit are required.
        if !(try readAuthenticationValues(read: read)).isEmpty { return false }
        var candidates: [String: [String: Data]] = [:]
        for item in try items() where item.group != group && supported(item.key) {
            if let previous = candidates[item.group]?[item.key], previous != item.data {
                throw NSError(domain: "LiveContainerRefresh.Configuration", code: 1008)
            }
            candidates[item.group, default: [:]][item.key] = item.data
        }
        let completeSets = candidates.values.filter { complete($0) }
        guard let source = completeSets.first else { return false }
        guard completeSets.allSatisfy({ $0 == source }) else {
            throw NSError(domain: "LiveContainerRefresh.Configuration", code: 1008)
        }
        // The hook makes snapshot/sign-out ordering testable. In production,
        // the shared file lock below serializes cooperating processes.
        try afterSnapshot()
        let currentMarker = try read(marker)
        if currentMarker == signedOut { return false }
        if currentMarker == ready {
            let current = try readAuthenticationValues(read: read)
            if complete(current) { return true }
            try write(marker, signedOut)
            guard try read(marker) == signedOut else {
                throw NSError(domain: "com.SideStore.Keychain", code: 1009)
            }
            return false
        }
        guard currentMarker == nil else { return false }
        let refreshedItems = try items().filter { $0.group != group && supported($0.key) }
        var refreshed: [String: [String: Data]] = [:]
        for item in refreshedItems {
            if let previous = refreshed[item.group]?[item.key], previous != item.data {
                throw NSError(domain: "LiveContainerRefresh.Configuration", code: 1008)
            }
            refreshed[item.group, default: [:]][item.key] = item.data
        }
        guard refreshed.values.contains(where: { $0 == source }) else { return false }
        try LCAnisetteStoredPair.validateMigration(source: source, read: read)
        // Check ALL conflicts before writing anything. Partial migrations can
        // retry, but may not overwrite credentials from a different sign-in.
        for key in source.keys.sorted() {
            if let existing = try read(key), existing != source[key] {
                throw NSError(domain: "LiveContainerRefresh.Configuration", code: 1008)
            }
        }
        for key in source.keys.sorted() {
            let value = source[key]!
            if try read(key) == nil { try write(key, value) }
            guard try read(key) == value else {
                throw NSError(domain: "com.SideStore.Keychain", code: 1009)
            }
        }
        // Readers ignore an incomplete migration until this commit marker.
        try write(marker, ready)
        guard try read(marker) == ready else {
            throw NSError(domain: "com.SideStore.Keychain", code: 1009)
        }
        let committed = try readAuthenticationValues(read: read)
        guard complete(committed) else {
            try write(marker, signedOut)
            guard try read(marker) == signedOut else {
                throw NSError(domain: "com.SideStore.Keychain", code: 1010)
            }
            throw NSError(domain: "com.SideStore.Keychain", code: 1009)
        }
        return true
    }
}
// LC_SHARED_MIGRATION_POLICY_END

/// `AltStore/AppDelegate.swift` and this Keychain file compile in the pinned
/// SideStore target (its synchronized source groups include both AltStore and
/// SideStore). Reuse the handoff's single process-shared flock implementation.
private enum LCSharedKeychainFileLock {
    static func withLock<T>(appGroup: String?, containerRoot: URL? = nil,
                            _ operation: () throws -> T) throws -> T {
        #if canImport(Darwin)
        if let containerRoot {
            return try V3AppGroupProcessLock.withLock(containerRoot: containerRoot, operation)
        }
        // The credential migration must take the same process-shared lock as the
        // secret handoff, so it resolves the same runtime group rather than the
        // packaged name or this process's own bundle declaration.
        guard let selected = appGroup.flatMap({ $0.isEmpty ? nil : $0 }) ??
                V3SharedAppGroup.environmentGroup(),
              let shared = V3SharedAppGroup.runtimeIdentity(selectedGroup: selected) else {
            throw NSError(domain: "com.SideStore.Keychain", code: -34018)
        }
        return try V3AppGroupProcessLock.withLock(containerRoot: shared.containerRoot, operation)
        #elseif canImport(Glibc)
        guard let containerRoot else { throw NSError(domain: "com.SideStore.Keychain", code: -34018) }
        return try V3AppGroupProcessLock.withLock(containerRoot: containerRoot, operation)
        #else
        throw NSError(domain: "com.SideStore.Keychain", code: -34018)
        #endif
    }
}

struct LCEmbeddedAuthenticationSnapshot: Equatable {
    let appleIDEmailAddress: String?
    let appleIDPassword: String?
    let appleIDAdsid: String?
    let appleIDXcodeToken: String?

    var isAuthenticated: Bool {
        hasPasswordCredentials || (appleIDEmailAddress != nil && hasTokenCredentials)
    }
    var hasPasswordCredentials: Bool { appleIDEmailAddress != nil && appleIDPassword != nil }
    var hasTokenCredentials: Bool { appleIDAdsid != nil && appleIDXcodeToken != nil }
}

/// A route that may be sent to Apple for verification. Its presence is not an
/// authenticated identity or authorization to enter the developer portal.
struct LCEmbeddedAuthenticationCandidate: Equatable {
    let credentials: LCEmbeddedAuthenticationSnapshot
    let marker: Data?
    let values: [String: Data]

    func matchesVerifiedIdentity(appleID: String, dsid: String) -> Bool {
        guard !appleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !dsid.isEmpty else { return false }
        if let original = credentials.appleIDEmailAddress,
           original.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() !=
                appleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() { return false }
        if let original = credentials.appleIDAdsid, original != dsid { return false }
        return true
    }
}

struct LCEmbeddedSigningCertificateSnapshot {
    let p12Data: Data
    let password: String?
}

fileprivate enum LCEmbeddedSharedKeychain {
    private static let pendingCertificateKey = "pending-create-v1"
    private static func pendingClient() throws -> V3PendingCertificateKeychainClient {
        guard let group = installedGroup, !group.isEmpty, !service.isEmpty else { throw V3PendingCertificateCreationError.storageUnverified }
        return V3PendingCertificateKeychainClient(service: service + ".pending-certificate", accessGroup: group)
    }
    private static func pendingNamespace() throws -> String {
        let client = try pendingClient()
        return client.service + ":" + client.accessGroup
    }
    static func pendingCertificateCreation() throws -> V3PendingCertificateCreation? {
        try withSharedTransaction {
            let client = try pendingClient()
            let record = try V3PendingCertificateRecordIO.read { try client.getData(pendingCertificateKey) }
            if let record, record.namespace != (try pendingNamespace()) { throw V3PendingCertificateCreationError.storageUnverified }
            return record
        }
    }
    static func beginPendingCertificateCreation(ownerDSID: String, teamID: String, request: CertificateRequest, type: CertificateType, purpose: V3CertificateCreationPurpose) throws -> V3PendingCertificateCreation {
        try withSharedTransaction {
            let client = try pendingClient()
            let record = V3PendingCertificateCreation(version: 1, requestID: UUID().uuidString,
                ownerDSID: ownerDSID, teamID: teamID, namespace: try pendingNamespace(),
                machineIdentifier: UUID().uuidString, machineName: request.machineName, certificateType: type.rawValue,
                purpose: purpose, csr: request.csrData, privateKey: request.privateKey, phase: .prepared, certificateDER: nil)
            try V3PendingCertificateRecordIO.write(record, replacing: nil, load: { try client.getData(pendingCertificateKey) }, save: { try client.set($0, key: pendingCertificateKey) })
            return record
        }
    }
    static func advancePendingCertificateCreation(_ record: V3PendingCertificateCreation, certificateDER: Data?) throws -> V3PendingCertificateCreation {
        try withSharedTransaction {
            let client = try pendingClient()
            guard record.namespace == (try pendingNamespace()) else { throw V3PendingCertificateCreationError.storageUnverified }
            if let der = certificateDER, !V3PendingCertificateKeyProof.matches(certificateDER: der, privateKeyPEM: record.privateKey) { throw V3PendingCertificateCreationError.invalidProof }
            var next = record; next.phase = certificateDER == nil ? .dispatchMayHaveOccurred : .created; next.certificateDER = certificateDER
            try V3PendingCertificateRecordIO.write(next, replacing: record, load: { try client.getData(pendingCertificateKey) }, save: { try client.set($0, key: pendingCertificateKey) })
            return next
        }
    }
    static func clearPreparedCertificateCreation(_ record: V3PendingCertificateCreation, client regular: KeychainAccess.Keychain) throws {
        try withSharedTransaction {
            let client = try pendingClient()
            guard record.namespace == (try pendingNamespace()),
                  try regular.getData(LCSharedKeychainMigration.marker) == LCSharedKeychainMigration.ready,
                  try regular.getData("appleIDAdsid") == Data(record.ownerDSID.utf8),
                  try regular.getData(authenticationJournal) == nil else { throw V3PendingCertificateCreationError.ownerChanged }
            try V3PendingCertificateRecordIO.clearPrepared(record, load: { try client.getData(pendingCertificateKey) }, remove: { try client.remove(pendingCertificateKey) })
        }
    }
    static func completePendingCertificateCreation(_ record: V3PendingCertificateCreation, certificateSerial: String, client regular: KeychainAccess.Keychain, storedCopyIsVerified: (Data, String?) throws -> Bool) throws {
        try withSharedTransaction {
            let client = try pendingClient()
            guard record.namespace == (try pendingNamespace()), !certificateSerial.isEmpty,
                  try regular.getData(LCSharedKeychainMigration.marker) == LCSharedKeychainMigration.ready,
                  try regular.getData("appleIDAdsid") == Data(record.ownerDSID.utf8),
                  try regular.getData(authenticationJournal) == nil else { throw V3PendingCertificateCreationError.ownerChanged }
            try V3PendingCertificateRecordIO.clear(record, storedCopyIsVerified: {
                let data: Data
                let password: String?
                if record.purpose == .provisioning {
                    guard try regular.getData(certificateMarker) == LCSharedKeychainMigration.ready,
                          try regular.getData(certificateJournal) == nil,
                          let saved = try regular.getData("signingCertificate") else { return false }
                    data = saved
                    let bytes = try regular.getData("signingCertificatePassword")
                    password = bytes.flatMap { String(data: $0, encoding: .utf8) }
                    guard bytes == nil || password != nil else { return false }
                } else {
                    guard let saved = try regular.getData("importedCert_" + certificateSerial) else { return false }
                    data = saved; password = certificateSerial
                }
                return try storedCopyIsVerified(data, password)
            }, load: { try client.getData(pendingCertificateKey) }, remove: { try client.remove(pendingCertificateKey) })
        }
    }
    private static let certificateMarker = "LCSharedCertificateCommitV1"
    private static let certificatePending = Data("pending-v1".utf8)
    private static let authenticationJournal = "LCSharedAuthenticationTransactionV1"
    private static let certificateJournal = "LCSharedCertificateTransactionV1"
    private static let anisetteRecoveryJournal = "LCAnisetteIdentityRecoveryV1"

    private static var installedGroup: String?
    private static var installedAppGroup: String?
    private static var service = ""
    // Injectable only for deterministic ordering tests. Production always uses
    // the shared-container flock above; NSLock protects diagnostics only.
    static var transactionOverride: (((() throws -> Void) throws -> Void))?

    private static func withSharedTransaction<T>(_ operation: () throws -> T) throws -> T {
        if let transactionOverride {
            var result: Result<T, Error>?
            try transactionOverride { result = Result { try operation() } }
            return try result!.get()
        }
        return try LCSharedKeychainFileLock.withLock(appGroup: installedAppGroup) { try operation() }
    }

    static func makeClient() -> KeychainAccess.Keychain {
        installedGroup = nil
        installedAppGroup = nil
        service = Bundle.Info.appbundleIdentifier
        // The migration lock must be the same process-shared lock the secret
        // handoff takes, so it resolves the one runtime group. This bundle's own
        // packaged declaration is only a fallback for a launch that published
        // nothing, and it is not proof that the process is entitled to it.
        let appGroup = V3SharedAppGroup.runtimeIdentity()?.identifier
        // Prefer the shared group, which a signer that also grants it to the
        // extension makes available to both processes. If a re-signer grants it
        // to the root bundle only, the extension falls back to its own default
        // group: it runs the embedded SideStore and no other process reads this
        // namespace, so it is the credential owner rather than a leak.
        let keychainGroup = (try? V3SecretHandoff.sharedKeychainAccessGroup())
            ?? (try? V3SecretHandoff.processDefaultKeychainAccessGroup())
        // The normal identity hooks must already have run.
        if service == "com.kdt.livecontainer", let appGroup, !appGroup.isEmpty,
           let keychainGroup, !keychainGroup.isEmpty {
            installedGroup = keychainGroup
            installedAppGroup = appGroup
            let scope = keychainGroup == V3SecretHandoff.sharedKeychainGroupName ? "shared" : "process"
            debugLog("[LC_KEYCHAIN] GROUP_SELECTED service=\(service) scope=\(scope)")
            return KeychainAccess.Keychain(service: service, accessGroup: keychainGroup)
                .accessibility(.afterFirstUnlock).synchronizable(true)
        }
        note("configuration", status: -34018)
        // A client is required by existing upstream certificate APIs; auth
        // reads/writes below fail closed until configuration is available.
        return KeychainAccess.Keychain(service: service)
            .accessibility(.afterFirstUnlock).synchronizable(true)
    }

    static func prepare(_ client: KeychainAccess.Keychain) {
        guard let group = installedGroup else { return }
        do {
            let ready = try withSharedTransaction { try prepareLocked(group: group, client: client) }
            note("migration", status: ready ? 0 : -25300)
            debugLog("[LC_KEYCHAIN] MIGRATION_READY value=\(ready) pid=\(ProcessInfo.processInfo.processIdentifier)")
        } catch { note("migration", status: (error as NSError).code) }
    }

    private static func prepareLocked(group: String, client: KeychainAccess.Keychain) throws -> Bool {
        try requireAnisetteJournalAdmission(client)
        guard try client.getData(authenticationJournal) == nil else { throw NSError(domain: "com.SideStore.Keychain", code: 1010) }
        return try LCSharedKeychainMigration.prepare(group: group,
            items: { try legacyItems(service: service) },
            read: { try client.getData($0) }, write: { try client.set($1, key: $0) })
    }

    private static func legacyItems(service: String, key: String? = nil) throws -> [LCLegacyKeychainItem] {
        // Exact SideStore service only; securityd limits results to groups this
        // process is already entitled to. Never scan other apps' services.
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecMatchLimit as String: kSecMatchLimitAll, kSecReturnAttributes as String: true,
            kSecReturnData as String: true, kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail]
        if let key { query[kSecAttrAccount as String] = key }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        guard let rows = result as? [[String: Any]] else {
            throw NSError(domain: "com.SideStore.Keychain", code: 1009)
        }
        return try rows.compactMap { row in
            guard let group = row[kSecAttrAccessGroup as String] as? String,
                  let storedKey = row[kSecAttrAccount as String] as? String,
                  let data = row[kSecValueData as String] as? Data else {
                if key != nil { throw LCAnisetteRecoveryError.invalidLegacyPair }
                return nil
            }
            if let key, storedKey != key { throw LCAnisetteRecoveryError.invalidLegacyPair }
            return LCLegacyKeychainItem(group: group, key: storedKey, data: data)
        }
    }

    static func isReady(_ client: KeychainAccess.Keychain) -> Bool {
        guard installedGroup != nil else { return false }
        do {
            // This marker also gates the legacy certificate-format migration;
            // keep that lifecycle independent of the auth snapshot's content.
            return try withSharedTransaction {
                try requireAnisetteJournalAdmission(client)
                return try client.getData(LCSharedKeychainMigration.marker) == LCSharedKeychainMigration.ready &&
                    client.getData(authenticationJournal) == nil
            }
        }
        catch { note("migration", status: (error as NSError).code); return false }
    }

    static func readAuthenticationSnapshot(_ client: KeychainAccess.Keychain) throws -> LCEmbeddedAuthenticationSnapshot? {
        guard installedGroup != nil else {
            let error = NSError(domain: "com.SideStore.Keychain", code: -34018)
            recordAuthenticationSnapshotIssue(error.code)
            throw error
        }
        do {
            let snapshot = try withSharedTransaction { () throws -> LCEmbeddedAuthenticationSnapshot? in
                guard let values = try authenticationValuesLocked(client) else { return nil }
                func string(_ key: String) -> String? {
                    guard let data = values[key], let value = String(data: data, encoding: .utf8), !value.isEmpty else { return nil }
                    return value
                }
                return LCEmbeddedAuthenticationSnapshot(
                    appleIDEmailAddress: string("appleIDEmailAddress"),
                    appleIDPassword: string("appleIDPassword"),
                    appleIDAdsid: string("appleIDAdsid"),
                    appleIDXcodeToken: string("appleIDXcodeToken"))
            }
            recordAuthenticationSnapshotIssue(snapshot == nil ? -25300 : 0)
            return snapshot
        } catch {
            recordAuthenticationSnapshotIssue((error as NSError).code)
            throw error
        }
    }

    static func readAuthenticationCandidate(_ client: KeychainAccess.Keychain) throws -> LCEmbeddedAuthenticationCandidate? {
        guard let group = installedGroup else { throw NSError(domain: "com.SideStore.Keychain", code: -34018) }
        return try withSharedTransaction {
            // This may migrate an empty destination, but never adopts existing
            // markerless values or promotes an explicit sign-out tombstone.
            _ = try authenticationValuesLocked(client)
            let marker = try client.getData(LCSharedKeychainMigration.marker)
            if marker == LCSharedKeychainMigration.signedOut { return nil }
            guard marker == nil || marker == LCSharedKeychainMigration.ready else {
                throw NSError(domain: "com.SideStore.Keychain", code: 1009)
            }
            let values = try LCSharedKeychainMigration.readAuthenticationValues { try client.getData($0) }
            guard LCSharedKeychainMigration.complete(values) else { return nil }
            if marker == nil {
                try verifyRecoveryConflicts(group: group, values: values)
            }
            func string(_ key: String) -> String? {
                guard let data = values[key], let value = String(data: data, encoding: .utf8), !value.isEmpty else { return nil }
                return value
            }
            return LCEmbeddedAuthenticationCandidate(credentials: LCEmbeddedAuthenticationSnapshot(
                appleIDEmailAddress: string("appleIDEmailAddress"), appleIDPassword: string("appleIDPassword"),
                appleIDAdsid: string("appleIDAdsid"), appleIDXcodeToken: string("appleIDXcodeToken")),
                marker: marker, values: values)
        }
    }

    private static func verifyRecoveryConflicts(group: String, values: [String: Data]) throws {
        // Conservatively reject any conflicting auth value in another entitled
        // namespace. Never borrow an email/password from it to complete a route.
        for item in try legacyItems(service: service) where item.group != group &&
                LCSharedKeychainMigration.authKeys.contains(item.key) {
            guard values[item.key] == item.data else {
                throw NSError(domain: "LiveContainerRefresh.Configuration", code: 1008)
            }
        }
    }

    /// Reads the marker and all four auth values under one process-shared lock.
    /// Callers that make a decision from a credential pair must use the returned
    /// snapshot instead of combining separate KeychainItem getter results.
    private static func authenticationValuesLocked(_ client: KeychainAccess.Keychain) throws -> [String: Data]? {
        guard installedGroup != nil else { throw NSError(domain: "com.SideStore.Keychain", code: -34018) }
        try requireAnisetteJournalAdmission(client)
        var marker = try client.getData(LCSharedKeychainMigration.marker)
        if marker == LCSharedKeychainMigration.signedOut { return nil }
        guard try client.getData(authenticationJournal) == nil else { throw NSError(domain: "com.SideStore.Keychain", code: 1010) }
        if marker == LCSharedKeychainMigration.pending { throw NSError(domain: "com.SideStore.Keychain", code: 1010) }
        if marker != LCSharedKeychainMigration.ready {
            guard let group = installedGroup else { return nil }
            _ = try prepareLocked(group: group, client: client)
            marker = try client.getData(LCSharedKeychainMigration.marker)
        }
        guard marker == nil || marker == LCSharedKeychainMigration.signedOut ||
              marker == LCSharedKeychainMigration.ready else {
            // An unknown marker is neither a committed credential route nor a
            // confirmed empty/signed-out namespace. Preserve it as unknown.
            throw NSError(domain: "com.SideStore.Keychain", code: 1009)
        }
        guard marker == LCSharedKeychainMigration.ready else { return nil }
        let values = try LCSharedKeychainMigration.readAuthenticationValues { try client.getData($0) }
        guard LCSharedKeychainMigration.complete(values) else {
            try client.set(LCSharedKeychainMigration.signedOut, key: LCSharedKeychainMigration.marker)
            guard try client.getData(LCSharedKeychainMigration.marker) == LCSharedKeychainMigration.signedOut else {
                throw NSError(domain: "com.SideStore.Keychain", code: 1009)
            }
            return nil
        }
        // A pre-patch process may not honor the flock. Recheck its epoch marker
        // after reading the values so a sign-out/change during the read fails closed.
        guard try client.getData(LCSharedKeychainMigration.marker) == LCSharedKeychainMigration.ready else {
            return nil
        }
        return values
    }

    // The resolver and both providers consume this one locked epoch, never
    // separate getters around an await. Only a genuinely absent pair may get
    // its first identity; malformed or orphaned stored bytes fail unchanged.
    static func resolveAnisetteSnapshot(_ client: KeychainAccess.Keychain) throws -> LCEmbeddedAnisetteSnapshot {
        guard installedGroup != nil else { throw NSError(domain: "com.SideStore.Keychain", code: -34018) }
        return try withSharedTransaction {
            try reconcileAnisetteRecoveryLocked(client)
            let stored = try LCAnisetteStoredPair.read { try client.getData($0) }
            let valid = try stored.validated()
            if let identifier = valid.identifier {
                return LCEmbeddedAnisetteSnapshot(identifier: identifier, adiBlob: valid.blob, stored: stored)
            }
            let identifier = UUID()
            let data = Data(identifier.uuidString.utf8)
            try writeOne("identifier", data: data, client: client)
            return LCEmbeddedAnisetteSnapshot(identifier: identifier, adiBlob: nil,
                stored: LCAnisetteStoredPair(identifier: data, blob: nil))
        }
    }

    static func commitAnisetteBlob(_ blob: Data, snapshot: LCEmbeddedAnisetteSnapshot,
                                  client: KeychainAccess.Keychain) throws {
        guard installedGroup != nil else { throw NSError(domain: "com.SideStore.Keychain", code: -34018) }
        guard !blob.isEmpty else { throw LCAnisettePairError.invalidBlob }
        try withSharedTransaction {
            guard try client.getData(anisetteRecoveryJournal) == nil else { throw LCAnisettePairError.stateChanged }
            let current = try LCAnisetteStoredPair.read { try client.getData($0) }
            guard current == snapshot.stored else { throw LCAnisettePairError.stateChanged }
            if let existing = snapshot.adiBlob {
                // SideSign's remote cache may return its earlier newAdiBlob
                // even when this request supplied an existing blob. Never
                // replace valid stored bytes with that stale cached result.
                guard blob == existing else { throw LCAnisettePairError.stateChanged }
                return
            }
            try writeOne("adiPb", data: Data(blob.base64EncodedString().utf8), client: client)
        }
    }

    private static func legacyAnisetteItems() throws -> [LCLegacyKeychainItem] {
        // Each Security query is scoped to one pair key and this exact service;
        // securityd limits results to the process's already entitled groups.
        try ["identifier", "adiPb"].flatMap { key in
            try legacyItems(service: service, key: key).filter { $0.key == key }
        }
    }

    static func validateAnisetteSnapshot(_ snapshot: LCEmbeddedAnisetteSnapshot,
                                         client: KeychainAccess.Keychain) throws {
        guard installedGroup != nil else { throw LCAnisettePairError.stateChanged }
        try withSharedTransaction {
            try Task.checkCancellation()
            guard try client.getData(anisetteRecoveryJournal) == nil,
                  try LCAnisetteStoredPair.read({ try client.getData($0) }) == snapshot.stored else {
                throw LCAnisettePairError.stateChanged
            }
        }
    }

    // DEBUG TEMPORARY: same scoped legacy pair-key reads, no fallback or writes.
    static func observeLegacyAnisetteComparison(for snapshot: LCEmbeddedAnisetteSnapshot,
                                                client: KeychainAccess.Keychain) throws -> LCAnisetteLegacyComparison {
        guard let group = installedGroup else { return .unavailable }
        return try withSharedTransaction {
            try Task.checkCancellation()
            guard try client.getData(anisetteRecoveryJournal) == nil,
                  try LCAnisetteStoredPair.read({ try client.getData($0) }) == snapshot.stored else { return .unavailable }
            let items = try legacyAnisetteItems()
            try Task.checkCancellation()
            guard try client.getData(anisetteRecoveryJournal) == nil,
                  try LCAnisetteStoredPair.read({ try client.getData($0) }) == snapshot.stored else { return .unavailable }
            return LCAnisetteLegacyComparison.compare(selected: snapshot.stored, selectedGroup: group, items: items)
        }
    }

    static func anisetteRecoveryCandidate(for snapshot: LCEmbeddedAnisetteSnapshot,
                                          client: KeychainAccess.Keychain) throws -> LCAnisetteRecoveryCandidate? {
        guard let group = installedGroup else { throw NSError(domain: "com.SideStore.Keychain", code: -34018) }
        return try withSharedTransaction {
            // Candidate discovery is strictly read-only, including when a prior
            // recovery needs reconciliation by the normal snapshot reader.
            guard try client.getData(anisetteRecoveryJournal) == nil else { throw LCAnisettePairError.stateChanged }
            let selected = try LCAnisetteStoredPair.read { try client.getData($0) }
            guard selected == snapshot.stored else { throw LCAnisettePairError.stateChanged }
            guard try selected.validated().blob != nil else { return nil }
            return try LCAnisetteRecoveryPolicy.candidate(selected: selected, selectedGroup: group,
                items: legacyAnisetteItems())
        }
    }

    static func commitAnisetteRecovery(_ proof: LCAnisetteRecoveryProof,
                                       client: KeychainAccess.Keychain) throws -> LCEmbeddedAnisetteSnapshot {
        guard LCAnisetteRecoveryPolicy.automaticRecoveryEnabled else {
            throw LCAnisetteRecoveryError.automaticRecoveryDisabled
        }
        guard let group = installedGroup else { throw NSError(domain: "com.SideStore.Keychain", code: -34018) }
        return try withSharedTransaction {
            try Task.checkCancellation()
            let candidate = proof.candidate
            guard candidate.selectedGroup == group,
                  try client.getData(anisetteRecoveryJournal) == nil,
                  let originalID = candidate.selected.identifier,
                  let rawBlob = candidate.selected.blob else { throw LCAnisettePairError.stateChanged }
            let expectedID = Data(candidate.identifier.uuidString.utf8)
            let expectedPair = LCAnisetteStoredPair(identifier: expectedID, blob: rawBlob)
            func verifyReceipt() throws {
                let selected = try LCAnisetteStoredPair.read { try client.getData($0) }
                guard selected == candidate.selected,
                      let fresh = try? LCAnisetteRecoveryPolicy.candidate(selected: selected, selectedGroup: group,
                          items: legacyAnisetteItems()),
                      fresh.identifier == candidate.identifier, fresh.sources == candidate.sources,
                      fresh.blob == candidate.blob else { throw LCAnisettePairError.stateChanged }
            }
            try verifyReceipt()
            // Reuse the existing Keychain journal machinery. Both blob entries
            // are byte-identical; only the identifier is ever written below.
            do {
                try saveTransactionJournal(anisetteRecoveryJournal, keys: ["identifier", "adiPb"],
                    original: ["identifier": originalID, "adiPb": rawBlob],
                    expected: ["identifier": expectedID, "adiPb": rawBlob], originalMarker: nil,
                    expectedMarker: Data("native-otp-validated-v1".utf8), client: client)
            } catch {
                let journalError = error
                do {
                    guard try LCAnisetteStoredPair.read({ try client.getData($0) }) == candidate.selected else {
                        throw LCAnisettePairError.stateChanged
                    }
                    try reconcileAnisetteRecoveryLocked(client)
                } catch { throw LCAnisettePairError.stateChanged }
                throw journalError
            }
            do {
                try Task.checkCancellation()
                try verifyReceipt()
                try client.set(expectedID, key: "identifier")
                guard try LCAnisetteStoredPair.read({ try client.getData($0) }) == expectedPair else {
                    throw LCAnisettePairError.stateChanged
                }
                try Task.checkCancellation()
                try clearTransactionJournal(anisetteRecoveryJournal, client: client)
                return LCEmbeddedAnisetteSnapshot(identifier: candidate.identifier, adiBlob: candidate.blob,
                    stored: expectedPair)
            } catch {
                let writeError = error
                do {
                    // Never overwrite an unrelated concurrent change. Rollback
                    // is permitted only from our exact prior/intended pair.
                    let observed = try LCAnisetteStoredPair.read { try client.getData($0) }
                    if observed == expectedPair { try client.set(originalID, key: "identifier") }
                    else if observed != candidate.selected { throw LCAnisettePairError.stateChanged }
                    guard try LCAnisetteStoredPair.read({ try client.getData($0) }) == candidate.selected else {
                        throw LCAnisettePairError.stateChanged
                    }
                    try clearTransactionJournal(anisetteRecoveryJournal, client: client)
                } catch { throw LCAnisettePairError.stateChanged }
                throw writeError
            }
        }
    }

    private static func requireAnisetteJournalAdmission(_ client: KeychainAccess.Keychain) throws {
        if !LCAnisetteRecoveryPolicy.automaticRecoveryEnabled,
           try client.getData(anisetteRecoveryJournal) != nil {
            throw LCAnisettePairError.stateChanged
        }
    }

    private static func reconcileAnisetteRecoveryLocked(_ client: KeychainAccess.Keychain) throws {
        guard let data = try client.getData(anisetteRecoveryJournal) else { return }
        guard LCAnisetteRecoveryPolicy.automaticRecoveryEnabled else {
            throw LCAnisettePairError.stateChanged
        }
        guard let value = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let journal = value as? [String: Any],
              Set(journal.keys) == ["version", "keys", "original", "expected", "expectedMarker"],
              journal["version"] as? Int == 1,
              journal["keys"] as? [String] == ["identifier", "adiPb"],
              journal["expectedMarker"] as? Data == Data("native-otp-validated-v1".utf8),
              let original = journal["original"] as? [String: Data], Set(original.keys) == ["identifier", "adiPb"],
              let expected = journal["expected"] as? [String: Data], Set(expected.keys) == ["identifier", "adiPb"],
              original["adiPb"] == expected["adiPb"] else { throw LCAnisettePairError.stateChanged }
        let priorPair = LCAnisetteStoredPair(identifier: original["identifier"], blob: original["adiPb"])
        let intendedPair = LCAnisetteStoredPair(identifier: expected["identifier"], blob: expected["adiPb"])
        guard let prior = try? priorPair.validated(), let intended = try? intendedPair.validated(),
              let priorID = prior.identifier, let intendedID = intended.identifier,
              priorID != intendedID, prior.blob != nil, prior.blob == intended.blob,
              expected["identifier"] == Data(intendedID.uuidString.utf8) else { throw LCAnisettePairError.stateChanged }
        let observed = try LCAnisetteStoredPair.read { try client.getData($0) }
        guard observed == priorPair || observed == intendedPair else { throw LCAnisettePairError.stateChanged }
        // Reconciliation clears proof only. It never picks or writes a pair,
        // retries native OTP, accesses Apple, or changes account state.
        guard try LCAnisetteStoredPair.read({ try client.getData($0) }) == observed else {
            throw LCAnisettePairError.stateChanged
        }
        try clearTransactionJournal(anisetteRecoveryJournal, client: client)
    }

    static func readString(_ key: String, client: KeychainAccess.Keychain) -> String? {
        guard let data = read(key, client: client) else { return nil }
        guard let value = String(data: data, encoding: .utf8) else {
            note(key, status: 1009); return nil
        }
        return value
    }

    static func read(_ key: String, client: KeychainAccess.Keychain) -> Data? {
        guard installedGroup != nil else { note(key, status: -34018); return nil }
        do {
            if LCSharedKeychainMigration.authKeys.contains(key) {
                let data = try withSharedTransaction {
                    try authenticationValuesLocked(client)?[key]
                }
                if data != nil { note("migration", status: 0) }
                note(key, status: data == nil ? -25300 : 0)
                return data
            }
            if key == "signingCertificate" || key == "signingCertificatePassword" {
                let certificate = try readSigningCertificateSnapshot(client)
                return key == "signingCertificate" ? certificate?.p12Data : certificate?.password.map { Data($0.utf8) }
            }
            let ready = try client.getData(LCSharedKeychainMigration.marker) == LCSharedKeychainMigration.ready
            var data = try client.getData(key)
            if data == nil && !ready && LCSharedKeychainMigration.supportsLegacyCertificateFallback(key) {
                // Preserve certificate-only/imported-certificate setups before
                // an Apple login is migrated. This fallback is READ ONLY and
                // cannot make an authentication preflight pass.
                // Anisette identifier/adiPb must use the selected namespace on
                // both sides of the auth commit. Borrowing them only before
                // ready would change the device identity between successful
                // viewDeveloper authentication and the following fetchTeams.
                // A coherent full migration above already preserves both keys.
                let legacy = KeychainAccess.Keychain(service: service)
                    .accessibility(.afterFirstUnlock).synchronizable(true)
                data = try legacy.getData(key)
            }
            if ready { note("migration", status: 0) }
            note(key, status: data == nil ? -25300 : 0)
            return data
        } catch { note(key, status: (error as NSError).code); return nil }
    }

    static func write(_ key: String, data: Data?, client: KeychainAccess.Keychain) {
        guard installedGroup != nil else { note(key, status: -34018); return }
        do {
            try withSharedTransaction {
                try writeOne(key, data: data, client: client)
            }
            note(key, status: 0)
        } catch { note(key, status: (error as NSError).code) }
    }

    /// Commits the four values produced by one Apple authentication response as
    /// a single credential epoch. The migration marker remains non-ready until
    /// every value and at least one complete credential route have been read
    /// back from the shared Keychain.
    static func writeAuthenticationCredentials(appleID: String, password: String?,
                                               dsid: String, authToken: String,
                                               expectedCandidate: LCEmbeddedAuthenticationCandidate? = nil,
                                               remoteProvider: Bool = false,
                                               client: KeychainAccess.Keychain) throws {
        guard installedGroup != nil else {
            note("authWrite", status: -34018)
            throw NSError(domain: "com.SideStore.Keychain", code: -34018)
        }
        var expected: [String: Data] = [
            "appleIDEmailAddress": Data(appleID.utf8),
            "appleIDAdsid": Data(dsid.utf8),
            "appleIDXcodeToken": Data(authToken.utf8)
        ]
        if let password, !password.isEmpty { expected["appleIDPassword"] = Data(password.utf8) }
        guard !appleID.isEmpty, !dsid.isEmpty, !authToken.isEmpty,
              LCSharedKeychainMigration.complete(expected) else {
            note("authWrite", status: 1009)
            throw NSError(domain: "com.SideStore.Keychain", code: 1009,
                userInfo: [NSLocalizedDescriptionKey: "SideStore could not verify a complete Apple sign-in credential set."])
        }

        do {
            try withSharedTransaction {
                guard try client.getData(authenticationJournal) == nil else {
                    throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                }
                let keys = LCSharedKeychainMigration.authKeys
                let original = try LCSharedKeychainMigration.readAuthenticationValues {
                    try client.getData($0)
                }
                let originalMarker = try client.getData(LCSharedKeychainMigration.marker)
                let remoteClient = try remoteIdentityClient()
                let originalRouteMarker = try checkedRemoteStorage { try remoteClient.getData(remoteRouteKey) }
                let routeBinding = try V3RemoteIdentityRecord.credentialBinding(appleID: appleID, dsid: dsid, token: authToken)
                let intendedRouteMarker = try V3RemoteRouteMarker(mode: remoteProvider ? .pendingRemote : .local,
                    binding: routeBinding).encoded
                if let candidate = expectedCandidate {
                    guard candidate.marker != LCSharedKeychainMigration.signedOut,
                          candidate.marker == originalMarker, candidate.values == original,
                          candidate.matchesVerifiedIdentity(appleID: appleID, dsid: dsid) else {
                        throw NSError(domain: "LiveContainerRefresh.Configuration", code: 1008)
                    }
                    if originalMarker == nil, let group = installedGroup {
                        try verifyRecoveryConflicts(group: group, values: original)
                    }
                }
                if originalMarker == LCSharedKeychainMigration.pending {
                    throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                }
                guard originalMarker == nil || originalMarker == LCSharedKeychainMigration.ready ||
                      originalMarker == LCSharedKeychainMigration.signedOut else {
                    throw NSError(domain: "com.SideStore.Keychain", code: 1009)
                }
                let rollbackMarker: Data? = {
                    if originalMarker == LCSharedKeychainMigration.ready &&
                       LCSharedKeychainMigration.complete(original) { return LCSharedKeychainMigration.ready }
                    if originalMarker == LCSharedKeychainMigration.signedOut { return LCSharedKeychainMigration.signedOut }
                    if originalMarker == LCSharedKeychainMigration.ready { return LCSharedKeychainMigration.signedOut }
                    return nil
                }()

                try saveTransactionJournal(authenticationJournal, keys: keys, original: original,
                    expected: expected, originalMarker: rollbackMarker,
                    expectedMarker: LCSharedKeychainMigration.ready, client: client)
                do {
                    // Block all cooperating readers before the first item changes.
                    try client.set(LCSharedKeychainMigration.pending,
                                   key: LCSharedKeychainMigration.marker)
                    guard try client.getData(LCSharedKeychainMigration.marker) == LCSharedKeychainMigration.pending else {
                        throw NSError(domain: "com.SideStore.Keychain", code: 1009)
                    }

                    // Quarantine remote credentials until verified terminal handoff publishes readyRemote.
                    // A crash with a mismatched marker fails closed; it never selects a different provider.
                    try checkedRemoteStorage { try setRemoteRouteLocked(intendedRouteMarker, remote: remoteClient) }
                    for key in keys {
                        if let value = expected[key] { try client.set(value, key: key) }
                        else if try client.getData(key) != nil { try client.remove(key) }
                        guard try client.getData(key) == expected[key] else {
                            throw NSError(domain: "com.SideStore.Keychain", code: 1009)
                        }
                    }

                    let written = try LCSharedKeychainMigration.readAuthenticationValues {
                        try client.getData($0)
                    }
                    guard written == expected, LCSharedKeychainMigration.complete(written) else {
                        throw NSError(domain: "com.SideStore.Keychain", code: 1009)
                    }
                    try client.set(LCSharedKeychainMigration.ready, key: LCSharedKeychainMigration.marker)
                    guard try client.getData(LCSharedKeychainMigration.marker) == LCSharedKeychainMigration.ready else {
                        throw NSError(domain: "com.SideStore.Keychain", code: 1009)
                    }
                    let committed = try LCSharedKeychainMigration.readAuthenticationValues {
                        try client.getData($0)
                    }
                    guard committed == expected, LCSharedKeychainMigration.complete(committed) else {
                        throw NSError(domain: "com.SideStore.Keychain", code: 1009)
                    }
                } catch {
                    let writeError = error
                    do {
                        // Keep reads fail-closed throughout rollback. Restore the
                        // previous item set, verify every key, then restore only
                        // a marker justified by that exact prior state.
                        try client.set(LCSharedKeychainMigration.pending,
                                       key: LCSharedKeychainMigration.marker)
                        guard try client.getData(LCSharedKeychainMigration.marker) == LCSharedKeychainMigration.pending else {
                            throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                        }
                        for key in keys {
                            if let value = original[key] { try client.set(value, key: key) }
                            else if try client.getData(key) != nil { try client.remove(key) }
                            guard try client.getData(key) == original[key] else {
                                throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                            }
                        }
                        try checkedRemoteStorage { try setRemoteRouteLocked(originalRouteMarker, validate: false, remote: remoteClient) }
                        if let rollbackMarker {
                            try client.set(rollbackMarker, key: LCSharedKeychainMigration.marker)
                        } else if try client.getData(LCSharedKeychainMigration.marker) != nil {
                            try client.remove(LCSharedKeychainMigration.marker)
                        }
                        guard try client.getData(LCSharedKeychainMigration.marker) == rollbackMarker else {
                            throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                        }
                        let restored = try LCSharedKeychainMigration.readAuthenticationValues {
                            try client.getData($0)
                        }
                        guard restored == original,
                              rollbackMarker != LCSharedKeychainMigration.ready ||
                                LCSharedKeychainMigration.complete(restored) else {
                            throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                        }
                    } catch {
                        // If rollback cannot be proven, leave a pending marker whenever
                        // possible so a partial account is never advertised ready.
                        try? client.set(LCSharedKeychainMigration.pending,
                                        key: LCSharedKeychainMigration.marker)
                        note("authWrite", status: 1010)
                        throw NSError(domain: "com.SideStore.Keychain", code: 1010,
                            userInfo: [NSLocalizedDescriptionKey: "SideStore could not confirm whether the Apple sign-in credentials were saved. Reload Account & Signing before continuing."])
                    }
                    try clearTransactionJournal(authenticationJournal, client: client)
                    throw writeError
                }
                try clearTransactionJournal(authenticationJournal, client: client)
            }
            note("authWrite", status: 0)
        } catch {
            note("authWrite", status: (error as NSError).code)
            throw error
        }
    }

    /// Journal contents never leave Keychain. The verified Apple response or
    /// certificate bytes are recorded before any existing value is changed.
    private static func saveTransactionJournal(_ key: String, keys: [String],
                                               original: [String: Data], expected: [String: Data],
                                               originalMarker: Data?, expectedMarker: Data,
                                               client: KeychainAccess.Keychain) throws {
        var value: [String: Any] = ["version": 1, "keys": keys, "original": original,
                                  "expected": expected, "expectedMarker": expectedMarker]
        if let originalMarker { value["originalMarker"] = originalMarker }
        let data = try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
        try client.set(data, key: key)
        guard try client.getData(key) == data else { throw NSError(domain: "com.SideStore.Keychain", code: 1009) }
    }

    private static func clearTransactionJournal(_ key: String, client: KeychainAccess.Keychain) throws {
        do {
            try client.remove(key)
            guard try client.getData(key) == nil else { throw NSError(domain: "com.SideStore.Keychain", code: 1010) }
        } catch {
            // A retained journal is authoritative even if a ready marker was
            // published before rollback or journal cleanup failed.
            throw NSError(domain: "com.SideStore.Keychain", code: 1010)
        }
    }

    /// Reconcile only an exactly proven prior or intended transaction outcome.
    /// Mixed/partial values remain quarantined. This never retries Apple, fills
    /// missing credentials, or turns an explicit signed-out marker into ready.
    static func reconcileStorage(_ client: KeychainAccess.Keychain,
                                 certificateSerial: (Data, String?) throws -> String) throws {
        guard installedGroup != nil else { throw NSError(domain: "com.SideStore.Keychain", code: -34018) }
        try withSharedTransaction {
            try reconcileAnisetteRecoveryLocked(client)
            for (markerKey, journalKey) in [(LCSharedKeychainMigration.marker, authenticationJournal),
                                            (certificateMarker, certificateJournal)] {
                let observedMarker = try client.getData(markerKey)
                let journalData = try client.getData(journalKey)
                if observedMarker == LCSharedKeychainMigration.signedOut {
                    // Explicit sign-out wins over every retained transaction.
                    // Remove only stale proof, never promote or rewrite values.
                    if journalData != nil { try clearTransactionJournal(journalKey, client: client) }
                    continue
                }
                if journalData == nil && observedMarker != LCSharedKeychainMigration.pending { continue }
                guard observedMarker == nil || observedMarker == LCSharedKeychainMigration.ready ||
                      observedMarker == LCSharedKeychainMigration.pending else {
                    throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                }
                guard let data = journalData,
                      let journal = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                      journal["version"] as? Int == 1,
                      let keys = journal["keys"] as? [String], Set(keys).count == keys.count,
                      let original = journal["original"] as? [String: Data],
                      let expected = journal["expected"] as? [String: Data],
                      let expectedMarker = journal["expectedMarker"] as? Data,
                      Set(original.keys).isSubset(of: Set(keys)), Set(expected.keys).isSubset(of: Set(keys)) else {
                    throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                }
                let originalMarker = journal["originalMarker"] as? Data
                guard journal["originalMarker"] == nil || originalMarker != nil else {
                    throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                }
                guard originalMarker == nil || originalMarker == LCSharedKeychainMigration.ready ||
                      originalMarker == LCSharedKeychainMigration.signedOut,
                      expectedMarker == LCSharedKeychainMigration.ready || expectedMarker == LCSharedKeychainMigration.signedOut else {
                    throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                }
                let isAuthentication = markerKey == LCSharedKeychainMigration.marker
                if isAuthentication {
                    guard keys == LCSharedKeychainMigration.authKeys else { throw NSError(domain: "com.SideStore.Keychain", code: 1010) }
                } else {
                    guard keys.count == 2 || keys.count == 3,
                          Array(keys.prefix(2)) == ["signingCertificate", "signingCertificatePassword"],
                          keys.count == 2 || (keys[2].hasPrefix("importedCert_") && keys[2].count <= 256) else {
                        throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                    }
                }
                var current: [String: Data] = [:]
                for key in keys { current[key] = try client.getData(key) }
                let resolvedMarker: Data?
                if current == expected {
                    if isAuthentication && expectedMarker == LCSharedKeychainMigration.ready {
                        guard LCSharedKeychainMigration.complete(current),
                              let email = current["appleIDEmailAddress"], !email.isEmpty else {
                            throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                        }
                    }
                    if !isAuthentication && expectedMarker == LCSharedKeychainMigration.ready {
                        guard let p12Data = current["signingCertificate"], keys.count == 3,
                              current[keys[2]] == p12Data else { throw NSError(domain: "com.SideStore.Keychain", code: 1010) }
                        let password = current["signingCertificatePassword"].flatMap { String(data: $0, encoding: .utf8) }
                        guard current["signingCertificatePassword"] == nil || password != nil,
                              try certificateSerial(p12Data, password) == String(keys[2].dropFirst("importedCert_".count)) else {
                            throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                        }
                    }
                    resolvedMarker = expectedMarker
                } else if current == original {
                    guard !isAuthentication || originalMarker != LCSharedKeychainMigration.ready ||
                          LCSharedKeychainMigration.complete(current) else { throw NSError(domain: "com.SideStore.Keychain", code: 1010) }
                    resolvedMarker = originalMarker
                } else {
                    throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                }
                // Verify again immediately before publishing the resolved state.
                for key in keys {
                    guard try client.getData(key) == current[key] else { throw NSError(domain: "com.SideStore.Keychain", code: 1010) }
                }
                guard try client.getData(markerKey) == observedMarker else {
                    throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                }
                if let resolvedMarker { try client.set(resolvedMarker, key: markerKey) }
                else { try client.remove(markerKey) }
                guard try client.getData(markerKey) == resolvedMarker else { throw NSError(domain: "com.SideStore.Keychain", code: 1010) }
                try clearTransactionJournal(journalKey, client: client)
            }
        }
    }

    static func storageRequiresReconciliation(_ client: KeychainAccess.Keychain) throws -> Bool {
        guard installedGroup != nil else { throw NSError(domain: "com.SideStore.Keychain", code: -34018) }
        return try withSharedTransaction {
            if try client.getData(authenticationJournal) != nil || client.getData(certificateJournal) != nil ||
                client.getData(anisetteRecoveryJournal) != nil { return true }
            for key in [LCSharedKeychainMigration.marker, certificateMarker] {
                let marker = try client.getData(key)
                if marker != nil && marker != LCSharedKeychainMigration.ready &&
                   marker != LCSharedKeychainMigration.signedOut { return true }
            }
            return false
        }
    }

    /// Read certificate and password from one namespace while holding the
    /// shared lock. A crash during a transaction is explicitly unknown; no
    /// fallback may resurrect a different certificate or combine passwords.
    static func readSigningCertificateSnapshot(_ client: KeychainAccess.Keychain) throws -> LCEmbeddedSigningCertificateSnapshot? {
        guard installedGroup != nil else { throw NSError(domain: "com.SideStore.Keychain", code: -34018) }
        return try withSharedTransaction {
            let marker = try client.getData(certificateMarker)
            if marker == LCSharedKeychainMigration.signedOut { return nil }
            guard try client.getData(certificateJournal) == nil else { throw NSError(domain: "com.SideStore.Keychain", code: 1010) }
            guard marker == nil || marker == LCSharedKeychainMigration.ready else {
                throw NSError(domain: "com.SideStore.Keychain", code: 1010)
            }
            var data = try client.getData("signingCertificate")
            var password = try client.getData("signingCertificatePassword")
            if marker == nil && data == nil && password == nil {
                let legacy = KeychainAccess.Keychain(service: service)
                    .accessibility(.afterFirstUnlock).synchronizable(true)
                data = try legacy.getData("signingCertificate")
                password = try legacy.getData("signingCertificatePassword")
            }
            guard let data else {
                if marker == LCSharedKeychainMigration.ready || password != nil {
                    throw NSError(domain: "com.SideStore.Keychain", code: 1009)
                }
                return nil
            }
            let decoded = password.flatMap { String(data: $0, encoding: .utf8) }
            guard password == nil || decoded != nil else { throw NSError(domain: "com.SideStore.Keychain", code: 1009) }
            return LCEmbeddedSigningCertificateSnapshot(p12Data: data, password: decoded)
        }
    }

    /// A verified local transaction, independent of the Apple authentication
    /// marker. Validation decrypts/parses the read-back P12 before activation.
    /// No failure here creates or revokes any certificate on Apple's servers.
    static func writeSigningCertificate(p12Data: Data?, password: String?, serial: String?,
                                       client: KeychainAccess.Keychain,
                                       validate: (Data, String?) throws -> Void) throws {
        guard installedGroup != nil else { throw NSError(domain: "com.SideStore.Keychain", code: -34018) }
        var expected: [String: Data] = [:]
        var keys = ["signingCertificate", "signingCertificatePassword"]
        if let p12Data {
            guard !p12Data.isEmpty, let serial, !serial.isEmpty, serial.count <= 243 else {
                throw NSError(domain: "com.SideStore.Keychain", code: 1009)
            }
            expected["signingCertificate"] = p12Data
            if let password { expected["signingCertificatePassword"] = Data(password.utf8) }
            let imported = "importedCert_" + serial
            keys.append(imported)
            expected[imported] = p12Data
        }
        try withSharedTransaction {
            guard try client.getData(certificateJournal) == nil else { throw NSError(domain: "com.SideStore.Keychain", code: 1010) }
            let originalMarker = try client.getData(certificateMarker)
            guard originalMarker == nil || originalMarker == LCSharedKeychainMigration.ready ||
                  originalMarker == LCSharedKeychainMigration.signedOut else {
                throw NSError(domain: "com.SideStore.Keychain", code: 1010)
            }
            var original: [String: Data] = [:]
            for key in keys { original[key] = try client.getData(key) }
            func verifyExpected() throws {
                for key in keys {
                    guard try client.getData(key) == expected[key] else {
                        throw NSError(domain: "com.SideStore.Keychain", code: 1009)
                    }
                }
                if let stored = try client.getData("signingCertificate") {
                    let passwordData = try client.getData("signingCertificatePassword")
                    let decoded = passwordData.flatMap { String(data: $0, encoding: .utf8) }
                    guard passwordData == nil || decoded != nil else {
                        throw NSError(domain: "com.SideStore.Keychain", code: 1009)
                    }
                    try validate(stored, decoded)
                }
            }
            try saveTransactionJournal(certificateJournal, keys: keys, original: original,
                expected: expected, originalMarker: originalMarker,
                expectedMarker: p12Data == nil ? LCSharedKeychainMigration.signedOut : LCSharedKeychainMigration.ready,
                client: client)
            do {
                try client.set(certificatePending, key: certificateMarker)
                guard try client.getData(certificateMarker) == certificatePending else {
                    throw NSError(domain: "com.SideStore.Keychain", code: 1009)
                }
                for key in keys {
                    if let value = expected[key] { try client.set(value, key: key) }
                    else if try client.getData(key) != nil { try client.remove(key) }
                }
                try verifyExpected()
                let committedMarker = p12Data == nil ? LCSharedKeychainMigration.signedOut : LCSharedKeychainMigration.ready
                try client.set(committedMarker, key: certificateMarker)
                guard try client.getData(certificateMarker) == committedMarker else {
                    throw NSError(domain: "com.SideStore.Keychain", code: 1009)
                }
                try verifyExpected()
            } catch {
                let writeError = error
                do {
                    try client.set(certificatePending, key: certificateMarker)
                    guard try client.getData(certificateMarker) == certificatePending else {
                        throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                    }
                    for key in keys {
                        if let value = original[key] { try client.set(value, key: key) }
                        else if try client.getData(key) != nil { try client.remove(key) }
                        guard try client.getData(key) == original[key] else {
                            throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                        }
                    }
                    if let originalMarker { try client.set(originalMarker, key: certificateMarker) }
                    else { try client.remove(certificateMarker) }
                    guard try client.getData(certificateMarker) == originalMarker else {
                        throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                    }
                } catch {
                    try? client.set(certificatePending, key: certificateMarker)
                    throw NSError(domain: "com.SideStore.Keychain", code: 1010,
                        userInfo: [NSLocalizedDescriptionKey: "SideStore could not confirm certificate persistence. Reload Account & Signing before continuing."])
                }
                try clearTransactionJournal(certificateJournal, client: client)
                throw writeError
            }
            try clearTransactionJournal(certificateJournal, client: client)
        }
    }

    private static func writeOne(_ key: String, data: Data?,
                                 client: KeychainAccess.Keychain) throws {
        let isAuth = LCSharedKeychainMigration.authKeys.contains(key)
        if isAuth {
            guard try client.getData(authenticationJournal) == nil else { throw NSError(domain: "com.SideStore.Keychain", code: 1010) }
        }
        if ["signingCertificate", "signingCertificatePassword"].contains(key) {
            guard try client.getData(certificateJournal) == nil else { throw NSError(domain: "com.SideStore.Keychain", code: 1010) }
        }
        guard isAuth else {
            if let data { try client.set(data, key: key) } else { try client.remove(key) }
            guard try client.getData(key) == data else {
                throw NSError(domain: "com.SideStore.Keychain", code: 1009)
            }
            return
        }

        let markerKey = LCSharedKeychainMigration.marker
        let oldValue = try client.getData(key)
        let oldMarker = try client.getData(markerKey)
        guard oldMarker == nil || oldMarker == LCSharedKeychainMigration.ready ||
              oldMarker == LCSharedKeychainMigration.signedOut else {
            throw NSError(domain: "com.SideStore.Keychain", code: 1009)
        }
        let oldValues = try LCSharedKeychainMigration.readAuthenticationValues {
            try client.getData($0)
        }
        let rollbackMarker: Data? = {
            if oldMarker == LCSharedKeychainMigration.ready {
                return LCSharedKeychainMigration.complete(oldValues)
                    ? LCSharedKeychainMigration.ready : LCSharedKeychainMigration.signedOut
            }
            return oldMarker
        }()
        let nextValues: [String: Data] = {
            var values = oldValues
            if let data { values[key] = data } else { values.removeValue(forKey: key) }
            return values
        }()
        let nextMarker = LCSharedKeychainMigration.complete(nextValues)
            ? LCSharedKeychainMigration.ready : LCSharedKeychainMigration.signedOut

        do {
            // A single-key write must never declare ready based only on the key
            // being written. Incomplete routes remain hidden behind the marker.
            if oldMarker != LCSharedKeychainMigration.signedOut {
                try client.set(LCSharedKeychainMigration.signedOut, key: markerKey)
                guard try client.getData(markerKey) == LCSharedKeychainMigration.signedOut else {
                    throw NSError(domain: "com.SideStore.Keychain", code: 1009)
                }
            }
            if let data { try client.set(data, key: key) } else { try client.remove(key) }
            guard try client.getData(key) == data else {
                throw NSError(domain: "com.SideStore.Keychain", code: 1009)
            }
            let verified = try LCSharedKeychainMigration.readAuthenticationValues {
                try client.getData($0)
            }
            guard verified == nextValues else {
                throw NSError(domain: "com.SideStore.Keychain", code: 1009)
            }
            if nextMarker == LCSharedKeychainMigration.ready {
                try client.set(LCSharedKeychainMigration.ready, key: markerKey)
                guard try client.getData(markerKey) == LCSharedKeychainMigration.ready else {
                    throw NSError(domain: "com.SideStore.Keychain", code: 1009)
                }
            } else if oldMarker == nil || oldMarker == LCSharedKeychainMigration.ready {
                try client.set(LCSharedKeychainMigration.signedOut, key: markerKey)
                guard try client.getData(markerKey) == LCSharedKeychainMigration.signedOut else {
                    throw NSError(domain: "com.SideStore.Keychain", code: 1009)
                }
            }
        } catch {
            let writeError = error
            do {
                try client.set(LCSharedKeychainMigration.signedOut, key: markerKey)
                guard try client.getData(markerKey) == LCSharedKeychainMigration.signedOut else {
                    throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                }
                if let oldValue { try client.set(oldValue, key: key) }
                else if try client.getData(key) != nil { try client.remove(key) }
                guard try client.getData(key) == oldValue else {
                    throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                }
                if let rollbackMarker { try client.set(rollbackMarker, key: markerKey) }
                else { try client.remove(markerKey) }
                guard try client.getData(markerKey) == rollbackMarker else {
                    throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                }
            } catch {
                try? client.set(LCSharedKeychainMigration.signedOut, key: markerKey)
                note("authWrite", status: 1010)
                throw NSError(domain: "com.SideStore.Keychain", code: 1010,
                    userInfo: [NSLocalizedDescriptionKey: "SideStore could not confirm whether the Apple sign-in credentials were saved. Reload Account & Signing before continuing."])
            }
            throw writeError
        }
    }

    static func removeChecked(_ key: String, client: KeychainAccess.Keychain) throws {
        guard installedGroup != nil else {
            note(key, status: -34018)
            throw NSError(domain: "com.SideStore.Keychain", code: -34018)
        }
        do {
            try withSharedTransaction {
                if LCSharedKeychainMigration.authKeys.contains(key) {
                    try client.set(LCSharedKeychainMigration.signedOut, key: LCSharedKeychainMigration.marker)
                    guard try client.getData(LCSharedKeychainMigration.marker) == LCSharedKeychainMigration.signedOut else {
                        throw NSError(domain: "com.SideStore.Keychain", code: 1009)
                    }
                }
                if try client.getData(key) != nil {
                    try client.remove(key)
                    guard try client.getData(key) == nil else {
                        throw NSError(domain: "com.SideStore.Keychain", code: 1009)
                    }
                }
            }
            note(key, status: 0)
        } catch {
            note(key, status: (error as NSError).code)
            throw error
        }
    }

    static func clearSignInInfoChecked(_ client: KeychainAccess.Keychain) throws {
        guard installedGroup != nil else {
            note("configuration", status: -34018)
            throw NSError(domain: "com.SideStore.Keychain", code: -34018)
        }
        do {
            try withSharedTransaction {
                let keys = LCSharedKeychainMigration.authKeys
                let saved = try keys.map { key in (key: key, value: try client.getData(key)) }
                let priorMarker = try client.getData(LCSharedKeychainMigration.marker)
                do {
                    try client.set(LCSharedKeychainMigration.signedOut, key: LCSharedKeychainMigration.marker)
                    guard try client.getData(LCSharedKeychainMigration.marker) == LCSharedKeychainMigration.signedOut else {
                        throw NSError(domain: "com.SideStore.Keychain", code: 1009)
                    }
                    for (key, value) in saved {
                        if value != nil { try client.remove(key) }
                        guard try client.getData(key) == nil else {
                            throw NSError(domain: "com.SideStore.Keychain", code: 1009)
                        }
                    }
                    note("signout", status: 0)
                } catch {
                    let removalError = error
                    do {
                        for (key, value) in saved {
                            if let value { try client.set(value, key: key) }
                            else if try client.getData(key) != nil { try client.remove(key) }
                            guard try client.getData(key) == value else {
                                throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                            }
                        }
                        if let priorMarker { try client.set(priorMarker, key: LCSharedKeychainMigration.marker) }
                        else if try client.getData(LCSharedKeychainMigration.marker) != nil {
                            try client.remove(LCSharedKeychainMigration.marker)
                        }
                        guard try client.getData(LCSharedKeychainMigration.marker) == priorMarker else {
                            throw NSError(domain: "com.SideStore.Keychain", code: 1010)
                        }
                    } catch {
                        note("signout", status: 1010)
                        throw NSError(domain: "com.SideStore.Keychain", code: 1010,
                            userInfo: [NSLocalizedDescriptionKey: "The sign-out result is unknown; reload account state before continuing."])
                    }
                    note("signout", status: (removalError as NSError).code)
                    throw removalError
                }
            }
        } catch { throw error }
    }

    static func clearAll(_ client: KeychainAccess.Keychain) {
        guard installedGroup != nil else { note("configuration", status: -34018); return }
        do {
            try withSharedTransaction {
                try client.set(LCSharedKeychainMigration.signedOut, key: LCSharedKeychainMigration.marker)
                guard try client.getData(LCSharedKeychainMigration.marker) == LCSharedKeychainMigration.signedOut else {
                    throw NSError(domain: "com.SideStore.Keychain", code: 1009)
                }
                // Remove only this service's items, not the whole access group.
                for key in client.allKeys() where key != LCSharedKeychainMigration.marker {
                    try client.remove(key)
                    guard try client.getData(key) == nil else {
                        throw NSError(domain: "com.SideStore.Keychain", code: 1009)
                    }
                }
                let remote = try remoteIdentityClient()
                for key in [remoteIdentityKey, remoteRouteKey] {
                    try remote.remove(key)
                    guard try remote.getData(key) == nil else { throw V3RemoteIdentityError.storageUnverified }
                }
            }
            note("clear", status: 0)
        } catch { note("clear", status: (error as NSError).code) }
    }

    private static func note(_ key: String, status: Int) {
        // Item names and status ONLY. Never log values or NSError.userInfo,
        // which third-party wrappers may populate with a complete query.
        let label = LCSharedKeychainMigration.knownKeys.contains(key) ? key : "storage"
        debugLog("[LC_KEYCHAIN] ACCESS item=\(label) status=\(status) pid=\(ProcessInfo.processInfo.processIdentifier)")
    }

    private static func recordAuthenticationSnapshotIssue(_ status: Int) {
        debugLog("[LC_KEYCHAIN] SNAPSHOT status=\(status) pid=\(ProcessInfo.processInfo.processIdentifier)")
    }

    static func authenticationFailure(for error: Error) -> NSError {
        let native = error as NSError
        let keychainDomain = "com.SideStore.Keychain"
        let keychainAccessErrorDomain = "com.kishikawakatsumi.KeychainAccess.error"
        let isKeychainAccessError = native.domain == NSOSStatusErrorDomain ||
            native.domain == keychainAccessErrorDomain
        if native.code == -34018 &&
           (native.domain == keychainDomain || native.domain == NSOSStatusErrorDomain ||
            native.domain == keychainAccessErrorDomain) {
            return NSError(domain: "LiveContainerRefresh.Configuration", code: 1006,
                userInfo: [NSLocalizedDescriptionKey: "This installation cannot access SideStore's shared Keychain group. Keep the LiveProcess extension and use the same signing team; do not sign out. Check LC_KEYCHAIN diagnostics."])
        }
        if isKeychainAccessError &&
           [-25308, -25291, -25315].contains(native.code) {
            return NSError(domain: "com.SideStore.Keychain", code: 1005,
                userInfo: [NSLocalizedDescriptionKey: "Saved sign-in details are temporarily inaccessible. Unlock the iPhone and retry; your account has not been signed out."])
        }
        if (native.domain == keychainDomain || native.domain == "LiveContainerRefresh.Configuration") && native.code == 1008 {
            return NSError(domain: "LiveContainerRefresh.Configuration", code: 1008,
                userInfo: [NSLocalizedDescriptionKey: "Conflicting saved SideStore logins were found. Automatic migration stopped without replacing them. Open embedded SideStore to choose the intended account."])
        }
        if native.domain == keychainDomain && native.code == 1010 {
            return NSError(domain: "com.SideStore.Keychain", code: 1010,
                userInfo: [NSLocalizedDescriptionKey: "SideStore could not confirm whether the Apple sign-in credentials were saved. Reload Account & Signing before continuing."])
        }
        let knownDomain = isKeychainAccessError || native.domain == keychainDomain
        let detail = knownDomain
            ? "SideStore Keychain access failed (status \(native.code)). Your account has not been signed out. Check LC_KEYCHAIN diagnostics."
            : "SideStore could not safely read the saved authentication state. Your account has not been signed out. Check LC_KEYCHAIN diagnostics."
        return NSError(domain: "com.SideStore.Keychain", code: 1009,
            userInfo: [NSLocalizedDescriptionKey: detail])
    }
}

extension Keychain {
    func resolveAnisetteSnapshot() throws -> LCEmbeddedAnisetteSnapshot {
        try LCEmbeddedSharedKeychain.resolveAnisetteSnapshot(self.keychain)
    }
    func commitAnisetteBlob(_ blob: Data, snapshot: LCEmbeddedAnisetteSnapshot) throws {
        try LCEmbeddedSharedKeychain.commitAnisetteBlob(blob, snapshot: snapshot, client: self.keychain)
    }
    func validateAnisetteSnapshot(_ snapshot: LCEmbeddedAnisetteSnapshot) throws {
        try LCEmbeddedSharedKeychain.validateAnisetteSnapshot(snapshot, client: self.keychain)
    }
    func observeLegacyAnisetteComparison(_ snapshot: LCEmbeddedAnisetteSnapshot) throws -> LCAnisetteLegacyComparison {
        try LCEmbeddedSharedKeychain.observeLegacyAnisetteComparison(for: snapshot, client: self.keychain)
    }
    func anisetteRecoveryCandidate(for snapshot: LCEmbeddedAnisetteSnapshot) throws -> LCAnisetteRecoveryCandidate? {
        try LCEmbeddedSharedKeychain.anisetteRecoveryCandidate(for: snapshot, client: self.keychain)
    }
    func commitAnisetteRecovery(_ proof: LCAnisetteRecoveryProof) throws -> LCEmbeddedAnisetteSnapshot {
        try LCEmbeddedSharedKeychain.commitAnisetteRecovery(proof, client: self.keychain)
    }
    func authenticationSnapshot() throws -> LCEmbeddedAuthenticationSnapshot? {
        try LCEmbeddedSharedKeychain.readAuthenticationSnapshot(self.keychain)
    }
    func writeAuthenticationCredentials(appleID: String, password: String,
                                        dsid: String, authToken: String, remoteProvider: Bool = false) throws {
        try LCEmbeddedSharedKeychain.writeAuthenticationCredentials(
            appleID: appleID, password: password, dsid: dsid, authToken: authToken,
            remoteProvider: remoteProvider, client: self.keychain)
    }
    func authenticationCandidate() throws -> LCEmbeddedAuthenticationCandidate? {
        try LCEmbeddedSharedKeychain.readAuthenticationCandidate(self.keychain)
    }
    func writeVerifiedAuthentication(_ candidate: LCEmbeddedAuthenticationCandidate,
                                     appleID: String, dsid: String, authToken: String,
                                     remoteProvider: Bool = false) throws {
        try LCEmbeddedSharedKeychain.writeAuthenticationCredentials(
            appleID: appleID, password: candidate.credentials.appleIDPassword,
            dsid: dsid, authToken: authToken, expectedCandidate: candidate,
            remoteProvider: remoteProvider, client: self.keychain)
    }
    func reconcileStorage() throws {
        try LCEmbeddedSharedKeychain.reconcileStorage(self.keychain) { data, password in
            try CertificateManager.parse(data, password: password).serialNumber
        }
    }
    func storageRequiresReconciliation() throws -> Bool {
        try LCEmbeddedSharedKeychain.storageRequiresReconciliation(self.keychain)
    }
    func signingCertificateSnapshot() throws -> LCEmbeddedSigningCertificateSnapshot? {
        try LCEmbeddedSharedKeychain.readSigningCertificateSnapshot(self.keychain)
    }
    func writeSigningCertificate(p12Data: Data?, password: String?, serial: String?,
                                 validate: (Data, String?) throws -> Void) throws {
        try LCEmbeddedSharedKeychain.writeSigningCertificate(p12Data: p12Data,
            password: password, serial: serial, client: self.keychain, validate: validate)
    }
    func clearSignInInfoChecked() throws {
        try LCEmbeddedSharedKeychain.clearSignInInfoChecked(self.keychain)
    }
    func embeddedAuthenticationFailure(_ error: Error) -> Error {
        if error is LCAnisettePairError { return error }
        return LCEmbeddedSharedKeychain.authenticationFailure(for: error)
    }
}

// V3_PENDING_CERTIFICATE_CORE_BEGIN
public enum V3CertificateCreationPurpose: String, Codable { case provisioning, importedCopy }
enum V3PendingCertificateCreationPhase: String, Codable { case prepared, dispatchMayHaveOccurred, created }
enum V3PendingCertificateCreationError: Error { case storageUnverified, invalidProof, ownerChanged, pendingCreation, pending, invalidRecord, ambiguousResult }
struct V3PendingCertificateCreation: Codable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    let version: Int
    let requestID: String
    let ownerDSID: String
    let teamID: String
    let namespace: String
    let machineIdentifier: String
    let machineName: String
    let certificateType: String
    let purpose: V3CertificateCreationPurpose
    let csr: Data
    let privateKey: Data
    var phase: V3PendingCertificateCreationPhase
    var certificateDER: Data?
    var description: String { "<pending certificate creation>" }
    var debugDescription: String { description }
}
enum V3PendingCertificateRecordIO {
    private static let keys: Set<String> = ["version", "requestID", "ownerDSID", "teamID", "namespace", "machineIdentifier", "machineName", "certificateType", "purpose", "csr", "privateKey", "phase", "certificateDER"]
    private static func validate(_ r: V3PendingCertificateCreation) throws {
        guard r.version == 1, UUID(uuidString: r.requestID) != nil, UUID(uuidString: r.machineIdentifier) != nil,
              !r.ownerDSID.isEmpty, !r.teamID.isEmpty, !r.namespace.isEmpty, !r.machineName.isEmpty,
              !r.certificateType.isEmpty, !r.csr.isEmpty, !r.privateKey.isEmpty,
              r.csr.count <= 32768, r.privateKey.count <= 32768,
              r.certificateDER.map({ !$0.isEmpty && $0.count <= 32768 }) ?? true,
              (r.phase == .created) == (r.certificateDER != nil) else { throw V3PendingCertificateCreationError.invalidRecord }
    }
    static func read(_ load: () throws -> Data?) throws -> V3PendingCertificateCreation? {
        guard let data = try load() else { return nil }
        guard data.count <= 131072,
              let map = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              Set(map.keys).isSubset(of: keys), Set(map.keys).isSuperset(of: keys.subtracting(["certificateDER"])) else { throw V3PendingCertificateCreationError.invalidRecord }
        let record = try PropertyListDecoder().decode(V3PendingCertificateCreation.self, from: data)
        try validate(record)
        return record
    }
    static func write(_ record: V3PendingCertificateCreation, replacing old: V3PendingCertificateCreation?, load: () throws -> Data?, save: (Data) throws -> Void) throws {
        try validate(record)
        guard try read(load) == old else { throw V3PendingCertificateCreationError.storageUnverified }
        if let old {
            var immutable = record; immutable.phase = old.phase; immutable.certificateDER = old.certificateDER
            guard immutable == old,
                  (old.phase == .prepared && record.phase == .dispatchMayHaveOccurred) ||
                  (old.phase == .dispatchMayHaveOccurred && record.phase == .created) else { throw V3PendingCertificateCreationError.invalidRecord }
        } else {
            guard record.phase == .prepared else { throw V3PendingCertificateCreationError.invalidRecord }
        }
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        let data = try encoder.encode(record)
        guard data.count <= 131072 else { throw V3PendingCertificateCreationError.invalidRecord }
        try save(data)
        guard try load() == data else { throw V3PendingCertificateCreationError.storageUnverified }
    }
    static func clearPrepared(_ record: V3PendingCertificateCreation, load: () throws -> Data?, remove: () throws -> Void) throws {
        guard record.phase == .prepared, try read(load) == record else { throw V3PendingCertificateCreationError.storageUnverified }
        try remove()
        guard try load() == nil else { throw V3PendingCertificateCreationError.storageUnverified }
    }
    static func clear(_ record: V3PendingCertificateCreation, storedCopyIsVerified: () throws -> Bool, load: () throws -> Data?, remove: () throws -> Void) throws {
        guard record.phase == .created, try read(load) == record, try storedCopyIsVerified(),
              try read(load) == record else { throw V3PendingCertificateCreationError.storageUnverified }
        try remove()
        guard try load() == nil else { throw V3PendingCertificateCreationError.storageUnverified }
    }
}
// V3_PENDING_CERTIFICATE_CORE_END
// V3_PENDING_CERTIFICATE_SECURITY_CLIENT_BEGIN
struct V3PendingCertificateKeychainCalls {
    var copyMatching: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching
    var add: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemAdd
    var update: (CFDictionary, CFDictionary) -> OSStatus = SecItemUpdate
    var delete: (CFDictionary) -> OSStatus = SecItemDelete
}
struct V3PendingCertificateKeychainClient {
    let service: String
    let accessGroup: String
    var calls = V3PendingCertificateKeychainCalls()
    private func query(_ key: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword,
         kSecAttrService: service, kSecAttrAccessGroup: accessGroup,
         kSecAttrAccount: key, kSecAttrSynchronizable: false,
         kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
         kSecUseDataProtectionKeychain: true]
    }
    func getData(_ key: String) throws -> Data? {
        var query = query(key); query[kSecReturnData] = true; query[kSecMatchLimit] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = calls.copyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data else { throw V3PendingCertificateCreationError.storageUnverified }
        return data
    }
    func set(_ data: Data, key: String) throws {
        var query = query(key)
        var status = calls.update(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound { query[kSecValueData] = data; status = calls.add(query as CFDictionary, nil) }
        guard status == errSecSuccess else { throw V3PendingCertificateCreationError.storageUnverified }
    }
    func remove(_ key: String) throws {
        let status = calls.delete(query(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw V3PendingCertificateCreationError.storageUnverified }
    }
}
// V3_PENDING_CERTIFICATE_SECURITY_CLIENT_END
// V3_PENDING_CERTIFICATE_NATIVE_PROOF_BEGIN
enum V3PendingCertificateKeyProof {
    // Security imports PKCS#1 RSA keys. CodeSignKit's P12 parser can return the
    // surrounding PKCS#8 PrivateKeyInfo, so accept only its strict RSA wrapper.
    private static func rsaPrivateKeyBytes(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        func item(_ position: inout Int, limit: Int) -> (UInt8, Range<Int>)? {
            guard position + 2 <= limit else { return nil }
            let tag = bytes[position]; position += 1
            let first = Int(bytes[position]); position += 1
            var length = first
            if first >= 128 {
                let count = first & 127
                guard count > 0, count <= 4, position + count <= limit, bytes[position] != 0 else { return nil }
                length = 0
                for _ in 0..<count { length = length * 256 + Int(bytes[position]); position += 1 }
                guard length >= 128 else { return nil }
            }
            guard length <= limit - position else { return nil }
            let body = position..<(position + length); position += length
            return (tag, body)
        }
        var outer = 0
        guard let sequence = item(&outer, limit: bytes.count), sequence.0 == 0x30, outer == bytes.count else { return nil }
        var child = sequence.1.lowerBound
        guard let version = item(&child, limit: sequence.1.upperBound), version.0 == 0x02,
              Array(bytes[version.1]) == [0],
              let second = item(&child, limit: sequence.1.upperBound) else { return nil }
        if second.0 == 0x02 { return data } // PKCS#1, validated by Security.
        guard second.0 == 0x30 else { return nil }
        var algorithm = second.1.lowerBound
        guard let oid = item(&algorithm, limit: second.1.upperBound), oid.0 == 0x06,
              Array(bytes[oid.1]) == [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01] else { return nil }
        if algorithm < second.1.upperBound {
            guard let null = item(&algorithm, limit: second.1.upperBound), null.0 == 0x05, null.1.isEmpty else { return nil }
        }
        guard algorithm == second.1.upperBound,
              let key = item(&child, limit: sequence.1.upperBound), key.0 == 0x04,
              child == sequence.1.upperBound else { return nil }
        return Data(bytes[key.1])
    }

    static func matches(certificateDER: Data, privateKeyPEM: Data) -> Bool {
        guard let pem = String(data: privateKeyPEM, encoding: .utf8) else { return false }
        let lines = pem.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines).filter { !$0.isEmpty }
        guard lines.count >= 3, lines.first == "-----BEGIN RSA PRIVATE KEY-----", lines.last == "-----END RSA PRIVATE KEY-----",
              let der = Data(base64Encoded: lines.dropFirst().dropLast().joined()) else { return false }
        return matches(certificateDER: certificateDER, privateKeyDER: der)
    }
    static func matches(certificateDER: Data, privateKeyDER: Data) -> Bool {
        guard !certificateDER.isEmpty, certificateDER.count <= 32768, !privateKeyDER.isEmpty, privateKeyDER.count <= 32768,
              let certificate = SecCertificateCreateWithData(nil, certificateDER as CFData),
              let certificatePublic = SecCertificateCopyKey(certificate),
              let normalizedKey = rsaPrivateKeyBytes(privateKeyDER),
              let privateKey = SecKeyCreateWithData(normalizedKey as CFData,
                [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPrivate] as CFDictionary, nil),
              let privatePublic = SecKeyCopyPublicKey(privateKey),
              let left = SecKeyCopyExternalRepresentation(certificatePublic, nil) as Data?,
              let right = SecKeyCopyExternalRepresentation(privatePublic, nil) as Data? else { return false }
        return left == right
    }
}
// V3_PENDING_CERTIFICATE_NATIVE_PROOF_END

// V3_REMOTE_IDENTITY_RECORD_CORE_BEGIN
// Provider/installation identity is intentionally independent of Apple account ownership.
// routeBinding identifies only the separately authorized active credential route. Never log it.
enum V3RemoteIdentityError: String, LocalizedError, CustomNSError {
    static var errorDomain: String { "SideStore.RemoteIdentity" }
    var errorCode: Int {
        switch self { case .invalidRecord: return 1; case .storageUnverified: return 2
        case .stateChanged: return 3; case .manualSignInRequired: return 4 }
    }
    var errorUserInfo: [String: Any] { [:] }
    case invalidRecord, storageUnverified, stateChanged, manualSignInRequired
    var errorDescription: String? {
        switch self {
        case .invalidRecord: return "The saved remote anisette identity is invalid. It was not replaced."
        case .storageUnverified: return "The remote identity storage result could not be verified."
        case .stateChanged: return "The remote identity or authenticated account changed. Retry the explicit operation."
        case .manualSignInRequired: return "Sign in manually once to confirm this saved session's provider identity."
        }
    }
}
struct V3RemoteIdentityRecord: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    var description: String { "Remote anisette identity (redacted)" }
    var debugDescription: String { description }
    static let allowedEndpoint = "https://mac-ani.jkcoxson.com"
    let schemaVersion: Int
    let identityID: String
    let endpoint: String
    let identity: Data
    let adiPB: String
    var routeBinding: Data?

    func validated() throws {
        guard schemaVersion == 1, UUID(uuidString: identityID) != nil,
              endpoint == Self.allowedEndpoint, identity.count == 16,
              !adiPB.isEmpty, adiPB.utf8.count <= 8_388_608,
              let decoded = Data(base64Encoded: adiPB), !decoded.isEmpty,
              decoded.base64EncodedString() == adiPB,
              routeBinding == nil || routeBinding?.count == 32 else {
            throw V3RemoteIdentityError.invalidRecord
        }
    }
    // Length-delimited encoding avoids concatenation ambiguity. No credential is duplicated.
    static func credentialBinding(appleID: String?, dsid: String?, token: String?) throws -> Data {
        guard let appleID, !appleID.isEmpty, let dsid, !dsid.isEmpty,
              let token, !token.isEmpty else { throw V3RemoteIdentityError.manualSignInRequired }
        let normalized = appleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { throw V3RemoteIdentityError.manualSignInRequired }
        let input = try JSONEncoder().encode([normalized, dsid, token])
        return Data(SHA256.hash(data: input))
    }
}
enum V3RemoteIdentityRecordIO {
    private static let keys: Set<String> = ["schemaVersion", "identityID", "endpoint", "identity", "adiPB", "routeBinding"]
    static func read(load: () throws -> Data?) throws -> V3RemoteIdentityRecord? {
        guard let bytes = try load() else { return nil }
        guard bytes.count <= 9_000_000,
              let map = (try? PropertyListSerialization.propertyList(from: bytes, options: [], format: nil)) as? [String: Any],
              Set(map.keys).isSubset(of: keys),
              Set(map.keys).isSuperset(of: keys.subtracting(["routeBinding"])) else {
            throw V3RemoteIdentityError.invalidRecord
        }
        let record: V3RemoteIdentityRecord
        do { record = try PropertyListDecoder().decode(V3RemoteIdentityRecord.self, from: bytes) }
        catch { throw V3RemoteIdentityError.invalidRecord }
        try record.validated()
        return record
    }
    static func write(_ record: V3RemoteIdentityRecord, replacing old: V3RemoteIdentityRecord?,
                      rotatingRefused: Bool = false,
                      load: () throws -> Data?, save: (Data) throws -> Void) throws {
        try record.validated()
        guard try read(load: load) == old else { throw V3RemoteIdentityError.stateChanged }
        // Updating account authorization never rotates the installation identity. The one
        // exception is V3_REMOTE_IDENTITY_RETRY_V1: Apple refused the saved identity in this
        // sign-in, or the person brought another one, and that other one has just completed it.
        if let old, rotatingRefused {
            guard old.identityID != record.identityID, old.identity != record.identity || old.adiPB != record.adiPB,
                  old.endpoint == record.endpoint else { throw V3RemoteIdentityError.stateChanged }
        } else if let old {
            guard old.identityID == record.identityID, old.endpoint == record.endpoint,
                  old.identity == record.identity, old.adiPB == record.adiPB else {
                throw V3RemoteIdentityError.stateChanged
            }
        }
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        let bytes = try encoder.encode(record)
        try save(bytes)
        guard try load() == bytes else { throw V3RemoteIdentityError.storageUnverified }
    }
    static func remove(_ record: V3RemoteIdentityRecord,
                       load: () throws -> Data?, remove: () throws -> Void) throws {
        guard try read(load: load) == record else { throw V3RemoteIdentityError.stateChanged }
        try remove()
        guard try load() == nil else { throw V3RemoteIdentityError.storageUnverified }
    }
}
// Items next to the saved identity. They hold no account or session data. One that cannot be read
// is an error, and never a reason to change the saved identity.
protocol V3RemoteIdentityCompanion: Codable { func validated() throws }
extension V3RemoteIdentityCompanion {
    static func isHeader(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 512 && value.utf8.allSatisfy { (32...126).contains($0) }
    }
    static func read(load: () throws -> Data?) throws -> Self? {
        guard let bytes = try load() else { return nil }
        guard bytes.count <= 9_000_000, let item = try? PropertyListDecoder().decode(Self.self, from: bytes) else {
            throw V3RemoteIdentityError.invalidRecord
        }
        try item.validated()
        return item
    }
    func write(load: () throws -> Data?, save: (Data) throws -> Void) throws {
        try validated()
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        let bytes = try encoder.encode(self)
        try save(bytes)
        guard try load() == bytes else { throw V3RemoteIdentityError.storageUnverified }
    }
}
// V3_SAVED_IDENTITY_MAC_V1
// The Mac the saved identity completed its sign-in as. It has to keep that one, while the server's
// own answer may change. Older builds read the identity itself only without another field.
struct V3SavedIdentityMac: V3RemoteIdentityCompanion, Equatable, Sendable {
    let identityID: String
    let clientInfo: String
    let userAgent: String

    func validated() throws {
        guard UUID(uuidString: identityID) != nil, Self.isHeader(clientInfo), Self.isHeader(userAgent) else {
            throw V3RemoteIdentityError.invalidRecord
        }
    }
}
// V3_KEPT_REMOTE_IDENTITY_V1
// The last identity Apple let past the opening sign-in request, or one the person copied from their
// own computer. Apple refuses most new identities, so a wrong password or a cancelled code must not
// cost one that passed. It names the Mac the identity was made as, because the identity has to keep
// that one. The saved identity changes only when a sign-in completes.
struct V3KeptRemoteIdentity: V3RemoteIdentityCompanion, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    enum Source: String, Codable, Sendable { case accepted, computer }
    var description: String { "Kept remote identity (redacted)" }
    var debugDescription: String { description }
    let source: Source
    let record: V3RemoteIdentityRecord
    let clientInfo: String
    let userAgent: String

    func validated() throws {
        try record.validated()
        guard record.routeBinding == nil, Self.isHeader(clientInfo), Self.isHeader(userAgent) else {
            throw V3RemoteIdentityError.invalidRecord
        }
    }
}
// No credentials or OTP data: finite mode + private route digest + reset/admission generation.
struct V3RemoteRouteMarker: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    enum Mode: UInt8, Sendable { case local = 0, pendingRemote = 1, readyRemote = 2 }
    let mode: Mode
    let binding: Data
    let generation: String
    var description: String { "Remote provider route (redacted)" }
    var debugDescription: String { description }
    var encoded: Data { Data([mode.rawValue]) + binding + Data(generation.utf8) }
    init(mode: Mode, binding: Data, generation: String = UUID().uuidString) throws {
        guard binding.count == 32, UUID(uuidString: generation)?.uuidString == generation else {
            throw V3RemoteIdentityError.invalidRecord
        }
        self.mode = mode; self.binding = binding; self.generation = generation
    }
    init(data: Data) throws {
        guard data.count == 69, let first = data.first, let mode = Mode(rawValue: first),
              let generation = String(data: data.suffix(36), encoding: .utf8),
              UUID(uuidString: generation)?.uuidString == generation else {
            throw V3RemoteIdentityError.invalidRecord
        }
        self.mode = mode; self.binding = Data(data.dropFirst().prefix(32)); self.generation = generation
    }
}
// V3_REMOTE_IDENTITY_RECORD_CORE_END

// V3_REMOTE_IDENTITY_KEYCHAIN_ADAPTER_BEGIN
fileprivate extension LCEmbeddedSharedKeychain {
    static var remoteIdentityKey: String { "mac-jkcoxson-v1" }
    static var remoteRouteKey: String { "mac-jkcoxson-route-v1" }
    static var keptIdentityKey: String { "mac-jkcoxson-kept-v1" }
    static var savedMacKey: String { "mac-jkcoxson-saved-mac-v1" }
    static func checkedRemoteStorage<T>(_ work: () throws -> T) throws -> T {
        do { return try work() }
        catch let error as V3RemoteIdentityError { throw error }
        catch { throw V3RemoteIdentityError.storageUnverified }
    }
    static func remoteRouteBytes() throws -> Data? {
        try checkedRemoteStorage {
            try withSharedTransaction { try remoteIdentityClient().getData(remoteRouteKey) }
        }
    }
    static func remoteRouteMarker() throws -> V3RemoteRouteMarker? {
        try checkedRemoteStorage {
            try withSharedTransaction {
                let remote = try remoteIdentityClient()
                return try remote.getData(remoteRouteKey).map { try V3RemoteRouteMarker(data: $0) }
            }
        }
    }
    static func setRemoteRouteLocked(_ bytes: Data?, validate: Bool = true, remote: V3PendingCertificateKeychainClient) throws {
        if let bytes {
            if validate { _ = try V3RemoteRouteMarker(data: bytes) }
            try remote.set(bytes, key: remoteRouteKey)
        }
        else { try remote.remove(remoteRouteKey) }
        guard try remote.getData(remoteRouteKey) == bytes else { throw V3RemoteIdentityError.storageUnverified }
    }
    static func remoteIdentityClient() throws -> V3PendingCertificateKeychainClient {
        guard let group = installedGroup, !group.isEmpty, !service.isEmpty else {
            throw V3RemoteIdentityError.storageUnverified
        }
        // Reuse the real Security adapter: non-synchronizing, ThisDeviceOnly, same entitled group.
        return V3PendingCertificateKeychainClient(service: service + ".remote-anisette", accessGroup: group)
    }
    static func remoteIdentityRecord() throws -> V3RemoteIdentityRecord? {
        try checkedRemoteStorage {
            try withSharedTransaction {
                let remote = try remoteIdentityClient()
                return try V3RemoteIdentityRecordIO.read { try remote.getData(remoteIdentityKey) }
            }
        }
    }
    static func remoteCompanion<Item: V3RemoteIdentityCompanion>(_ key: String) throws -> Item? {
        try checkedRemoteStorage {
            try withSharedTransaction {
                let remote = try remoteIdentityClient()
                return try Item.read { try remote.getData(key) }
            }
        }
    }
    static func storeRemoteCompanion<Item: V3RemoteIdentityCompanion>(_ item: Item, as key: String) throws {
        try checkedRemoteStorage {
            try withSharedTransaction {
                let remote = try remoteIdentityClient()
                try item.write(load: { try remote.getData(key) }, save: { try remote.set($0, key: key) })
            }
        }
    }
    // An unreadable spare is worth nothing, so it goes too. Another identity's stays.
    static func forgetKeptRemoteIdentity(_ identityID: String) throws {
        try withSharedTransaction {
            let remote = try remoteIdentityClient()
            if let kept = try? V3KeptRemoteIdentity.read(load: { try remote.getData(keptIdentityKey) }),
               kept.record.identityID != identityID { return }
            try removeCompanionLocked(keptIdentityKey, remote: remote)
        }
    }
    static func removeCompanionLocked(_ key: String, remote: V3PendingCertificateKeychainClient) throws {
        try remote.remove(key)
        guard try remote.getData(key) == nil else { throw V3RemoteIdentityError.storageUnverified }
    }
    static func commitRemoteIdentity(_ next: V3RemoteIdentityRecord, replacing old: V3RemoteIdentityRecord?,
                                     credentials: LCEmbeddedAuthenticationSnapshot, expectedRoute: Data,
                                     rotatingRefused: Bool = false,
                                     client: KeychainAccess.Keychain) throws {
        try withSharedTransaction {
            guard let values = try authenticationValuesLocked(client) else {
                throw V3RemoteIdentityError.stateChanged
            }
            func string(_ key: String) -> String? { values[key].flatMap { String(data: $0, encoding: .utf8) } }
            let current = LCEmbeddedAuthenticationSnapshot(appleIDEmailAddress: string("appleIDEmailAddress"),
                appleIDPassword: string("appleIDPassword"), appleIDAdsid: string("appleIDAdsid"),
                appleIDXcodeToken: string("appleIDXcodeToken"))
            guard current == credentials else { throw V3RemoteIdentityError.stateChanged }
            let expectedBinding = try V3RemoteIdentityRecord.credentialBinding(
                appleID: current.appleIDEmailAddress, dsid: current.appleIDAdsid, token: current.appleIDXcodeToken)
            guard next.routeBinding == expectedBinding else { throw V3RemoteIdentityError.stateChanged }
            let remote = try remoteIdentityClient()
            guard try remote.getData(remoteRouteKey) == expectedRoute else { throw V3RemoteIdentityError.stateChanged }
            let marker = try V3RemoteRouteMarker(data: expectedRoute)
            guard marker.binding == expectedBinding, marker.mode == .pendingRemote || marker.mode == .readyRemote else {
                throw V3RemoteIdentityError.stateChanged
            }
            try V3RemoteIdentityRecordIO.write(next, replacing: old, rotatingRefused: rotatingRefused,
                load: { try remote.getData(remoteIdentityKey) }, save: { try remote.set($0, key: remoteIdentityKey) })
            try setRemoteRouteLocked(try V3RemoteRouteMarker(mode: .readyRemote, binding: expectedBinding,
                generation: marker.generation).encoded, remote: remote)
        }
    }
    static func resetRemoteIdentity() throws {
        try withSharedTransaction {
            let remote = try remoteIdentityClient()
            let oldMarker = try remote.getData(remoteRouteKey).flatMap { try? V3RemoteRouteMarker(data: $0) }
            let resetMarker = try V3RemoteRouteMarker(mode: oldMarker?.mode ?? .pendingRemote,
                binding: oldMarker?.binding ?? Data(repeating: 0, count: 32))
            // Always advance, including missing identity: an already-captured handoff cannot resurrect it.
            try setRemoteRouteLocked(resetMarker.encoded, remote: remote)
            // Starting over means without the spare and the old description as well.
            for key in [keptIdentityKey, savedMacKey] { try removeCompanionLocked(key, remote: remote) }
            guard let old = try remote.getData(remoteIdentityKey) else { return }
            guard try remote.getData(remoteIdentityKey) == old else { throw V3RemoteIdentityError.stateChanged }
            try remote.remove(remoteIdentityKey)
            guard try remote.getData(remoteIdentityKey) == nil else { throw V3RemoteIdentityError.storageUnverified }
        }
    }
}
extension Keychain {
    func remoteIdentityRecord() throws -> V3RemoteIdentityRecord? {
        try LCEmbeddedSharedKeychain.remoteIdentityRecord()
    }
    func keptRemoteIdentity() throws -> V3KeptRemoteIdentity? {
        try LCEmbeddedSharedKeychain.remoteCompanion(LCEmbeddedSharedKeychain.keptIdentityKey)
    }
    func keepRemoteIdentity(_ kept: V3KeptRemoteIdentity) throws {
        try LCEmbeddedSharedKeychain.storeRemoteCompanion(kept, as: LCEmbeddedSharedKeychain.keptIdentityKey)
    }
    func savedIdentityMac() throws -> V3SavedIdentityMac? {
        try LCEmbeddedSharedKeychain.remoteCompanion(LCEmbeddedSharedKeychain.savedMacKey)
    }
    func describeSavedIdentity(_ mac: V3SavedIdentityMac) throws {
        try LCEmbeddedSharedKeychain.storeRemoteCompanion(mac, as: LCEmbeddedSharedKeychain.savedMacKey)
    }
    func forgetKeptRemoteIdentity(_ identityID: String) throws {
        try LCEmbeddedSharedKeychain.checkedRemoteStorage { try LCEmbeddedSharedKeychain.forgetKeptRemoteIdentity(identityID) }
    }
    func commitRemoteIdentity(_ next: V3RemoteIdentityRecord, replacing old: V3RemoteIdentityRecord?,
                              credentials: LCEmbeddedAuthenticationSnapshot, expectedRoute: Data,
                              rotatingRefused: Bool = false) throws {
        try LCEmbeddedSharedKeychain.checkedRemoteStorage {
            try LCEmbeddedSharedKeychain.commitRemoteIdentity(next, replacing: old, credentials: credentials,
                expectedRoute: expectedRoute, rotatingRefused: rotatingRefused, client: keychain)
        }
    }
    func remoteIdentityRouteBytes() throws -> Data? { try LCEmbeddedSharedKeychain.remoteRouteBytes() }
    func remoteIdentityRouteMarker() throws -> V3RemoteRouteMarker? { try LCEmbeddedSharedKeychain.remoteRouteMarker() }
    // Only explicit identity reset may call this. Ordinary signout retains identity and inert route provenance.
    func resetRemoteIdentity() throws {
        try LCEmbeddedSharedKeychain.checkedRemoteStorage { try LCEmbeddedSharedKeychain.resetRemoteIdentity() }
    }
}
// V3_REMOTE_IDENTITY_KEYCHAIN_ADAPTER_END
