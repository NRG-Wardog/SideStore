//
//  AnisetteProvider.swift
//  SideStore
//
//  Created by Magesh K on 8/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import SideSign
import AnisetteKit

enum AnisetteProvider {
    static func fetch(handler: AnisetteServerHandler? = nil) async throws -> ALTAnisetteData {
        if ILoaderRemoteAuthentication.current != nil && OwnedODAAuthentication.current != nil {
            throw OwnedODAAuthenticationError.conflictingRoutes
        }
        // A latched attempt is authoritative, including after revocation: never fall back.
        if let remote = ILoaderRemoteAuthentication.current {
            _ = AuthenticationDiagnosticTrace.current?.beginProviderObservation(.selectedBranch(onDevice: false))
            return try await remote.fetch()
        }
        if let owned = OwnedODAAuthentication.current {
            guard ILoaderRemoteAuthentication.current == nil else { throw OwnedODAAuthenticationError.conflictingRoutes }
            _ = AuthenticationDiagnosticTrace.current?.beginProviderObservation(.selectedBranch(onDevice: true))
            return try await owned.fetch()
        }
        if V3DiagnosticProviderRoute.current == .onDevice ||
            (V3DiagnosticProviderRoute.current == nil && UserDefaults.standard.useOnDeviceAnisette) {
            _ = AuthenticationDiagnosticTrace.current?.beginProviderObservation(.selectedBranch(onDevice: true))
            debugLog("[AnisetteProvider] Fetching anisette via On-Device Anisette (ODA)...")
            return try await OnDeviceAnisetteManager.shared.fetchAnisetteData()
        } else {
            _ = AuthenticationDiagnosticTrace.current?.beginProviderObservation(.selectedBranch(onDevice: false))
            debugLog("[AnisetteProvider] Fetching anisette via remote server...")
            return try await v3LoginStage(.primaryProvider) { try await fetchRemote(handler: handler) }
        }
    }

    private static func fetchRemote(handler: AnisetteServerHandler? = nil) async throws -> ALTAnisetteData {
        let serverUrlStrings = await AnisetteServersManager.shared.getActiveServerURLs()
        let servers = serverUrlStrings.compactMap { URL(string: $0) }
        guard !servers.isEmpty else {
            throw SideSign.AnisetteError.noServersConfigured
        }

        let lastServer = UserDefaults.standard.menuAnisetteURL
        let startIndex = servers.firstIndex(where: { $0.absoluteString == lastServer }) ?? 0

        let diagnostic = V3DiagnosticProviderRoute.current == .remoteServer
        if diagnostic { try Task.checkCancellation() }
        let provider = SideSign.AnisetteDataManager.shared
        // LC_ANISETTE_PAIR_PRECONDITION_V1
        let anisetteSnapshot = try await AnisetteConfigManager.shared.resolveAnisetteSnapshot()
        let existingBlob = anisetteSnapshot.adiBlob
        let identifier = anisetteSnapshot.identifier
        let headerSelection = await AnisetteConfigManager.shared.makeRequestHeaderSelection()
        let headers = headerSelection.headers

        let (anisetteData, newAdiBlob) = try await provider.fetchAnisetteDataWithFailover(
            servers: diagnostic || UserDefaults.standard.disableAnisetteRotation ? [servers[startIndex]] : servers,
            startIndex: diagnostic ? 0 : startIndex,
            identifier: identifier,
            existingAdiBlob: existingBlob,
            headers: headers,
            diagnosticClientInfoSource: headerSelection.clientInfoSource,
            onError: { error in
                if diagnostic { return false }
                if let anisetteError = error as? SideSign.AnisetteError,
                   case .outdatedV1Server(let serverURL, _) = anisetteError {
                    if UserDefaults.standard.defaultServerURL == serverURL.absoluteString {
                        return true
                    }
                    if let handler = handler {
                        let shouldContinue = try await handler.warnOutdatedAnisetteServer()
                        if shouldContinue {
                            UserDefaults.standard.defaultServerURL = serverURL.absoluteString
                        }
                        return shouldContinue
                    }
                }
                return false
            },
            onSuccess: { successfulServer in
                guard !diagnostic else { return }
                UserDefaults.standard.menuAnisetteURL = successfulServer.absoluteString
                debugLog("[AnisetteProvider] Successfully fetched Anisette data.")
            }
        )

        if diagnostic { try Task.checkCancellation() }
        if let freshBlob = newAdiBlob {
            try await AnisetteConfigManager.shared.commitAnisetteBlob(freshBlob, snapshot: anisetteSnapshot)
        } else {
            LoginDiagnosticTrace.current?.skip(.freshBlobCommit, reason: .notRequired)
        }
        LoginDiagnosticTrace.current?.skip(.recovery, reason: .notRequired)

        return anisetteData
    }
}

// V3_REMOTE_IDENTITY_RUNTIME_BEGIN
struct V3RemoteIdentityHandoff: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    var description: String { "Remote identity handoff (redacted)" }
    var debugDescription: String { description }
    let previous: V3RemoteIdentityRecord?
    let identityID: String
    let state: ILoaderRemoteState
    let routeMarker: Data
    var rotatesRefused = false
}

// A manual attempt may advance only its own synchronous verified credential/session transitions.
// Other account changes revoke it; adopting a stamp never revives an invalidated context.
final class V3RemoteAttemptAuthorization: @unchecked Sendable {
    private let lock = NSLock()
    private let previous: V3RemoteIdentityRecord?
    private var stamp: String
    private var credentials: LCEmbeddedAuthenticationSnapshot?
    private var marker: Data?
    private var valid = true
    init(previous: V3RemoteIdentityRecord?) throws {
        self.previous = previous
        let auth = AuthManager.shared
        stamp = auth.v3IdentityStamp
        credentials = try Keychain.shared.authenticationSnapshot()
        marker = try Keychain.shared.remoteIdentityRouteBytes()
        guard auth.v3IdentityIsStable, auth.v3IdentityStamp == stamp else { throw V3RemoteIdentityError.stateChanged }
    }
    func isAuthorized() -> Bool {
        let expected = lock.withLock { (valid, stamp, credentials, marker) }
        let auth = AuthManager.shared
        guard expected.0, auth.v3IdentityIsStable, auth.v3IdentityStamp == expected.1 else { return false }
        do {
            return try Keychain.shared.authenticationSnapshot() == expected.2 &&
                Keychain.shared.remoteIdentityRouteBytes() == expected.3 &&
                Keychain.shared.remoteIdentityRecord() == previous
        } catch { return false }
    }
    func handoffRoute() throws -> Data {
        guard let route = lock.withLock({ valid ? marker : nil }) else { throw V3RemoteIdentityError.stateChanged }
        return route
    }
    func adoptOwnedTransition(appleID: String, dsid: String, token: String) {
        do {
            let auth = AuthManager.shared
            let nextStamp = auth.v3IdentityStamp
            let nextCredentials = try Keychain.shared.authenticationSnapshot()
            let nextMarker = try Keychain.shared.remoteIdentityRouteMarker()
            let expectedBinding = try V3RemoteIdentityRecord.credentialBinding(appleID: appleID, dsid: dsid, token: token)
            guard auth.v3IdentityIsStable, auth.v3IdentityStamp == nextStamp,
                  let nextCredentials, try V3RemoteIdentityContinuity.binding(nextCredentials) == expectedBinding,
                  nextMarker?.binding == expectedBinding, nextMarker?.mode != .local,
                  try Keychain.shared.remoteIdentityRecord() == previous else { throw V3RemoteIdentityError.stateChanged }
            lock.withLock { stamp = nextStamp; credentials = nextCredentials; marker = nextMarker?.encoded }
        } catch { lock.withLock { valid = false } }
    }
}

// V3_REMOTE_IDENTITY_RETRY_V1
// Owner decision, 2026-12-25. Apple refuses most new Remote Mac identities at the
// opening sign-in request (-29004), before it looks at the account, and never changes
// its answer for one identity. A sign-in the person started therefore tries the next
// new identity by itself, on the same server, within these fixed bounds. On 2026-12-26
// Apple refused 31 of 32 (cartouche-app/Cartouche#606): sixty tries then fail one time in
// seven, two hundred fewer than one time in a hundred. The search stops at the first one
// Apple accepts, after about thirty on average. New identities are made a few at a time,
// because making one takes seconds; Apple's sign-in is still asked about one after the
// other. The server failing twice for everything underway ends the search. An answer that
// never arrives says nothing about the identity, so the same one is asked about again:
// three times in all.
struct V3RemoteIdentityRetryBudget {
    static let maximumIdentities = 200
    static let maximumDuration: TimeInterval = 300
    static let preparedAhead = 4
    static let maximumServerFailures = 2 * preparedAhead
    static let maximumLostAnswers = 3
    private(set) var identities = 1
    private(set) var lostAnswers = 0
    private let startedAt: TimeInterval
    init(startedAt: TimeInterval) { self.startedAt = startedAt }
    private func hasTime(at now: TimeInterval) -> Bool {
        now.isFinite && now >= startedAt && now - startedAt < Self.maximumDuration
    }
    mutating func admitAnother(at now: TimeInterval) -> Bool {
        guard identities < Self.maximumIdentities, hasTime(at: now) else { return false }
        identities += 1
        lostAnswers = 0
        return true
    }
    mutating func admitRepeat(at now: TimeInterval) -> Bool {
        lostAnswers += 1
        return lostAnswers < Self.maximumLostAnswers && hasTime(at: now)
    }
    // Never more at once than there are tries left.
    var wantedAhead: Int { min(Self.preparedAhead, Self.maximumIdentities - identities + 1) }
}

// One new identity, made while Apple still answers about another one. It has not been used
// for a sign-in and holds no account data. Unless an attempt takes it, it is simply dropped.
struct V3PreparedRemoteIdentity: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    // Its sign-in headers carry a one-time password. Later than this they are asked for again.
    static let headersLifetime: TimeInterval = 10
    var description: String { "Prepared remote identity (redacted)" }
    var debugDescription: String { description }
    let state: ILoaderRemoteState
    let headers: ALTAnisetteData
    let madeAt: TimeInterval
    static func make(profile: ILoaderRemoteProfile?) async throws -> V3PreparedRemoteIdentity {
        let client = ILoaderRemoteAnisetteClient(endpoint: .macJkcoxson,
            acquisitionTimeoutNanoseconds: 30_000_000_000, profile: profile)
        defer { client.invalidate() }
        let made = try await client.fetch(state: ILoaderRemoteState(profile: try await client.fetchProfile()), sim: nil)
        return V3PreparedRemoteIdentity(state: made.1, headers: made.0, madeAt: ProcessInfo.processInfo.systemUptime)
    }
}

final class V3RemoteAnisetteAttempt: @unchecked Sendable {
    // Which identity this attempt signs in with. Any other than the saved one replaces the
    // saved one, but only after it has completed the sign-in.
    enum Identity: Sendable {
        case saved(ILoaderRemoteProfile?) // Or a new one, made on first use, when none is saved.
        case kept(V3KeptRemoteIdentity)
        case prepared(V3PreparedRemoteIdentity)
    }
    enum Origin: String, Sendable { case saved, kept, computer, new }
    var isSpare: Bool { origin == .kept || origin == .computer }
    let previous: V3RemoteIdentityRecord?
    let identityID: String
    let origin: Origin
    let context: ILoaderRemoteAuthenticationContext
    let authorization: V3RemoteAttemptAuthorization?
    private let registrationID: String?
    private let mayProvision: Bool
    private var rotatesRefused: Bool { previous != nil && previous?.identityID != identityID }
    init(record: V3RemoteIdentityRecord?, using identity: Identity = .saved(nil), mayProvision: Bool = true,
         authorization: V3RemoteAttemptAuthorization? = nil,
         isAuthorized: @escaping @Sendable () -> Bool = { true }) throws {
        try record?.validated()
        previous = record
        self.authorization = authorization
        self.mayProvision = mayProvision
        let source: ILoaderAttemptAnisetteSource
        switch identity {
        case .saved(let profile):
            identityID = record?.identityID ?? UUID().uuidString
            origin = record == nil ? .new : .saved
            source = ILoaderAttemptAnisetteSource(record: record, profile: profile, mayProvision: mayProvision)
        case .kept(let kept):
            try kept.validated()
            identityID = kept.record.identityID
            origin = kept.source == .computer ? .computer : .kept
            source = ILoaderAttemptAnisetteSource(record: kept.record, profile: try kept.madeAs(), mayProvision: false)
        case .prepared(let prepared):
            identityID = UUID().uuidString
            origin = .new
            source = ILoaderAttemptAnisetteSource(prepared: prepared)
        }
        context = ILoaderRemoteAuthenticationContext(endpoint: .macJkcoxson,
            canceller: { source.invalidate() },
            isAuthorized: { (authorization?.isAuthorized() ?? true) && isAuthorized() },
            stateSnapshot: { try await source.snapshot() },
            fetcher: { sim in try await source.fetch(sim: sim) })
        registrationID = authorization == nil ? nil : UUID().uuidString
        if let registrationID { V3RemoteRequestLeases.registerManual(context, id: registrationID) }
    }
    deinit { if let registrationID { V3RemoteRequestLeases.removeManual(registrationID) } }
    func handoff() async throws -> V3RemoteIdentityHandoff {
        let state = try await context.identityState()
        guard let authorization else { throw V3RemoteIdentityError.stateChanged }
        let marker = try authorization.handoffRoute()
        try context.checkActive()
        return V3RemoteIdentityHandoff(previous: previous, identityID: identityID, state: state, routeMarker: marker,
                                       rotatesRefused: rotatesRefused)
    }
    // The refused identity ends here. Nothing saved changes: a saved identity is replaced
    // only when the other one has completed this sign-in. The account authorization captured
    // at the start stays in force, so any other account change still revokes the attempt.
    // Refresh and continuation attempts may not provision and cannot come this way.
    func replaced(by identity: Identity) throws -> V3RemoteAnisetteAttempt {
        guard mayProvision, let authorization else { throw V3RemoteIdentityError.manualSignInRequired }
        try context.checkActive()
        let next = try V3RemoteAnisetteAttempt(record: previous, using: identity, authorization: authorization)
        context.invalidate()
        return next
    }
}

func makeILoaderRemoteAuthenticationContext() throws -> ILoaderRemoteAuthenticationContext {
    try V3RemoteIdentityContinuity.manualAttempt().context
}

extension V3KeptRemoteIdentity {
    func madeAs() throws -> ILoaderRemoteProfile {
        try ILoaderRemoteProfile.describing(clientInfo: clientInfo, userAgent: userAgent, endpoint: .macJkcoxson)
    }
}

enum V3RemoteIdentityContinuity {
    static func binding(_ credentials: LCEmbeddedAuthenticationSnapshot) throws -> Data {
        try V3RemoteIdentityRecord.credentialBinding(appleID: credentials.appleIDEmailAddress,
            dsid: credentials.appleIDAdsid, token: credentials.appleIDXcodeToken)
    }
    static func manualAttempt() throws -> V3RemoteAnisetteAttempt {
        let previous = try Keychain.shared.remoteIdentityRecord()
        let authorization = try V3RemoteAttemptAuthorization(previous: previous)
        // The spare goes first: Apple let it past the opening request after it refused the saved
        // one, or the person has just brought it here.
        if let kept = keptIdentity(), kept.record.identityID != previous?.identityID, !sitsOut(kept.record.identityID) {
            return try V3RemoteAnisetteAttempt(record: previous, using: .kept(kept), authorization: authorization)
        }
        return try V3RemoteAnisetteAttempt(record: previous, using: .saved(profile(of: previous)),
            authorization: authorization)
    }
    // A spare that cannot be read or described never stands in the way of the saved identity.
    static func keptIdentity() -> V3KeptRemoteIdentity? {
        guard let kept = (try? Keychain.shared.keptRemoteIdentity()) ?? nil, (try? kept.madeAs()) != nil else { return nil }
        return kept
    }
    // The Mac a saved identity signed in as. Nil when an older build saved it: the server's own
    // current answer is used then, as before.
    static func profile(of record: V3RemoteIdentityRecord?) -> ILoaderRemoteProfile? {
        guard let record, let mac = (try? Keychain.shared.savedIdentityMac()) ?? nil,
              mac.identityID == record.identityID else { return nil }
        return try? .describing(clientInfo: mac.clientInfo, userAgent: mac.userAgent, endpoint: .macJkcoxson)
    }
    // A sign-in is not repeated after its password proof. When a spare failed there and nobody said
    // why, the next sign-in goes without it and the one after that starts with it again. So a spare
    // at fault never bars the way for good, and one that was not at fault is not lost.
    private static let turn = NSLock()
    private static var sittingOut: String?
    static func sitOutOnce(_ attempt: V3RemoteAnisetteAttempt) { turn.withLock { sittingOut = attempt.identityID } }
    private static func sitsOut(_ identityID: String) -> Bool {
        turn.withLock {
            defer { sittingOut = nil }
            return sittingOut == identityID
        }
    }
    static func keep(_ spare: V3KeptRemoteIdentity) throws {
        try Keychain.shared.keepRemoteIdentity(spare)
        turn.withLock { sittingOut = nil }
    }
    // V3_KEPT_REMOTE_IDENTITY_V1: Apple has just let a new identity past the opening request.
    // The person may still mistype the password or give up on the code; the next sign-in then
    // starts from this one. Failing to keep it does not fail the sign-in.
    static func keepAccepted(_ attempt: V3RemoteAnisetteAttempt) async {
        guard attempt.origin == .new, let state = try? await attempt.context.identityState(),
              let blob = state.adiPB else { return }
        let record = V3RemoteIdentityRecord(schemaVersion: 1, identityID: attempt.identityID,
            endpoint: state.profile.endpoint.rawValue, identity: state.identity, adiPB: blob, routeBinding: nil)
        try? keep(V3KeptRemoteIdentity(source: .accepted, record: record,
            clientInfo: state.profile.clientInfo, userAgent: state.profile.userAgent))
    }
    // Apple or the server turned the spare away for good. The saved identity is not touched.
    static func dropKept(_ attempt: V3RemoteAnisetteAttempt) {
        guard attempt.isSpare else { return }
        try? Keychain.shared.forgetKeptRemoteIdentity(attempt.identityID)
    }
    static func admittedRecord() throws -> V3RemoteIdentityRecord? {
        guard let marker = try Keychain.shared.remoteIdentityRouteMarker() else {
            // Delivered temporary-remote and native tokens have no reliable route provenance.
            // An existing local pair does not prove which provider issued those tokens.
            if try Keychain.shared.authenticationSnapshot()?.hasTokenCredentials == true {
                throw V3RemoteIdentityError.manualSignInRequired
            }
            if try Keychain.shared.remoteIdentityRecord()?.routeBinding != nil {
                throw V3RemoteIdentityError.manualSignInRequired
            }
            return nil
        }
        guard let credentials = try Keychain.shared.authenticationSnapshot(),
              marker.binding == (try binding(credentials)) else { throw V3RemoteIdentityError.manualSignInRequired }
        if marker.mode == .local { return nil }
        guard marker.mode == .readyRemote, let record = try Keychain.shared.remoteIdentityRecord(),
              record.routeBinding == marker.binding else { throw V3RemoteIdentityError.manualSignInRequired }
        return record
    }
    static func continuationAttempt() throws -> V3RemoteAnisetteAttempt? {
        guard let record = try admittedRecord() else { return nil }
        return try V3RemoteAnisetteAttempt(record: record, using: .saved(profile(of: record)), mayProvision: false,
            authorization: V3RemoteAttemptAuthorization(previous: record))
    }
    static func commit(_ handoff: V3RemoteIdentityHandoff?, credentials: LCEmbeddedAuthenticationSnapshot) throws {
        guard let handoff else { return } // Local route was recorded atomically with its verified credentials.
        guard handoff.state.profile.endpoint == .macJkcoxson,
              let blob = handoff.state.adiPB else { throw V3RemoteIdentityError.invalidRecord }
        let record = V3RemoteIdentityRecord(schemaVersion: 1, identityID: handoff.identityID,
            endpoint: handoff.state.profile.endpoint.rawValue, identity: handoff.state.identity,
            adiPB: blob, routeBinding: try binding(credentials))
        try Keychain.shared.commitRemoteIdentity(record, replacing: handoff.previous, credentials: credentials,
            expectedRoute: handoff.routeMarker, rotatingRefused: handoff.rotatesRefused)
        // The sign-in is complete, whatever becomes of these two. Without its description the
        // identity is used as the server's current Mac, as before. A spare that is saved is no spare.
        try? Keychain.shared.describeSavedIdentity(V3SavedIdentityMac(identityID: record.identityID,
            clientInfo: handoff.state.profile.clientInfo, userAgent: handoff.state.profile.userAgent))
        try? Keychain.shared.forgetKeptRemoteIdentity(record.identityID)
    }
    static func resetExplicitly() throws {
        AuthManager.shared.v3BeginIdentityTransition()
        defer { AuthManager.shared.v3CompleteIdentityTransition() }
        V3RemoteRequestLeases.invalidateManualAttempts()
        try Keychain.shared.resetRemoteIdentity()
    }
}

// V3_REMOTE_REQUEST_LEASES_BEGIN
// A nil remote context is still an admitted local route. Retain its exact owner through queues.
final class V3RemoteRequestAdmission: @unchecked Sendable {
    let context: ILoaderRemoteAuthenticationContext?
    let ownedODAContext: OwnedODAAuthenticationContext?
    let stamp: String
    private let credentials: LCEmbeddedAuthenticationSnapshot?
    private let marker: Data?
    private let ownedLease: V3RemoteRequestLease?
    init(id: String) throws {
        try V3RemoteRequestLeases.admitted?.check()
        let auth = AuthManager.shared
        stamp = auth.v3IdentityStamp
        credentials = try Keychain.shared.authenticationSnapshot()
        marker = try Keychain.shared.remoteIdentityRouteBytes()
        ownedODAContext = OwnedODAAuthentication.current
        guard ownedODAContext == nil || ILoaderRemoteAuthentication.current == nil else {
            throw OwnedODAAuthenticationError.conflictingRoutes
        }
        ownedLease = ILoaderRemoteAuthentication.current == nil && ownedODAContext == nil ? try V3RemoteRequestLeases.makeLease(id: id) : nil
        context = ILoaderRemoteAuthentication.current ?? ownedLease?.context
        try check()
    }
    func close() { ownedLease?.close() }
    func check() throws {
        try Task.checkCancellation()
        let auth = AuthManager.shared
        guard auth.v3IdentityIsStable, auth.v3IdentityStamp == stamp,
              try Keychain.shared.authenticationSnapshot() == credentials,
              try Keychain.shared.remoteIdentityRouteBytes() == marker else { throw V3RemoteIdentityError.stateChanged }
        try ownedODAContext?.checkActive()
        do { try context?.checkActive() }
        catch is CancellationError { throw CancellationError() }
        catch ILoaderRemoteError.consentRequired { throw V3RemoteIdentityError.stateChanged }
    }
    func withScope<T>(_ operation: () async throws -> T) async throws -> T {
        try check()
        do {
            return try await withTaskCancellationHandler {
                try await V3RemoteRequestLeases.$admitted.withValue(self) {
                    try await ILoaderRemoteAuthentication.$current.withValue(context) {
                        try await OwnedODAAuthentication.$current.withValue(ownedODAContext) {
                            try check()
                            let result = try await operation()
                            try check()
                            return result
                        }
                    }
                }
            } onCancel: { self.context?.invalidate(); self.ownedODAContext?.invalidate() }
        } catch ILoaderRemoteError.consentRequired {
            if Task.isCancelled { throw CancellationError() }
            throw V3RemoteIdentityError.stateChanged
        }
    }
}
final class V3RemoteRequestLease: @unchecked Sendable {
    let id: String
    let context: ILoaderRemoteAuthenticationContext
    init(id: String, context: ILoaderRemoteAuthenticationContext) { self.id = id; self.context = context }
    func close() { V3RemoteRequestLeases.close(id, expected: context) }
    deinit { close() }
}
// Leases use existing account authorization, including configured background refresh. They do not
// start a scheduler, choose a new provider, provision a new identity, or extend a cancelled context.
enum V3RemoteRequestLeases {
    @TaskLocal static var admitted: V3RemoteRequestAdmission?
    static func capture(id: String = UUID().uuidString) throws -> V3RemoteRequestAdmission {
        try V3RemoteRequestAdmission(id: id)
    }
    private static let lock = NSLock()
    private static var active: [String: ILoaderRemoteAuthenticationContext] = [:]
    private static var manual: [String: ILoaderRemoteAuthenticationContext] = [:]
    static func registerManual(_ context: ILoaderRemoteAuthenticationContext, id: String) {
        lock.withLock { manual[id] = context }
    }
    static func removeManual(_ id: String) { _ = lock.withLock { manual.removeValue(forKey: id) } }
    static func invalidateManualAttempts() {
        let contexts = lock.withLock { () -> [ILoaderRemoteAuthenticationContext] in
            let result = Array(manual.values); manual.removeAll(); return result
        }
        contexts.forEach { $0.invalidate() }
    }
    static func close(_ id: String, expected: ILoaderRemoteAuthenticationContext) {
        lock.withLock { if active[id] === expected { active.removeValue(forKey: id) } }
        expected.invalidate()
    }
    static func invalidate(_ id: String) {
        let context = lock.withLock { active.removeValue(forKey: id) }
        context?.invalidate()
    }
    static func invalidateAll() {
        let contexts = lock.withLock { () -> [ILoaderRemoteAuthenticationContext] in
            let result = Array(active.values); active.removeAll(); return result
        }
        contexts.forEach { $0.invalidate() }
    }
    static func coalescerKey(_ key: String) -> String {
        let remoteKey = ILoaderRemoteAuthentication.current.map { key + ".remoteLease.\(ObjectIdentifier($0))" } ?? key
        return OwnedODAAuthentication.current.map { remoteKey + ".ownedODA.\(ObjectIdentifier($0))" } ?? remoteKey
    }
    static func coalesce<T: Sendable>(key: String,
        operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let admission = try admitted ?? capture()
        let scopedKey = admission.context.map { key + ".remoteLease.\(ObjectIdentifier($0))" } ?? key
        let ownedKey = admission.ownedODAContext.map { scopedKey + ".ownedODA.\(ObjectIdentifier($0))" } ?? scopedKey
        let key = ownedKey + ".identity." + admission.stamp
        let result = try await TaskChainCoalescer.shared.coalesce(key: key) {
            try await admission.withScope(operation)
        }
        try admission.check()
        return result
    }
    static func makeLease(id: String = UUID().uuidString) throws -> V3RemoteRequestLease? {
        let auth = AuthManager.shared
        let stamp = auth.v3IdentityStamp
        guard auth.v3IdentityIsStable else { throw V3RemoteIdentityError.stateChanged }
        guard let record = try V3RemoteIdentityContinuity.admittedRecord() else { return nil }
        guard let credentials = try Keychain.shared.authenticationSnapshot(),
              auth.v3IdentityIsStable, auth.v3IdentityStamp == stamp,
              record.routeBinding == (try V3RemoteIdentityContinuity.binding(credentials)) else {
            throw V3RemoteIdentityError.manualSignInRequired
        }
        let marker = try Keychain.shared.remoteIdentityRouteMarker()
        let profile = V3RemoteIdentityContinuity.profile(of: record)
        let attempt = try V3RemoteAnisetteAttempt(record: record, using: .saved(profile), mayProvision: false, isAuthorized: {
            guard auth.v3IdentityIsStable, auth.v3IdentityStamp == stamp else { return false }
            do {
                return try Keychain.shared.authenticationSnapshot() == credentials &&
                    Keychain.shared.remoteIdentityRecord() == record &&
                    Keychain.shared.remoteIdentityRouteMarker() == marker
            } catch { return false }
        })
        let context = attempt.context
        try context.checkActive()
        try lock.withLock {
            guard active[id] == nil else { throw V3RemoteIdentityError.stateChanged }
            active[id] = context
        }
        return V3RemoteRequestLease(id: id, context: context)
    }
    static func withAuthorizedRoute<T>(id: String = UUID().uuidString,
                                       operation: () async throws -> T) async throws -> T {
        let admission = try admitted ?? capture(id: id)
        return try await admission.withScope(operation)
    }
}
// V3_REMOTE_REQUEST_LEASES_END
// V3_REMOTE_IDENTITY_RUNTIME_END

private actor ILoaderAttemptAnisetteSource {
    private nonisolated let client: ILoaderRemoteAnisetteClient
    private let record: V3RemoteIdentityRecord?
    private let mayProvision: Bool
    private var prepared: V3PreparedRemoteIdentity?
    private var state: ILoaderRemoteState?
    private var fetching = false

    init(record: V3RemoteIdentityRecord?, profile: ILoaderRemoteProfile?, mayProvision: Bool) {
        self.record = record; self.mayProvision = mayProvision
        client = ILoaderRemoteAnisetteClient(endpoint: .macJkcoxson, profile: profile)
    }
    init(prepared: V3PreparedRemoteIdentity) {
        record = nil; mayProvision = false
        self.prepared = prepared; state = prepared.state
        client = ILoaderRemoteAnisetteClient(endpoint: .macJkcoxson, profile: prepared.state.profile)
    }
    nonisolated func invalidate() { client.invalidate() }
    func snapshot() throws -> ILoaderRemoteState {
        guard !fetching, let state, state.adiPB != nil else { throw ILoaderRemoteError.invalidState }
        return state
    }
    func fetch(sim: String?) async throws -> ALTAnisetteData {
        try await v3LoginStage(.primaryProvider) { try await self.fetchCore(sim: sim) }
    }
    private func fetchCore(sim: String?) async throws -> ALTAnisetteData {
        guard !fetching else { throw SideSign.AnisetteError.providerNotReady("An acquisition is already in progress.") }
        fetching = true
        defer { fetching = false }
        try Task.checkCancellation()
        if let ready = prepared {
            prepared = nil
            let age = ProcessInfo.processInfo.systemUptime - ready.madeAt
            if sim == nil, age >= 0, age < V3PreparedRemoteIdentity.headersLifetime { return ready.headers }
        }
        if state == nil {
            let profile = try await client.fetchProfile()
            try Task.checkCancellation()
            if let record {
                guard profile.endpoint.rawValue == record.endpoint else { throw ILoaderRemoteError.invalidProvider }
                state = try ILoaderRemoteState(restoring: profile, identity: record.identity, adiPB: record.adiPB)
            } else {
                guard mayProvision else { throw V3RemoteIdentityError.manualSignInRequired }
                state = ILoaderRemoteState(profile: profile)
            }
        }
        guard let current = state else { throw ILoaderRemoteError.invalidState }
        let (data, updated) = try await client.fetch(state: current, sim: sim)
        try Task.checkCancellation()
        state = updated
        return data
    }
}

// V3_OWNED_ODA_AUTHENTICATION_BEGIN
// Native header generation is request-owned and blob bytes stay staged until
// this operation successfully reserves and commits its verified credential route.
final class V3OwnedODAAttempt: @unchecked Sendable {
    let context: OwnedODAAuthenticationContext
    private let snapshot: LCEmbeddedAnisetteSnapshot

    init(configuredSource: String, isAuthorized: @escaping @Sendable () -> Bool) async throws {
        guard isAuthorized() else { throw OwnedODAAuthenticationError.revoked }
        let usesBuiltInSource = configuredSource.isEmpty ||
            configuredSource == AnisetteServersManager.defaultSource
        let source: OwnedODALibrarySource
        if usesBuiltInSource {
            guard let base = OnDeviceAnisetteManager.shared.baseAnisetteDirectory else {
                throw OwnedODAAuthenticationError.conflictingRoutes
            }
            source = .verifiedAppleMusic(baseDirectory: base)
        } else {
            guard let url = URL(string: configuredSource) else {
                throw SideSign.AnisetteError.invalidURL
            }
            source = .customMetadata(sourceURL: url, fallbackURL: AppConstants.Anisette.defaultODAMetadataURL)
        }
        let snapshot = try await AnisetteConfigManager.shared.resolveAnisetteSnapshot()
        let selection = await AnisetteConfigManager.shared.makeRequestHeaderSelection(forOnDeviceAndroid: true)
        try Task.checkCancellation()
        guard isAuthorized() else { throw OwnedODAAuthenticationError.revoked }
        self.snapshot = snapshot
        context = OwnedODAAuthenticationContext.onDevice(source: source,
            scratchParent: FileManager.default.temporaryDirectory, identifier: snapshot.identifier,
            existingBlob: snapshot.adiBlob, headers: selection.headers, isAuthorized: isAuthorized)
    }

    // Synchronously gates verified credential/session publication under the caller's
    // reserved identity transition. Keychain separately CAS-checks
    // the exact captured identifier/blob pair; no stale or other-account blob wins.
    func commitStagedBlob(_ blob: Data?, reservedStamp: String,
                          isCancelled: () -> Bool, commitCredentials: () throws -> Void,
                          installSession: () -> Void) throws {
        try context.commitStagedBlob(blob) { value in
            guard try AuthManager.shared.v3CommitDuringOwnedODAIdentityTransition(reservedStamp, commit: {
                guard !isCancelled() else { throw CancellationError() }
                try commitCredentials()
                if let value { try Keychain.shared.commitAnisetteBlob(value, snapshot: snapshot) }
                installSession()
            }) else { throw OwnedODAAuthenticationError.revoked }
        }
    }
}
// V3_OWNED_ODA_AUTHENTICATION_END
