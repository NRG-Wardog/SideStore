// V3_CERTIFICATE_SERIAL_LOG_REDACTION_V1: certificate serials are password-equivalent and never logged.
//
//  SignInOperation.swift
//  SideStore
//
//  Created by Magesh K on 7/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

@preconcurrency import UIKit
import Foundation
import CoreData
import SideSign
import AnisetteKit
import Minimuxer
import MinimuxerCommon

// CoreData/SideSign objects remain confined to the existing sign-in operation.
// This box only transfers the completed value out of its joined timeout group.
private struct V3DiagnosticSignInValue: @unchecked Sendable {
    let account: ALTAccount
    let session: ALTAppleAPISession
}

struct SignInResult {
    let team: ALTTeam
    let certificate: ALTCertificate?
    let session: ALTAppleAPISession
    var v3RemoteIdentityHandoff: V3RemoteIdentityHandoff? = nil
}

final class SignInOperation: BaseStandaloneOperation<StandaloneOperationContext, SignInResult>, @unchecked Sendable {
    
    // Own the trace across queued execution; unstructured operation tasks do not inherit callers.
    let loginDiagnosticTrace = LoginDiagnosticTrace.current ?? LoginDiagnosticTrace()
    let authenticationDiagnosticTrace = AuthenticationDiagnosticTrace.current ?? AuthenticationDiagnosticTrace()

    private var appleIDEmailAddress: String?
    private var requiresPostAuthFlow = false
    private var portalCertificates: [ALTX509Certificate]?
    private let v3RemoteAnisetteSelection: (@MainActor @Sendable () throws -> Bool)?
    private let v3RemoteAnisetteLock = NSLock()
    private var v3RemoteAnisetteContext: ILoaderRemoteAuthenticationContext?
    private var v3RemoteAnisetteAttempt: V3RemoteAnisetteAttempt?
    private var v3AnisetteRouteResolved = false
    private var v3DiagnosticAttemptClock: V3DiagnosticAttemptClock?
    private var v3DiagnosticIdentityStamp: String?
    private var v3DiagnosticCommittedIdentityStamp: String?
    private var v3DiagnosticProvider: V3DiagnosticProvider?
    private var v3OwnedODAAttempt: V3OwnedODAAttempt?
    private var v3OwnedODAIdentityStamp: String?
    private var v3OwnedODASource: String?

    private func v3OwnedODAContextSnapshot() -> OwnedODAAuthenticationContext? {
        v3RemoteAnisetteLock.withLock { v3OwnedODAAttempt?.context }
    }
    private func v3OwnedODASourceUnchanged() -> Bool {
        guard let captured = v3RemoteAnisetteLock.withLock({ v3OwnedODASource }) else { return false }
        return V3OwnedODASourceEligibility.selectionMatches(captured: captured,
            current: UserDefaults.standard.menuAnisetteList)
    }
    private func v3OwnedODAIsAuthorized() -> Bool {
        let stamp = v3RemoteAnisetteLock.withLock { v3OwnedODAIdentityStamp }
        return !isCancelled && v3OwnedODASourceUnchanged() && AuthManager.shared.v3IdentityIsStable &&
            stamp != nil && stamp == AuthManager.shared.v3IdentityStamp
    }
    private func v3PrepareOwnedODA(identityStamp: String, configuredSource: String) async throws {
        v3RemoteAnisetteLock.withLock { v3OwnedODAIdentityStamp = identityStamp; v3OwnedODASource = configuredSource }
        let attempt = try await V3OwnedODAAttempt(configuredSource: configuredSource, isAuthorized: { [weak self] in
            self?.v3OwnedODAIsAuthorized() == true
        })
        v3RemoteAnisetteLock.withLock { v3OwnedODAAttempt = attempt }
        if isCancelled || Task.isCancelled || !v3OwnedODAIsAuthorized() {
            attempt.context.invalidate()
            await attempt.context.finish()
            throw CancellationError()
        }
    }
    private func v3WithOwnedODA<T>(_ body: () async throws -> T) async rethrows -> T {
        try await OwnedODAAuthentication.$current.withValue(v3OwnedODAContextSnapshot(), operation: body)
    }
    
    let signInHandler: SignInHandler
    let anisetteServerHandler: AnisetteServerHandler
    let skipDeviceRegistration: Bool
    let skipCertificateProvisioning: Bool
    let skipResign: Bool
    let skipHowTos: Bool
    // V3_PROVISIONING_RETRY_BYPASSES_CACHED_SIGNIN_V1
    let v3ForceProvisioningRetry: Bool
    // V3_PROVISIONING_REAUTHENTICATION_V1
    let v3RequireFullProvisioning: Bool
    let v3FinishPendingCertificateActivation: Bool
    // V3_EXPLICIT_SIGNIN_CREDENTIALS_V1: manual sign-in never replays saved credentials.
    let v3RequireInteractiveCredentials: Bool
    let v3ReauthenticateAppleID: String?
    let v3ReauthenticationIdentityStamp: String?
    private(set) var v3DidCompleteProvisioning = false
    private(set) var v3DidDeferDeviceSetup = false

    init(
        context: StandaloneOperationContext,
        signInHandler: SignInHandler,
        anisetteServerHandler: AnisetteServerHandler,
        skipDeviceRegistration: Bool = false,
        skipCertificateProvisioning: Bool = false,
        skipResign: Bool = false,
        skipHowTos: Bool = false,
        v3ForceProvisioningRetry: Bool = false,
        v3RequireFullProvisioning: Bool = false,
        v3FinishPendingCertificateActivation: Bool = false,
        v3RequireInteractiveCredentials: Bool = false,
        v3ReauthenticateAppleID: String? = nil,
        v3ReauthenticationIdentityStamp: String? = nil,
        v3RemoteAnisetteSelection: (@MainActor @Sendable () throws -> Bool)? = nil
    ) throws {
        guard !v3FinishPendingCertificateActivation || v3RequireFullProvisioning else {
            throw V3PendingCertificateCreationError.pending
        }
        self.signInHandler = signInHandler
        self.anisetteServerHandler = anisetteServerHandler
        self.skipDeviceRegistration = skipDeviceRegistration
        self.skipCertificateProvisioning = skipCertificateProvisioning
        self.skipResign = skipResign
        self.skipHowTos = skipHowTos
        self.v3ForceProvisioningRetry = v3ForceProvisioningRetry
        self.v3RequireFullProvisioning = v3RequireFullProvisioning
        self.v3FinishPendingCertificateActivation = v3FinishPendingCertificateActivation
        self.v3RequireInteractiveCredentials = v3RequireInteractiveCredentials
        self.v3ReauthenticateAppleID = v3ReauthenticateAppleID
        self.v3ReauthenticationIdentityStamp = v3ReauthenticationIdentityStamp
        self.v3RemoteAnisetteSelection = v3RemoteAnisetteSelection

        try super.init(context: context)
        if !v3RequireInteractiveCredentials || v3ReauthenticateAppleID != nil || v3ForceProvisioningRetry {
            let attempt = try V3RemoteIdentityContinuity.continuationAttempt()
            self.v3RemoteAnisetteAttempt = attempt
            self.v3RemoteAnisetteContext = attempt?.context
        }
        self.debugLog("""
        [SignInOperation] Initialized with options:
          • skipDeviceRegistration: \(skipDeviceRegistration)
          • skipCertificateProvisioning: \(skipCertificateProvisioning)
        """)
    }

    private func getAnisetteData() async throws -> ALTAnisetteData {
        // V3_AUTHENTICATION_PHASE_EVIDENCE_V1
        try await v3LoginStage(.anisetteFetch) {
            try await v3AuthenticationPhase(.anisetteFetch) {
                if let remote = self.v3RemoteContextSnapshot() {
                    _ = AuthenticationDiagnosticTrace.current?.beginProviderObservation(.selectedBranch(onDevice: false))
                    return try await remote.fetch()
                }
                return try await AnisetteProvider.fetch(handler: self.anisetteServerHandler)
            }
        }
    }

    private func v3RemoteContextSnapshot() -> ILoaderRemoteAuthenticationContext? {
        v3RemoteAnisetteLock.withLock { v3RemoteAnisetteContext }
    }

    private func v3ResolveAnisetteRouteAfterCredentials() async throws {
        guard !v3AnisetteRouteResolved else { return }
        let selected = try await v3RemoteAnisetteSelection?() ?? false
        guard !selected || (v3RequireInteractiveCredentials && v3ReauthenticateAppleID == nil &&
            !v3ForceProvisioningRetry) else { throw ILoaderRemoteError.consentRequired }
        if selected {
            let attempt = try V3RemoteIdentityContinuity.manualAttempt()
            v3RemoteAnisetteLock.withLock {
                v3RemoteAnisetteAttempt = attempt; v3RemoteAnisetteContext = attempt.context
            }
        }
        v3AnisetteRouteResolved = true
        if isCancelled || Task.isCancelled {
            v3RemoteContextSnapshot()?.invalidate()
            throw OperationError.cancelled
        }
    }

    override func cancel() {
        super.cancel()
        v3RemoteContextSnapshot()?.invalidate()
        v3OwnedODAContextSnapshot()?.invalidate()
    }
    
    // Main Pipeline Execution
    override func execute(parentProgress: Progress?) async throws -> SignInResult {
        // Invalidation deliberately retains the selected context: it must throw,
        // never turn a cancelled remote attempt into the default local route.
        defer {
            v3RemoteContextSnapshot()?.invalidate()
            v3OwnedODAContextSnapshot()?.invalidate()
        }
        return try await withTaskCancellationHandler {
            try await LoginDiagnosticTrace.$current.withValue(loginDiagnosticTrace) {
                try await AuthenticationDiagnosticTrace.$current.withValue(authenticationDiagnosticTrace) {
                    try await v3LoginStage(.login) {
                        var result = try await ILoaderRemoteAuthentication.$current.withValue(self.v3RemoteContextSnapshot()) {
                            try await V3DiagnosticProviderRoute.$current.withValue(self.v3DiagnosticProvider) {
                                try await self.v3WithOwnedODA {
                    try await self.executeLoginPipeline(parentProgress: parentProgress)
                }
                            }
                        }
                        if let attempt = self.v3RemoteAnisetteAttempt {
                            result.v3RemoteIdentityHandoff = try await attempt.handoff()
                        }
                        return result
                    }
                }
            }
        } onCancel: {
            self.v3RemoteContextSnapshot()?.invalidate()
            self.v3OwnedODAContextSnapshot()?.invalidate()
        }
    }

    private func executeLoginPipeline(parentProgress: Progress?) async throws -> SignInResult {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[SignInOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[SignInOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await v3LoginStage(.preconditions) {
            try await super.executePreconditionCheck(parentProgress: parentProgress)
        }

        do {
            let authResult: SignInResult

            let route = LoginDiagnosticTrace.current?.begin(.credentialRoute)
            if self.v3ForceProvisioningRetry {
                route?.finish(.succeeded, reason: .retry)
                LoginDiagnosticTrace.current?.skip(.uiCredentials, reason: .notRequired)
                LoginDiagnosticTrace.current?.skip(.appleAuthentication, reason: .cached)
                let identityAtStart = AuthManager.shared.v3IdentityStamp
                let generationAtStart = AuthManager.shared.v3IdentityGeneration
                let credentials = v3LoginStageSync(.credentialRead) { AuthManager.shared.authenticationSnapshot }
                guard AuthManager.shared.v3IdentityIsStable,
                      var session = AuthManager.shared.session,
                      let team = AuthManager.shared.team,
                      let account = team.account,
                      let currentAppleID = credentials?.appleIDEmailAddress,
                      currentAppleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ==
                        account.appleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      V3AuthIdentityBindingPolicy.hasUsableSession(
                        credentialRoutePresent: credentials?.isAuthenticated == true,
                        dsid: credentials?.appleIDAdsid, xcodeToken: credentials?.appleIDXcodeToken,
                        sessionDSID: session.dsid, sessionXcodeToken: session.authToken,
                        generationBefore: generationAtStart, generationAfter: AuthManager.shared.v3IdentityGeneration) else {
                    throw V3ProvisioningResumeUnavailableError()
                }
                session.anisetteData = try await self.getAnisetteData()
                let currentCredentials = AuthManager.shared.authenticationSnapshot
                guard V3AuthReadStampPolicy.mayReturn(capturedStamp: identityAtStart,
                        currentStamp: AuthManager.shared.v3IdentityStamp,
                        stable: AuthManager.shared.v3IdentityIsStable),
                      V3AuthIdentityBindingPolicy.sameCredentialRoute(
                        appleIDBefore: credentials?.appleIDEmailAddress,
                        appleIDAfter: currentCredentials?.appleIDEmailAddress,
                        dsidBefore: credentials?.appleIDAdsid, dsidAfter: currentCredentials?.appleIDAdsid,
                        tokenBefore: credentials?.appleIDXcodeToken, tokenAfter: currentCredentials?.appleIDXcodeToken),
                      V3AuthIdentityBindingPolicy.hasUsableSession(
                        credentialRoutePresent: currentCredentials?.isAuthenticated == true,
                        dsid: currentCredentials?.appleIDAdsid, xcodeToken: currentCredentials?.appleIDXcodeToken,
                        sessionDSID: session.dsid, sessionXcodeToken: session.authToken,
                        generationBefore: generationAtStart, generationAfter: AuthManager.shared.v3IdentityGeneration) else {
                    throw V3ProvisioningResumeUnavailableError()
                }
                guard AuthManager.shared.v3CachedSessionMatchesCurrentRoute(session) else {
                    throw V3ProvisioningResumeUnavailableError()
                }
                try self.v3RemoteContextSnapshot()?.checkActive()
                v3LoginStageSync(.sessionCommit) { AuthManager.shared.v3ReplaceSession(session) }
                self.v3RemoteAnisetteAttempt?.authorization?.adoptOwnedTransition(
                    appleID: account.appleID, dsid: session.dsid, token: session.authToken)
                authResult = try await self.provisioningLoop(account: account, session: session,
                    reportProgress: { [weak self] progress in self?.setProgress(progress) })
            } else if V3ProvisioningResumeExecutionPolicy.mayUseCachedSignIn(
                forceProvisioningRetry: self.v3ForceProvisioningRetry,
                requireFullProvisioning: self.v3RequireFullProvisioning),
               !self.v3RequireInteractiveCredentials,
               !self.v3FinishPendingCertificateActivation,
               var session = AuthManager.shared.session,
               AuthManager.shared.v3CachedSessionMatchesCurrentRoute(session),
               let team = AuthManager.shared.team,
               (self.skipCertificateProvisioning || CertificateManager.shared.activeCertificate != nil)
            {
                route?.finish(.succeeded, reason: .cached)
                LoginDiagnosticTrace.current?.skip(.uiCredentials, reason: .cached)
                LoginDiagnosticTrace.current?.skip(.appleAuthentication, reason: .cached)
                session.anisetteData = try await self.getAnisetteData()
                let certToUse = CertificateManager.shared.activeCertificate?.certificate
                
                self.debugLog("[SignInOperation] Using cached session, team, certificate")
                authResult = SignInResult(
                    team: team, 
                    certificate: certToUse, 
                    session: session
                )
            } else {
                route?.finish(.succeeded, reason: .fresh)
                authResult = try await self.startAuthentication { [weak self] progress in
                    self?.setProgress(progress)
                }
            }
            
            guard AuthManager.shared.v3CachedSessionMatchesCurrentRoute(authResult.session) else {
                throw V3ProvisioningResumeUnavailableError()
            }
            try await self.finalizeAuthentication(result: .success(authResult))
            self.setProgress(100)
            return authResult
        } catch {
            self.debugLog("[SignInOperation] Stage result recorded; private payload omitted.")
            // V3_AUTH_FAILURE_PRESERVES_ACCOUNT_STATE_V1: explicit user Sign Out
            // owns account/keychain destruction; failed attempts are non-destructive.
            try? await self.finalizeAuthentication(result: .failure(error))
            throw error
        }
    }
    
    private func startAuthentication(reportProgress: @escaping @Sendable (Int64) -> Void) async throws -> SignInResult {
        // Explicit credentials own this attempt; saved routes remain available to background callers.
        if self.v3RequireInteractiveCredentials || self.v3ReauthenticateAppleID != nil {
            LoginDiagnosticTrace.current?.skip(.credentialRead, reason: .notRequired)
        }
        let silentResult = !self.v3RequireInteractiveCredentials && self.v3ReauthenticateAppleID == nil
            ? try await self.silentSignIn() : nil
        let (account, session) = if let silentResult {
            silentResult
        } else if V3ProvisioningResumeExecutionPolicy.mayPromptForCredentials(
            forceProvisioningRetry: self.v3ForceProvisioningRetry) {
            try await self.authenticationLoop()
        } else {
            throw V3ProvisioningResumeUnavailableError()
        }
        if let silentResult {
            await self.signInHandler.handleSignInResult(.success(silentResult))
        }
        try self.v3RemoteContextSnapshot()?.checkActive()
        try self.v3OwnedODAContextSnapshot()?.checkActive()
        if let committedStamp = v3DiagnosticCommittedIdentityStamp {
            guard AuthManager.shared.v3InstallSessionIfCurrent(session, capturedStamp: committedStamp) else {
                throw V3DiagnosticSequenceStopped()
            }
        } else {
            v3LoginStageSync(.sessionCommit) { AuthManager.shared.v3ReplaceSession(session) }
        }
        self.v3RemoteAnisetteAttempt?.authorization?.adoptOwnedTransition(
            appleID: account.appleID, dsid: session.dsid, token: session.authToken)

        let authResult = try await self.provisioningLoop(
            account: account,
            session: session,
            reportProgress: reportProgress
        )
        
        return authResult
    }

    private func provisioningLoop(account: ALTAccount,
                                  session: ALTAppleAPISession,
                                  reportProgress: @escaping @Sendable (Int64) -> Void) async throws -> SignInResult
    {
        // Continue only this explicitly selected attempt through its onboarding work.
        try await ILoaderRemoteAuthentication.$current.withValue(self.v3RemoteContextSnapshot()) {
            try await V3DiagnosticProviderRoute.$current.withValue(self.v3DiagnosticProvider) {
                try await v3LoginStage(.provisioning) {
                    try await self.v3WithOwnedODA {
                    try await self.performProvisioningLoop(account: account, session: session, reportProgress: reportProgress)
                }
                }
            }
        }
    }

    private func performProvisioningLoop(account: ALTAccount, session: ALTAppleAPISession,
                                        reportProgress: @escaping @Sendable (Int64) -> Void) async throws -> SignInResult {
        let stepWeight: Int64 = self.skipDeviceRegistration ? 33 : 25
        reportProgress(stepWeight)

        var resolvedTeam: ALTTeam?
        var resolvedCertificate: ALTCertificate?

        var isCertificateResolved = false
        var isDeviceRegistered = false
        // V3_TYPED_ACCOUNT_DIAGNOSTICS_V1: owned stage, never provider text.
        var diagnosticStep: CombinedFailure.SourceStep = .fetchTeams

        while true {
            if self.isCancelled || Task.isCancelled { throw OperationError.cancelled }

            do {
                // 1. Resolve Team & Save State
                if resolvedTeam == nil {
                    diagnosticStep = .fetchTeams
                    let team = try await self.fetchTeam(for: account, session: session)
                    AuthManager.shared.team = team

                    diagnosticStep = .saveAccount
                    try await self.saveTeamAndAccount(team)
                    reportProgress(stepWeight * 2)
                    resolvedTeam = team
                }

                guard let team = resolvedTeam else { continue }

                // 2. Resolve Certificate (Custom vs Developer Portal)
                if !isCertificateResolved {
                    let activeCert = CertificateManager.shared.activeCertificate?.certificate
                    let isCustomCert = activeCert?.data.map { data in
                        let details = parseCertificate(derData: data)
                        return !details.subject.contains(team.identifier) && !details.issuer.contains(team.identifier)
                    } ?? false
                    let pending = try Keychain.shared.pendingCertificateCreation()
                    if pending != nil && resolvedCertificate == nil && !self.v3FinishPendingCertificateActivation {
                        throw V3PendingCertificateCreationError.pending
                    }
                    if self.v3FinishPendingCertificateActivation && pending == nil && resolvedCertificate == nil {
                        throw V3PendingCertificateCreationError.pending
                    }
                    if isCustomCert && !self.v3FinishPendingCertificateActivation {
                        self.debugLog("[SignInOperation] Stage result recorded; private payload omitted.")
                        resolvedCertificate = activeCert
                    } else if self.skipCertificateProvisioning && !self.v3FinishPendingCertificateActivation {
                        resolvedCertificate = activeCert
                    } else {
                        // Retain the obtained certificate across local save retries.
                        if resolvedCertificate == nil {
                            diagnosticStep = .fetchCertificate
                            resolvedCertificate = try await self.fetchCertificate(for: team, session: session)
                        }
                        if let certificate = resolvedCertificate {
                            diagnosticStep = .activateCertificate
                            try CertificateManager.shared.setActiveCertificate(certificate)
                            try CertificateManager.shared.v3CompletePendingCertificateIfStored(certificate)
                        }
                    }
                    isCertificateResolved = true
                }

                guard isCertificateResolved else { continue }

                // Authentication and certificate setup do not require a paired
                // device. Only this explicit manual flow can defer missing setup;
                // transport, UDID and portal errors are never caught as deferrals.
                if V3DeviceSetupDeferralPolicy.mayDefer(
                    interactive: self.v3RequireInteractiveCredentials,
                    fullProvisioning: self.v3RequireFullProvisioning,
                    retry: self.v3ForceProvisioningRetry,
                    reauthenticating: self.v3ReauthenticateAppleID != nil,
                    pendingActivation: self.v3FinishPendingCertificateActivation,
                    skipDevice: self.skipDeviceRegistration,
                    skipCertificate: self.skipCertificateProvisioning,
                    unconfigured: PairingFileManager.shared.v3DeviceSetupIsUnconfigured) {
                    guard !self.isCancelled, !Task.isCancelled else { throw OperationError.cancelled }
                    self.v3DidDeferDeviceSetup = true
                    self.v3DidCompleteProvisioning = false
                    return SignInResult(team: team, certificate: resolvedCertificate, session: session)
                }

                // 3. Register Current Device
                if !isDeviceRegistered {
                    if !self.skipDeviceRegistration {
                        self.verboseLog("[SignInOperation] Registering current device...")
                        diagnosticStep = .registerDevice
                        let device = try await self.registerCurrentDevice(for: team, session: session)
                        self.debugLog("[SignInOperation] Current device registration completed.")
                        reportProgress(stepWeight * 3)
                    }
                    isDeviceRegistered = true
                }

                self.v3DidCompleteProvisioning = !self.skipDeviceRegistration &&
                    !self.skipCertificateProvisioning && resolvedCertificate != nil
                return SignInResult(
                    team: team,
                    certificate: resolvedCertificate,
                    session: session
                )
                
            } catch {
                if self.isCancelled || Task.isCancelled { throw OperationError.cancelled }

                self.debugLog("[SignInOperation] Stage result recorded; private payload omitted.")
                let diagnosticError = v3AccountOperationFailure(error, step: diagnosticStep)
                let decision = await self.signInHandler.resolveProvisioningError(diagnosticError)
                switch decision {
                    case .retry:
                        self.debugLog("[SignInOperation] User chose retry in provisioningLoop")
                        continue
                    case .cancel, .skip:
                        // A partial provision must not publish successful headless readiness.
                        self.debugLog("[SignInOperation] User cancelled in provisioningLoop")
                        if diagnosticError.requiresReconciliation || diagnosticError.portalSessionRejected { throw diagnosticError }
                        throw OperationError.cancelled
                }
            }
        }
    }
    
    private func silentSignIn() async throws -> (ALTAccount, ALTAppleAPISession)? {
        // LC_SIGNIN_CREDENTIAL_SNAPSHOT_V1
        // LC_VERIFIED_LEGACY_AUTH_V1: routes are not yet bound identities.
        let capturedStamp = AuthManager.shared.v3IdentityStamp
        guard AuthManager.shared.v3IdentityIsStable else { throw OperationError.notAuthenticated }
        let candidate: LCEmbeddedAuthenticationCandidate?
        do { candidate = try v3LoginStageSync(.credentialRead) { try Keychain.shared.authenticationCandidate() } }
        catch { throw v3AccountOperationFailure(error, step: .credentialCommit) }
        let credentials = candidate?.credentials
        // Try silent auth using Keychain Token
        if let adsid = credentials?.appleIDAdsid,
           let xcodeToken = credentials?.appleIDXcodeToken {
            self.verboseLog("[SignInOperation] Authenticating Apple ID with tokens...")

            do {
                let anisetteData = try await self.getAnisetteData()
                let xcodeVersion = await AnisetteConfigManager.shared.resolvedXcodeVersion()

                let (account, session) = try await v3LoginStage(.accountLookup) {
                    try await v3AuthenticationPhase(.accountLookup) {
                        try await AuthManager.shared.authenticateWithToken(
                            adsid: adsid,
                            xcodeToken: xcodeToken,
                            anisetteData: anisetteData,
                            xcodeVersion: xcodeVersion
                        )
                    }
                }
                guard !self.isCancelled, !Task.isCancelled else { throw OperationError.cancelled }
                guard let candidate, AuthManager.shared.v3IdentityIsStable,
                      capturedStamp == AuthManager.shared.v3IdentityStamp,
                      account.identifier == session.dsid,
                      candidate.matchesVerifiedIdentity(appleID: account.appleID, dsid: session.dsid) else {
                    throw v3AccountOperationFailure(NSError(domain: "LiveContainerRefresh.Configuration", code: 1008), step: .credentialCommit)
                }
                try self.v3RemoteContextSnapshot()?.checkActive()
                AuthManager.shared.v3BeginIdentityTransition()
                defer {
                    AuthManager.shared.v3CompleteIdentityTransition()
                    self.v3RemoteAnisetteAttempt?.authorization?.adoptOwnedTransition(
                    appleID: account.appleID, dsid: session.dsid, token: session.authToken)
                }
                do {
                    try v3LoginStageSync(.credentialCommit) {
                        try Keychain.shared.writeVerifiedAuthentication(candidate, appleID: account.appleID,
                            dsid: session.dsid, authToken: session.authToken,
                            remoteProvider: self.v3RemoteContextSnapshot() != nil)
                    }
                } catch { throw v3AccountOperationFailure(error, step: .credentialCommit) }
                v3LoginStageSync(.sessionCommit) { AuthManager.shared.session = session }
                return (account, session)
            } catch {
                if error is V3AccountOperationError { throw error }
                if let phase = error as? V3AuthenticationPhaseError, phase.underlying is LCAnisettePairError { throw error }
                if self.isCancelled || Task.isCancelled || error is CancellationError { throw OperationError.cancelled }
                self.debugLog("[V3_AUTH] saved_token_verification_failed")
            }
        }
        
        // Try silent auth using Keychain Password
        if let appleID = credentials?.appleIDEmailAddress,
           let password = credentials?.appleIDPassword {
            self.debugLog("[SignInOperation] Authenticating Apple ID with saved password...")
            do {
                return try await self.signIn(appleID: appleID, password: password,
                    recoveryCandidate: candidate, capturedStamp: capturedStamp)
            } catch {
                if error is V3AccountOperationError { throw error }
                if let phase = error as? V3AuthenticationPhaseError, phase.underlying is LCAnisettePairError { throw error }
                self.debugLog("[SignInOperation] Stage result recorded; private payload omitted.")
            }
        }

        return nil
    }

    private func authenticationLoop() async throws -> (account: ALTAccount, session: ALTAppleAPISession) {
        self.verboseLog("[SignInOperation] authenticationLoop: Requesting credentials...")
        let handler = self.signInHandler
        
        var retryCredentials: (String, String)?
        while true {
            let credentials: (String, String)
            if let retry = retryCredentials {
                LoginDiagnosticTrace.current?.skip(.uiCredentials, reason: .retry)
                credentials = retry
                retryCredentials = nil
            } else {
                credentials = try await v3LoginStage(.uiCredentials) { try await handler.credentials() }
            }
            let (appleID, password) = credentials
            if self.isCancelled { throw OperationError.cancelled }
            if let diagnosticHandler = handler as? V3HeadlessAuthHandler,
               let plan = await diagnosticHandler.diagnosticProviderPlan {
                let result = try await diagnosticAuthentication(appleID: appleID, password: password,
                    plan: plan, handler: diagnosticHandler)
                await handler.handleSignInResult(.success(result))
                self.requiresPostAuthFlow = true
                return result
            }
            try await self.v3ResolveAnisetteRouteAfterCredentials()
            
            do {
                let (account, session) = try await self.replacingRefusedIdentities {
                    try await self.signIn(appleID: appleID, password: password)
                }
                self.debugLog("[SignInOperation] authenticationLoop: signIn succeeded.")
                
                await handler.handleSignInResult(.success((account, session)))
                
                self.requiresPostAuthFlow = true
                return (account, session)
            } catch {
                if error is V3ProvisioningReauthenticationIdentityError { throw error }
                if self.isCancelled || error is CancellationError || v3ClassifyAuthError(error) == nil {
                    throw OperationError.cancelled
                }
                self.debugLog("[V3_AUTH] attempt_failed")
                await handler.handleSignInResult(.failure(error))
                // A remote attempt ends on failure. A new Submit is required;
                // neither credentials retries nor 2FA can change its provider.
                if self.v3RemoteContextSnapshot() != nil { throw error }
                // A local commit failure must reconcile, never replay Apple login.
                if let local = error as? V3AccountOperationError, local.credentialCommit { throw local }
                if v3ClassifyAuthError(error)?.rawValue == "anisetteIdentityStateInvalid" { throw error }
                if V3TwoFactorRetryPolicy.shouldReuseCredentialsForCodeRetry(
                    authFailureKind: v3ClassifyAuthError(error)?.rawValue) {
                    retryCredentials = (appleID, password)
                }
            }
        }
    }
    
    // Bounded full authentication attempts. Provisioning deliberately happens
    // after this function and never rotates providers following a session commit.
    private func diagnosticAuthentication(appleID: String, password: String,
        plan: V3DiagnosticProviderPlan, handler: V3HeadlessAuthHandler) async throws
        -> (account: ALTAccount, session: ALTAppleAPISession) {
        guard v3RequireInteractiveCredentials, v3ReauthenticateAppleID == nil,
              !v3ForceProvisioningRetry, !v3FinishPendingCertificateActivation else {
            throw ILoaderRemoteError.consentRequired
        }
        var sequence = V3DiagnosticProviderSequence(plan: plan)
        guard var attempt = sequence.start(now: ProcessInfo.processInfo.systemUptime) else {
            throw V3DiagnosticSequenceStopped()
        }
        let identityStamp = AuthManager.shared.v3IdentityStamp
        v3DiagnosticIdentityStamp = identityStamp
        while true {
            try Task.checkCancellation()
            guard !isCancelled, AuthManager.shared.v3IdentityIsStable,
                  identityStamp == AuthManager.shared.v3IdentityStamp else {
                throw V3DiagnosticSequenceStopped()
            }
            // Only this explicit new attempt may replace an invalidated context.
            if let owned = v3OwnedODAContextSnapshot() { await owned.finish() }
            v3RemoteAnisetteLock.withLock { v3OwnedODAAttempt = nil; v3OwnedODAIdentityStamp = nil; v3OwnedODASource = nil }
            v3RemoteContextSnapshot()?.invalidate()
            v3RemoteAnisetteLock.withLock {
                v3RemoteAnisetteContext = nil
                v3RemoteAnisetteAttempt = nil
            }
            if attempt.provider == .remoteMac {
                let remote = try V3RemoteIdentityContinuity.manualAttempt()
                v3RemoteAnisetteLock.withLock {
                    v3RemoteAnisetteAttempt = remote
                    v3RemoteAnisetteContext = remote.context
                }
            }
            if attempt.provider == .onDevice {
                let source = try await handler.ownedODASourceForAttempt()
                try await v3PrepareOwnedODA(identityStamp: identityStamp, configuredSource: source)
            }
            // cancel() may have run between clearing the old route and installing
            // this one. Retain the revoked sentinel and never admit new work.
            if isCancelled || Task.isCancelled {
                v3RemoteContextSnapshot()?.invalidate()
                v3OwnedODAContextSnapshot()?.invalidate()
                if let owned = v3OwnedODAContextSnapshot() { await owned.finish() }
                throw CancellationError()
            }
            v3AnisetteRouteResolved = true
            v3DiagnosticProvider = attempt.provider
            let clock = V3DiagnosticAttemptClock()
            v3DiagnosticAttemptClock = clock
            await handler.setDiagnosticAttemptClock(clock)
            await handler.recordDiagnosticProvider(attempt.provider, outcome: "working")
            let opening = v3OpeningRecord()
            do {
                let provider = attempt.provider
                let result = try await withThrowingTaskGroup(of: V3DiagnosticSignInValue.self) { group in
                    group.addTask {
                        try await V3DiagnosticProviderRoute.$current.withValue(provider) {
                            try await GrandSlamOpeningRecord.$current.withValue(opening) {
                                try await self.replacingRefusedIdentities {
                                    guard !self.isCancelled, !Task.isCancelled else { throw CancellationError() }
                                    let result = try await self.signIn(appleID: appleID, password: password)
                                    return V3DiagnosticSignInValue(account: result.0, session: result.1)
                                }
                            }
                        }
                    }
                    group.addTask {
                        while true {
                            try await Task.sleep(nanoseconds: 250_000_000)
                            if await clock.expired() {
                                await handler.recordDiagnosticProvider(provider, outcome: "cleanupPending")
                                throw V3DiagnosticAttemptTimeout()
                            }
                        }
                    }
                    defer { group.cancelAll() }
                    guard let result = try await group.next() else { throw CancellationError() }
                    return result
                }
                v3DiagnosticAttemptClock = nil
                await handler.setDiagnosticAttemptClock(nil)
                sequence.succeeded(attempt)
                await handler.recordDiagnosticProvider(attempt.provider, outcome: "succeeded")
                return (result.account, result.session)
            } catch {
                // Structured task-group scope has joined both children. Never
                // start another provider while cancelled work is still running.
                v3DiagnosticAttemptClock = nil
                await handler.setDiagnosticAttemptClock(nil)
                v3RemoteContextSnapshot()?.invalidate()
                let failedOwnedContext = v3OwnedODAContextSnapshot()
                if let owned = failedOwnedContext {
                    await handler.recordDiagnosticProvider(attempt.provider, outcome: "cleanupPending")
                    await owned.finish()
                }
                if isCancelled || Task.isCancelled || v3IsAuthCancellation(error) { throw error }
                let challengeSeen = await clock.challengeSeen
                let appleStarted = await clock.appleRequestStarted
                let failure = diagnosticRetryFailure(error, appleStarted: appleStarted, provider: attempt.provider, ownedContext: failedOwnedContext, opening: opening)
                if challengeSeen { sequence.needsUser(attempt) }
                sequence.failed(attempt, reason: failure)
                await handler.recordDiagnosticProvider(attempt.provider,
                    outcome: failure == .unknown ? "stopped" : failure.rawValue)
                await handler.handleSignInResult(.failure(error))
                guard case .stopping = sequence.state else { throw error }
                sequence.previousAttemptStopped(attempt,
                    isolated: AuthManager.shared.v3IdentityIsStable,
                    credentialsCommitted: identityStamp != AuthManager.shared.v3IdentityStamp,
                    now: ProcessInfo.processInfo.systemUptime)
                guard case .backoff = sequence.state else { throw error }
                try await Task.sleep(nanoseconds: UInt64(2 * (attempt.index + 1)) * 1_000_000_000)
                guard let next = sequence.continueAfterBackoff(now: ProcessInfo.processInfo.systemUptime) else {
                    throw V3DiagnosticSequenceStopped()
                }
                attempt = next
            }
        }
    }

    private func diagnosticRetryFailure(_ error: Error, appleStarted: Bool,
        provider: V3DiagnosticProvider, ownedContext: OwnedODAAuthenticationContext?,
        opening: GrandSlamOpeningRecord) -> V3DiagnosticProviderSequence.Failure {
        // A timeout after an Apple request has begun has an uncertain account
        // outcome. It is not permission to submit credentials again.
        if error is V3DiagnosticAttemptTimeout {
            return appleStarted || provider != .remoteMac ? .unknown : .timedOut
        }
        let underlying = v3AccountUnderlyingError(error)
        // Only SideSign's source-minted first-init evidence permits this one
        // post-request transition. The caller has joined and drained the owned
        // context; sequence challenge and identity/commit gates still apply.
        if provider == .onDevice, let ownedContext,
           let rejection = underlying as? OwnedODAInitialProviderRejection, rejection.matches(ownedContext) {
            return .providerRejectedInit
        }
        // Apple refused the identity itself (-22410, -29004), and no password proof has left this
        // device: the transport saw nothing but the opening request. Remote Mac is left out. Its
        // search keeps records of its own, and when it ends, its answer is the one a person needs.
        if provider != .remoteMac, appleStarted, !opening.proofSent,
           case ServerError.underlyingError(let code, _) = underlying, [-22410, -29004].contains(code) {
            return .providerRejectedInit
        }
        guard let kind = v3ClassifyAuthError(error) else { return .unknown }
        if kind == .anisette {
            if let portal = underlying as? DeveloperPortalError, case .invalidAnisetteData = portal {
                return .providerUnavailable
            }
            if !appleStarted {
                if let remote = underlying as? ILoaderRemoteError,
                   case .httpStatus(let status) = remote, (500...599).contains(status) {
                    return .providerUnavailable
                }
                if let local = underlying as? AnisetteKit.AnisetteError,
                   case .adiError = local { return .providerUnavailable }
                if let server = underlying as? SideSign.AnisetteError,
                   case .noServersConfigured = server { return .providerUnavailable }
            }
            // Invalid profile/state, malformed data and 429 are not evidence
            // that replaying credentials with another provider is safe.
        }
        if kind == .network {
            let ns = underlying as NSError
            let preconnection = [NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
                NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet]
            if !appleStarted || (ns.domain == NSURLErrorDomain && preconnection.contains(ns.code)) {
                return .transientNetwork
            }
        }
        return .unknown
    }

    private func v3ValidateReauthenticationIdentity(submittedAppleID: String, returnedAppleID: String? = nil, returnedDSID: String? = nil) throws {
        guard let expectedOwner = self.v3ReauthenticateAppleID else { return }
        let credentials = AuthManager.shared.authenticationSnapshot
        guard let stamp = self.v3ReauthenticationIdentityStamp,
              V3ProvisioningReauthenticationIdentityPolicy.mayAuthenticate(
                expectedOwner: expectedOwner, submittedOwner: submittedAppleID,
                currentOwner: credentials?.appleIDEmailAddress, capturedStamp: stamp,
                currentStamp: AuthManager.shared.v3IdentityStamp,
                identityStable: AuthManager.shared.v3IdentityIsStable),
              returnedAppleID == nil || V3AuthIdentityBindingPolicy.mayUseTeam(
                sessionOwner: expectedOwner, teamOwner: returnedAppleID),
              returnedDSID == nil || returnedDSID == credentials?.appleIDAdsid else {
            throw V3ProvisioningReauthenticationIdentityError()
        }
    }

    private func signIn(appleID: String, password: String,
                        recoveryCandidate: LCEmbeddedAuthenticationCandidate? = nil,
                        capturedStamp: String? = nil) async throws -> (ALTAccount, ALTAppleAPISession) {
        let remote = v3RemoteContextSnapshot()
        return try await V3DiagnosticProviderRoute.$current.withValue(self.v3DiagnosticProvider) {
            try await ILoaderRemoteAuthentication.$current.withValue(remote) {
                try await self.v3WithOwnedODA {
                    try await self.performSignIn(appleID: appleID, password: password,
                    recoveryCandidate: recoveryCandidate, capturedStamp: capturedStamp)
                }
            }
        }
    }

    // V3_REMOTE_IDENTITY_RETRY_V1: see V3RemoteIdentityRetryBudget. Only a sign-in the person
    // started, only on Remote Mac, and only while no password proof has been sent: on Apple's own
    // -29004 reply to the opening request with another identity, and with the same one when no
    // answer arrived. A spare gives way to the saved or a new identity in the end. Every other
    // outcome ends the attempt as before.
    private func replacingRefusedIdentities<Value>(_ attempt: () async throws -> Value) async throws -> Value {
        await v3SignInHandler?.signInStarted()
        guard v3RequireInteractiveCredentials, v3ReauthenticateAppleID == nil, !v3ForceProvisioningRetry,
              v3RemoteContextSnapshot() != nil else {
            return try await GrandSlamOpeningRecord.$current.withValue(GrandSlamOpeningRecord.current ?? v3OpeningRecord()) { try await attempt() }
        }
        var budget = V3RemoteIdentityRetryBudget(startedAt: ProcessInfo.processInfo.systemUptime)
        return try await withThrowingTaskGroup(of: Result<V3PreparedRemoteIdentity, Error>.self) { ahead in
            defer { ahead.cancelAll() }
            var underway = 0, serverFailures = 0, profile: ILoaderRemoteProfile?
            while true {
                guard let current = v3RemoteAnisetteLock.withLock({ v3RemoteAnisetteAttempt }) else {
                    throw ILoaderRemoteError.consentRequired
                }
                await v3SignInHandler?.signInTries(identity: budget.identities,
                    limit: V3RemoteIdentityRetryBudget.maximumIdentities, origin: current.origin.rawValue)
                let opening = v3OpeningRecord(), refusal: Error
                do {
                    return try await GrandSlamOpeningRecord.$current.withValue(opening) {
                        try await attempt()
                    }
                } catch {
                    // A sign-in the person ended says nothing about the identity.
                    guard !isCancelled, !Task.isCancelled else { throw error }
                    switch v3IdentityVerdict(error, opening: opening, attempt: current) {
                    case .nothing: throw error
                    case .noAnswer:
                        await v3SignInHandler?.signInServerFailed()
                        if budget.admitRepeat(at: ProcessInfo.processInfo.systemUptime) {
                            try await Task.sleep(nanoseconds: UInt64(budget.lostAnswers) * 1_000_000_000)
                            continue
                        }
                        guard current.isSpare else { throw error }
                    case .unexplained:
                        if case ServerError.underlyingError = v3AccountUnderlyingError(error) {
                            await v3SignInHandler?.signInIdentityRefused()
                        } else { await v3SignInHandler?.signInServerFailed() }
                        if opening.proofSent { V3RemoteIdentityContinuity.sitOutOnce(current) }
                    case .refusedByApple:
                        await v3SignInHandler?.signInIdentityRefused()
                        V3RemoteIdentityContinuity.dropKept(current)
                    case .unknownToServer:
                        await v3SignInHandler?.signInServerFailed()
                        V3RemoteIdentityContinuity.dropKept(current)
                    }
                    // A sign-in is never repeated once its password proof was sent.
                    guard !opening.proofSent, !isCancelled, !Task.isCancelled,
                          budget.admitAnother(at: ProcessInfo.processInfo.systemUptime) else { throw error }
                    refusal = error
                }
                debugLog("[V3_AUTH] next_identity=\(budget.identities)")
                await v3DiagnosticAttemptClock?.identityRefused()
                // The spare went first. The saved identity is still there and has not been asked.
                if current.isSpare, let saved = current.previous {
                    try v3InstallRemoteIdentity(.saved(V3RemoteIdentityContinuity.profile(of: saved)))
                    continue
                }
                // One answer from the server about its Mac is enough for the whole sign-in.
                if profile == nil, current.origin == .new {
                    profile = (try? await current.context.identityState())?.profile
                }
                var next: V3PreparedRemoteIdentity?
                while next == nil {
                    // Making one begins with a request to Apple, which turns some away when several
                    // arrive at once. So they start half a second apart.
                    var pause = UInt64(serverFailures) * 1_000_000_000
                    while underway < budget.wantedAhead {
                        let known = profile, wait = pause
                        ahead.addTask { await Self.v3PrepareIdentity(profile: known, after: wait) }
                        underway += 1
                        pause += 500_000_000
                    }
                    guard let made = try await ahead.next() else { throw refusal }
                    underway -= 1
                    guard !isCancelled, !Task.isCancelled else { throw CancellationError() }
                    switch made {
                    case .success(let identity): next = identity; serverFailures = 0
                    case .failure:
                        // The server skipping one is no reason to stop. Several in a row are: the
                        // error is still Apple's refusal, and the report names the server too.
                        serverFailures += 1
                        await v3SignInHandler?.signInServerFailed()
                        guard serverFailures < V3RemoteIdentityRetryBudget.maximumServerFailures else { throw refusal }
                    }
                }
                guard let next else { throw refusal }
                try v3InstallRemoteIdentity(.prepared(next))
            }
        }
    }

    private var v3SignInHandler: V3HeadlessAuthHandler? { signInHandler as? V3HeadlessAuthHandler }

    // Made next to a sign-in that is still running, so it stays out of that sign-in's own trace.
    private static func v3PrepareIdentity(profile: ILoaderRemoteProfile?, after pause: UInt64) async -> Result<V3PreparedRemoteIdentity, Error> {
        do {
            if pause > 0 { try await Task.sleep(nanoseconds: pause) }
            return .success(try await LoginDiagnosticTrace.$current.withValue(nil) {
                try await AuthenticationDiagnosticTrace.$current.withValue(nil) {
                    try await V3PreparedRemoteIdentity.make(profile: profile)
                }
            })
        } catch { return .failure(error) }
    }

    // What a failed try says about the identity itself. A new or saved one is refused only by
    // -29004 to the opening request; a saved one the server no longer takes stays the person's own
    // decision, as before. A spare goes first in every sign-in, so it must never bar the way:
    // - It is given up when Apple says it was made as another Mac (-22410) or is of a kind it
    //   refuses (-80045, -29004), or when the server no longer takes it.
    // - It stays when no usable answer came or nobody has explained the answer yet, but before the
    //   password proof this sign-in goes on without it, and after a refused proof the next one does.
    // - An answer about the account or the code, no answer to the proof, and anything after an
    //   accepted proof say nothing about it.
    private enum V3IdentityVerdict { case nothing, noAnswer, unexplained, refusedByApple, unknownToServer }
    private func v3IdentityVerdict(_ error: Error, opening: GrandSlamOpeningRecord, attempt: V3RemoteAnisetteAttempt) -> V3IdentityVerdict {
        let kind = v3ClassifyAuthError(error)?.rawValue, lost = Self.v3AnswerWasLost(error)
        if opening.identityRefusedBeforeProof { return kind == "anisetteIdentityRefused" ? .refusedByApple : .nothing }
        if lost, !opening.proofSent { return .noAnswer }
        guard attempt.isSpare else { return .nothing }
        switch v3AccountUnderlyingError(error) {
        case ILoaderRemoteError.reprovisionRequired: return .unknownToServer
        case ServerError.underlyingError(let code, _) where [-22410, -80045, -29004].contains(code): return .refusedByApple
        default: break
        }
        guard let kind, ["anisette", "network", "serviceUnavailable", "unknown"].contains(kind), !opening.proofAccepted else { return .nothing }
        let unanswered = lost || kind == "network" || kind == "serviceUnavailable"
        return opening.proofSent && unanswered ? .nothing : .unexplained
    }

    // The connection broke, or the server that prepares the sign-in failed. A timeout has already
    // waited long enough.
    private static func v3AnswerWasLost(_ error: Error) -> Bool {
        switch v3AccountUnderlyingError(error) {
        case let lost as URLError: return lost.code != .timedOut && lost.code != .cancelled
        case is POSIXError, ILoaderRemoteError.invalidResponse, ILoaderRemoteError.httpStatus: return true
        default: return false
        }
    }

    private func v3OpeningRecord() -> GrandSlamOpeningRecord {
        GrandSlamOpeningRecord(onAccepted: { [weak self] in
            guard let self else { return }
            await self.v3SignInHandler?.signInReached(.password)
            if let attempt = self.v3RemoteAnisetteLock.withLock({ self.v3RemoteAnisetteAttempt }) {
                await V3RemoteIdentityContinuity.keepAccepted(attempt)
            }
        }, onBusy: { [weak self] in await self?.v3SignInHandler?.signInServerFailed() })
    }

    private func v3InstallRemoteIdentity(_ identity: V3RemoteAnisetteAttempt.Identity) throws {
        guard let refused = v3RemoteAnisetteLock.withLock({ v3RemoteAnisetteAttempt }) else {
            throw ILoaderRemoteError.consentRequired
        }
        let next = try refused.replaced(by: identity)
        v3RemoteAnisetteLock.withLock { v3RemoteAnisetteAttempt = next; v3RemoteAnisetteContext = next.context }
        // cancel() may have reached only the refused context. Never admit new work then.
        if isCancelled || Task.isCancelled {
            next.context.invalidate()
            throw OperationError.cancelled
        }
    }

    private func performSignIn(appleID: String, password: String,
                        recoveryCandidate: LCEmbeddedAuthenticationCandidate? = nil,
                        capturedStamp: String? = nil) async throws -> (ALTAccount, ALTAppleAPISession) {
        if v3DiagnosticIdentityStamp != nil {
            guard !isCancelled, !Task.isCancelled else { throw CancellationError() }
        }
        try self.v3ValidateReauthenticationIdentity(submittedAppleID: appleID)
        self.appleIDEmailAddress = appleID
        
        await v3SignInHandler?.signInReached(.prepare)
        let anisetteData = try await self.getAnisetteData()
        await v3SignInHandler?.signInReached(.opening)
        let handler = self.signInHandler
        
        let xcodeVersion = await AnisetteConfigManager.shared.resolvedXcodeVersion()

        try self.v3ValidateReauthenticationIdentity(submittedAppleID: appleID)
        await v3DiagnosticAttemptClock?.willAuthenticate()
        if v3DiagnosticIdentityStamp != nil {
            guard !isCancelled, !Task.isCancelled else { throw CancellationError() }
            try v3RemoteContextSnapshot()?.checkActive()
        }
        let (account, session) = try await v3LoginStage(.appleAuthentication) {
            try await v3AuthenticationPhase(.appleAuthentication) {
                try await AuthManager.shared.signIn(
                    appleID: appleID,
                    password: password,
                    anisetteData: anisetteData,
                    xcodeVersion: xcodeVersion,
                    accountRepairHandler: { url, message in
                        await handler.accountRepair(url: url, message: message)
                    },
                    verificationHandler: { request in
                        try await handler.verificationCode(for: request)
                    }
                )
            }
        }
        
        if self.isCancelled || Task.isCancelled { throw OperationError.cancelled }
        try self.v3ValidateReauthenticationIdentity(submittedAppleID: appleID, returnedAppleID: account.appleID, returnedDSID: session.dsid)
        // V3_AUTH_CREDENTIAL_TRANSACTION_V1: commit the complete credential route
        // and readiness marker together after exact read-back verification.
        if let candidate = recoveryCandidate {
            guard !self.isCancelled, !Task.isCancelled else { throw OperationError.cancelled }
            guard AuthManager.shared.v3IdentityIsStable, capturedStamp == AuthManager.shared.v3IdentityStamp,
                  account.identifier == session.dsid,
                  candidate.matchesVerifiedIdentity(appleID: account.appleID, dsid: session.dsid) else {
                throw v3AccountOperationFailure(NSError(domain: "LiveContainerRefresh.Configuration", code: 1008), step: .credentialCommit)
            }
        }
        try self.v3RemoteContextSnapshot()?.checkActive()
        let ownedODA = v3RemoteAnisetteLock.withLock { v3OwnedODAAttempt }
        let ownedBlob = try ownedODA?.context.stagedBlobForCommit()
        var ownedCredentialCommitSucceeded = false
        var ownedReservation: String?
        if let captured = v3DiagnosticIdentityStamp {
            // Compare and reserve the identity transition under one lock. A
            // sign-out/new account while this request awaited must win.
            if ownedODA != nil {
                guard let reserved = AuthManager.shared.v3BeginOwnedODAIdentityTransition(ifCurrent: captured) else {
                    throw V3DiagnosticSequenceStopped()
                }
                ownedReservation = reserved
            } else {
                guard v3DiagnosticProvider != .remoteServer || !UserDefaults.standard.useOnDeviceAnisette,
                      AuthManager.shared.v3BeginIdentityTransition(ifCurrent: captured) else {
                    throw V3DiagnosticSequenceStopped()
                }
            }
        } else {
            AuthManager.shared.v3BeginIdentityTransition()
        }
        defer {
            if v3DiagnosticIdentityStamp != nil {
                if let reserved = ownedReservation {
                    let committed = AuthManager.shared.v3CompleteOwnedODAIdentityTransition(reserved)
                    v3DiagnosticCommittedIdentityStamp = committed ?? "revoked-owned-oda-transition"
                    if ownedCredentialCommitSucceeded, let committed {
                        v3RemoteAnisetteLock.withLock { v3OwnedODAIdentityStamp = committed }
                    } else { ownedODA?.context.invalidate() }
                } else {
                    v3DiagnosticCommittedIdentityStamp = AuthManager.shared.v3CompleteIdentityTransitionReturningStamp()
                }
            } else {
                AuthManager.shared.v3CompleteIdentityTransition()
            }
            self.v3RemoteAnisetteAttempt?.authorization?.adoptOwnedTransition(
                    appleID: account.appleID, dsid: session.dsid, token: session.authToken)
        }
        let commitCredentials = {
            try v3LoginStageSync(.credentialCommit) {
                if let candidate = recoveryCandidate {
                    do {
                        try Keychain.shared.writeVerifiedAuthentication(candidate, appleID: account.appleID,
                            dsid: session.dsid, authToken: session.authToken,
                            remoteProvider: self.v3RemoteContextSnapshot() != nil)
                    } catch { throw v3AccountOperationFailure(error, step: .credentialCommit) }
                } else {
                    try Keychain.shared.writeAuthenticationCredentials(appleID: appleID, password: password, dsid: session.dsid, authToken: session.authToken,
                            remoteProvider: self.v3RemoteContextSnapshot() != nil)
                }
            }
        }
        do {
            if let ownedODA {
                guard let reserved = ownedReservation else { throw OwnedODAAuthenticationError.revoked }
                try ownedODA.commitStagedBlob(ownedBlob, reservedStamp: reserved,
                    isCancelled: { self.isCancelled || !self.v3OwnedODASourceUnchanged() }, commitCredentials: commitCredentials,
                    installSession: { AuthManager.shared.session = session })
            } else {
                try commitCredentials()
            }
            ownedCredentialCommitSucceeded = true
        } catch { throw v3AccountOperationFailure(error, step: .credentialCommit) }
        if ownedODA == nil { v3LoginStageSync(.sessionCommit) { AuthManager.shared.session = session } }
        
        return (account, session)
    }

    private func v3ValidateDeferredIdentity(_ result: SignInResult, capturedStamp: String) throws {
        guard !self.isCancelled, !Task.isCancelled else { throw OperationError.cancelled }
        let auth = AuthManager.shared
        let credentials = auth.authenticationSnapshot
        guard V3AuthReadStampPolicy.mayReturn(capturedStamp: capturedStamp,
                currentStamp: auth.v3IdentityStamp, stable: auth.v3IdentityIsStable),
              auth.v3CachedSessionMatchesCurrentRoute(result.session),
              let account = result.team.account, account.identifier == result.session.dsid,
              V3AuthIdentityBindingPolicy.mayUseTeam(sessionOwner: credentials?.appleIDEmailAddress,
                teamOwner: account.appleID),
              let certificate = result.certificate, let der = certificate.x509.data,
              certificate.x509.organizationalUnit == result.team.identifier,
              let active = CertificateManager.shared.activeCertificate,
              active.certificate.x509.data == der,
              // Fresh portal results retain RSA PEM; a reloaded P12 contains DER.
              // Both paths still prove the private key against this exact leaf.
              (V3PendingCertificateKeyProof.matches(certificateDER: der, privateKeyPEM: active.certificate.privateKey) ||
               V3PendingCertificateKeyProof.matches(certificateDER: der, privateKeyDER: active.certificate.privateKey)),
              V3AuthReadStampPolicy.mayReturn(capturedStamp: capturedStamp,
                currentStamp: auth.v3IdentityStamp, stable: auth.v3IdentityIsStable) else {
            throw V3ProvisioningResumeUnavailableError()
        }
    }

    private func finalizeAuthentication(result: Result<SignInResult, Error>) async throws {
        // Final validation may read certificates through the same queued portal path.
        try await ILoaderRemoteAuthentication.$current.withValue(self.v3RemoteContextSnapshot()) {
            try await V3DiagnosticProviderRoute.$current.withValue(self.v3DiagnosticProvider) {
                try await v3LoginStage(.accountFinalize) {
                    try await self.v3WithOwnedODA {
                    try await self.performFinalizeAuthentication(result: result)
                }
                }
            }
        }
    }

    private func performFinalizeAuthentication(result: Result<SignInResult, Error>) async throws {
        self.verboseLog("[SignInOperation] finalizeAuthentication: Starting cleanup...")
        
        switch result {
            case .failure(let error):
                self.debugLog("[SignInOperation] Stage result recorded; private payload omitted.")
                await v3LoginStage(.cleanup) { await self.signInHandler.complete() }
                self.verboseLog("[SignInOperation] finalizeAuthentication: invoked auth complete for .failure case...")
                
            case .success(let result):
                let team = result.team
                let certificate = result.certificate
                let session = result.session

                self.debugLog("[SignInOperation] Stage result recorded; private payload omitted.")
                let deferredIdentityStamp = AuthManager.shared.v3IdentityStamp
                if self.v3DidDeferDeviceSetup {
                    try self.v3ValidateDeferredIdentity(result, capturedStamp: deferredIdentityStamp)
                }
                do {
                    try await self.saveTeamAndAccount(team, makeActive: true)
                } catch {
                    // V3_ACCOUNT_ACTIVATION_PERSISTENCE_V1: never publish activation after a failed save.
                    throw v3AccountOperationFailure(error, step: .activateAccount)
                }
                self.verboseLog("[SignInOperation] finalizeAuthentication: Database updates completed.")
                
                if self.v3DidDeferDeviceSetup {
                    // The checked account transaction above is still mandatory.
                    // Do not resign or enter pairing/device-dependent post-auth UI.
                    try self.v3ValidateDeferredIdentity(result, capturedStamp: deferredIdentityStamp)
                    await v3LoginStage(.cleanup) { await self.signInHandler.complete() }
                    return
                }

                var didResign = false
                if !self.skipResign, let signingCertificate = certificate, !self.skipCertificateProvisioning
                {
                    let signer = ALTSigner(team: team, certificate: signingCertificate)
                    didResign = try await self.validateCodeSign(signer: signer, session: session)
                    self.verboseLog("[SignInOperation] finalizeAuthentication: didResign = \(didResign)")
                }
                if !self.skipHowTos && !didResign && self.requiresPostAuthFlow {
                    await self.signInHandler.resolvePostAuth()
                    self.verboseLog("[SignInOperation] finalizeAuthentication: post auth flow completed...")
                }
                
                await v3LoginStage(.cleanup) { await self.signInHandler.complete() }
                self.verboseLog("[SignInOperation] finalizeAuthentication: invoked auth complete for .success case...")
        }
    }
}

// Persistence and Codesign Validity Check Helpers
private extension SignInOperation {

    private func saveTeamAndAccount(_ altTeam: ALTTeam, makeActive: Bool = false) async throws {
        try await v3LoginStage(.accountSave) {
            try await self.performSaveTeamAndAccount(altTeam, makeActive: makeActive)
        }
    }

    private func performSaveTeamAndAccount(_ altTeam: ALTTeam, makeActive: Bool) async throws {
        let context = self.context.dbBackgroundContext
        let intended = ["account:" + (altTeam.account?.identifier ?? altTeam.identifier),
                        "team:" + altTeam.identifier].sorted()
        do {
            if makeActive {
                let previous = try await v3AccountDatabaseSnapshot()
                try V3AccountDatabaseRecovery.begin(previous: previous, intended: intended)
            }
            try await context.perform {
            let account: Account
            let team: Team
            
            let accountIdentifier = altTeam.account?.identifier ?? altTeam.identifier
            if let tempAccount = Account.first(satisfying: NSPredicate(format: "%K == %@", #keyPath(Account.identifier), accountIdentifier), in: context) {
                account = tempAccount
            } else if let altAccount = altTeam.account {
                account = Account(altAccount, context: context)
            } else {
                let altAccount = ALTAccount(appleID: self.appleIDEmailAddress ?? "", identifier: accountIdentifier)
                account = Account(altAccount, context: context)
            }
            
            if let tempTeam = Team.first(satisfying: NSPredicate(format: "%K == %@", #keyPath(Team.identifier), altTeam.identifier), in: context) {
                team = tempTeam
            } else {
                team = Team(altTeam, account: account, context: context)
            }
            
            if let altAccount = altTeam.account {
                account.update(account: altAccount)
            }

            if let providedEmailAddress = self.appleIDEmailAddress {
                account.appleID = providedEmailAddress
            }
            
            team.update(team: altTeam)
            
            if makeActive {
                // Account
                account.isActiveAccount = true
                let otherAccountsFetchRequest = Account.fetchRequest() as NSFetchRequest<Account>
                otherAccountsFetchRequest.predicate = NSPredicate(format: "%K != %@", #keyPath(Account.identifier), account.identifier)
                let otherAccounts = try context.fetch(otherAccountsFetchRequest)
                for otherAccount in otherAccounts {
                    otherAccount.isActiveAccount = false
                }

                // Team
                team.isActiveTeam = true
                let otherTeamsFetchRequest = Team.fetchRequest() as NSFetchRequest<Team>
                otherTeamsFetchRequest.predicate = NSPredicate(format: "%K != %@", #keyPath(Team.identifier), team.identifier)
                let otherTeams = try context.fetch(otherTeamsFetchRequest)
                for otherTeam in otherTeams {
                    otherTeam.isActiveTeam = false
                }


            }

            try context.save()
            if makeActive {
                let isSparseRestorePatched   = ProcessInfo().sparseRestorePatched
                let isAppLimitDisabled       = UserDefaults.standard.isAppLimitDisabled

                UserDefaults.standard.activeAppsLimit = nil
                if team.type == .free {
                    if !isAppLimitDisabled && isSparseRestorePatched ||
                        isAppLimitDisabled && !isSparseRestorePatched 
                    {
                        UserDefaults.standard.activeAppsLimit = InstalledApp.freeAccountActiveAppsLimit
                    }
                }
            }
            }
            if makeActive {
                let observed = try await v3AccountDatabaseSnapshot()
                guard observed == intended else {
                    throw NSError(domain: "LiveContainerRefresh.Configuration", code: 1011)
                }
                try V3AccountDatabaseRecovery.reconcile(observed: observed)
            }
        } catch {
            await context.perform { context.rollback() }
            if makeActive {
                do { try await v3ReconcileAccountDatabaseStorage() }
                catch { throw V3AccountDatabaseOutcomeUnknownError() }
            }
            throw error
        }
    }
    
    private func validateCodeSign(signer: ALTSigner, session: ALTAppleAPISession) async throws -> Bool {
        self.verboseLog("[SignInOperation] validateCodeSign: entering method")
        guard let appBundle = ALTApplication(fileURL: Bundle.Info.activeBundleURL), 
              let provisioningProfile = appBundle.provisioningProfile else 
        {
            self.verboseLog("[SignInOperation] validateCodeSign: Application bundle or provisioning profile nil, returning false")
            return false
        }
        
        let portalCertificates: [ALTX509Certificate]
        if let cached = self.portalCertificates {
            portalCertificates = cached
        } else {
            let fetched = try await DeveloperPortalProxy.shared.fetchCertificates(team: signer.team)
            self.portalCertificates = fetched
            portalCertificates = fetched
        }
        
        let result = CodeSignValidator.validate(
            runningProfile: provisioningProfile,
            portalCertificates: portalCertificates,
            signerCertificate: signer.certificate.x509,
            signerTeam: signer.team
        )
        
        switch result {
            case .success:
                self.verboseLog("[SignInOperation] validateCodeSign: Validation succeeded, no resign required.")
                return false
                
            case .failure(let reason):
                self.debugLog("[SignInOperation] Signing certificate mismatch detected: \(reason)")
                
                if signer.team.type != .free && (reason == .privateKeyLost || reason == .externalSigner) {
                    self.debugLog("[SignInOperation] Running certificate is still active on the Paid account portal. Skipping resign screen.")
                    return false
                }
                
                let handler = self.signInHandler
                do {
                    return try await handler.resolveResign(mismatchReason: reason, context: self.context)
                } catch {
                    self.debugLog("[SignInOperation] Stage result recorded; private payload omitted.")
                    return false
                }
        }
    }
}

// Team, Certificate Resolution & Device Registration Helpers
private extension SignInOperation {

    private func fetchTeam(for account: ALTAccount, session: ALTAppleAPISession) async throws -> ALTTeam {
        self.verboseLog("[SignInOperation] fetchTeam: Requesting teams from Apple...")
        let teams = try await DeveloperPortalProxy.shared.fetchTeams(for: account)
        
        guard !teams.isEmpty else {
            throw DeveloperPortalError.noTeams
        }
        
        let selectedTeam: ALTTeam
        if teams.count == 1 {
            selectedTeam = teams[0]
        } else {
            self.debugLog("[SignInOperation] Multiple teams found (\(teams.count)). Prompting user for team selection...")
            selectedTeam = try await self.signInHandler.resolveTeam(teams)
        }
        
        self.debugLog("[SignInOperation] Stage result recorded; private payload omitted.")
        return selectedTeam
    }

    private func fetchCertificate(for team: ALTTeam, session: ALTAppleAPISession) async throws -> ALTCertificate {
        if let pending = try Keychain.shared.pendingCertificateCreation() {
            guard self.v3FinishPendingCertificateActivation, pending.purpose == .provisioning,
                  let certificate = try await DeveloperPortalProxy.shared.reconcilePendingCertificateCreation(team: team) else {
                throw V3PendingCertificateCreationError.pending
            }
            return certificate
        }
        guard !self.v3FinishPendingCertificateActivation else {
            throw V3PendingCertificateCreationError.pending
        }
        let portalCertificates = try await DeveloperPortalProxy.shared.fetchCertificates(team: team)
        self.portalCertificates = portalCertificates
        
        let mainBundleCertSerial = Bundle.main.object(forInfoDictionaryKey: Bundle.Info.certificateID) as? String
        
        if let activeCert = CertificateManager.shared.activeCertificate,
           let certificate = portalCertificates.first(where: { $0.serialNumber == activeCert.serialNumber }) 
        {
            var keyStoreCert = activeCert.certificate
            keyStoreCert.machineIdentifier = certificate.machineIdentifier

            if let mainBundleCertSerial = mainBundleCertSerial, 
                mainBundleCertSerial.lowercased() != activeCert.serialNumber.lowercased() 
            {
                self.debugLog("[SignInOperation] Certificate identity details omitted.")
            }
            return keyStoreCert
        }
        
        if let mainBundleCertSerial = mainBundleCertSerial,
           let certificate = portalCertificates.first(where: { $0.serialNumber.lowercased() == mainBundleCertSerial.lowercased() }),
           var cert = CertificateManager.shared.getSignableCertificate(for: mainBundleCertSerial, fallbackPassword: certificate.machineIdentifier) 
        {
            cert.machineIdentifier = certificate.machineIdentifier
            self.debugLog("[SignInOperation] Certificate identity details omitted.")
            return cert
        }
        
        if portalCertificates.isEmpty {
            return try await self.requestCertificate(for: team, session: session)
        } else {
            return try await self.replaceCertificate(portalCertificates: portalCertificates, for: team, session: session)
        }
    }

    private func requestCertificate(for team: ALTTeam, session: ALTAppleAPISession) async throws -> ALTCertificate {
        let deviceName = await UIDevice.current.name
        let accountName = team.account?.firstName ?? team.name
        let machineName: String = "SideStore - \(accountName)'s \(deviceName)"
        self.debugLog("[SignInOperation] Stage result recorded; private payload omitted.")

        do {
            let newPortalCertificate = try await DeveloperPortalProxy.shared.createCertificate(machineName: machineName, team: team, purpose: .provisioning)
            self.debugLog("[SignInOperation] Certificate identity details omitted.")
            
            self.portalCertificates = nil
            return newPortalCertificate
        } catch {
            self.debugLog("[SignInOperation] Stage result recorded; private payload omitted.")
            throw error
        }
    }

    private func replaceCertificate(portalCertificates: [ALTX509Certificate], for team: ALTTeam, session: ALTAppleAPISession) async throws -> ALTCertificate {
        let iosCertificates = portalCertificates.filter { cert in
            let nameLower = cert.name.lowercased()
            return nameLower.contains("ios development") || nameLower.contains("iphone developer")
        }

        self.debugLog("[SignInOperation] replaceCertificate: Starting. Total certs on portal: \(portalCertificates.count), iOS Development certs: \(iosCertificates.count)")
        
        if iosCertificates.isEmpty {
            self.verboseLog("[SignInOperation] replaceCertificate: No iOS Development certificates found on portal. Requesting new...")
            return try await self.requestCertificate(for: team, session: session)
        }
        
        self.debugLog("[SignInOperation] replaceCertificate: Presenting revoke alert for \(iosCertificates.count) iOS Development cert(s)...")
        let action = try await self.signInHandler.resolveRevocation(certificates: iosCertificates, teamType: team.type)
        self.debugLog("[SignInOperation] Stage result recorded; private payload omitted.")
        switch action {
            case .keepExisting:
                self.verboseLog("[SignInOperation] replaceCertificate: Keeping existing, calling requestCertificate...")
                return try await self.requestCertificate(for: team, session: session)
                
            case .revokeSelected(let certsToRevoke):
                self.debugLog("[SignInOperation] replaceCertificate: Revoking \(certsToRevoke.count) selected certificate(s)...")
                var firstError: Error? = nil

                for certificate in certsToRevoke {
                    do {
                        self.verboseLog("[SignInOperation] Certificate identity details omitted.")
                        _ = try await DeveloperPortalProxy.shared.revokeCertificate(certificate, team: team)
                        self.verboseLog("[SignInOperation] replaceCertificate: Revoke succeeded.")
                    } catch {
                        self.debugLog("[SignInOperation] Stage result recorded; private payload omitted.")
                        if firstError == nil {
                            firstError = error
                        }
                    }
                }

                if let error = firstError {
                    self.debugLog("[SignInOperation] replaceCertificate: Error occurred during revocation, throwing...")
                    throw error
                } else {
                    self.debugLog("[SignInOperation] replaceCertificate: Selected certificates successfully revoked. Requesting new certificate...")
                    return try await self.requestCertificate(for: team, session: session)
                }
        }
    }
    
    @discardableResult
    private func registerCurrentDevice(for team: ALTTeam, session: ALTAppleAPISession) async throws -> ALTDevice {
        self.debugLog("[SignInOperation] registerCurrentDevice starting...")
        var deviceQueryError: Error?
        var cause = V3ProvisioningCauseRecorder()
        var deviceUDID: String?
        do {
            await CellularRefreshManager.shared.turnOffDataIfNeeded()
            deviceUDID = try await fetchUDID()
            await CellularRefreshManager.shared.turnOnDataIfNeeded(addOnDelay: 2.0)
        } catch {
            await CellularRefreshManager.shared.turnOnDataIfNeeded(addOnDelay: 2.0)
            deviceQueryError = error
            cause = cause.recording(error, phase: .liveUDID)
            self.debugLog("[SignInOperation] Primary device query failed.")
        }
        
        if deviceUDID == nil || deviceUDID?.isEmpty == true || deviceUDID == "XXXXX-XXXX-XXXXX-XXXX" {
            if deviceQueryError == nil { cause = cause.unverified(phase: .liveUDID) }
            do {
                deviceUDID = try await fetchUDID(useStatic: true)
                if deviceUDID == nil || deviceUDID?.isEmpty == true || deviceUDID == "XXXXX-XXXX-XXXXX-XXXX" {
                    cause = cause.unverified(phase: .fallbackUDID)
                }
            } catch {
                cause = cause.recording(error, phase: .fallbackUDID)
                deviceQueryError = deviceQueryError ?? error
            }
        }
        
        guard let udid = deviceUDID, !udid.isEmpty, udid != "XXXXX-XXXX-XXXXX-XXXX" else {
            self.debugLog("[SignInOperation] Failed to fetch device UDID.")
            cause = cause.unverified(phase: .missingVerifiedID)
            if let deviceQueryError { throw cause.failure(deviceQueryError, phase: .missingVerifiedID) }
            throw cause.failure(OperationError.unknownUDID(reason: "No verified device identifier is available."), phase: .missingVerifiedID)
        }
        self.debugLog("[SignInOperation] Device registration step.")
        
        let devices = try await v3ProvisioningPortalRequest(phase: .listDevices, previous: cause) {
            try await DeveloperPortalProxy.shared.fetchDevices(for: team, types: .all)
        }
        if let device = devices.first(where: { $0.identifier.caseInsensitiveCompare(udid) == .orderedSame }) {
            self.debugLog("[SignInOperation] Device registration step.")
            return device
        } else {
            let deviceName = await MainActor.run { UIDevice.current.name }
            self.debugLog("[SignInOperation] Device registration step.")
            let device = try await v3ProvisioningPortalRequest(phase: .registerDevice, previous: cause) {
                try await DeveloperPortalProxy.shared.registerDevice(name: deviceName, identifier: udid, type: DeveloperPortalProxy.currentDeviceType, team: team)
            }
            self.debugLog("[SignInOperation] Device registration step.")
            return device
        }
    }
}

// LOGIN_STAGE_OBSERVER_V1: typed finite metadata only, preserve original errors and cancellation.
func v3LoginStage<T>(_ stage: LoginDiagnosticStage, perform: () async throws -> T) async rethrows -> T {
    let span = LoginDiagnosticTrace.current?.begin(stage)
    do {
        let result = try await perform()
        span?.finish(.succeeded)
        return result
    } catch {
        span?.finish(.failed, reason: v3IsAuthCancellation(error) ? .cancelled : .none, error: error)
        throw error
    }
}

func v3LoginStageSync<T>(_ stage: LoginDiagnosticStage, perform: () throws -> T) rethrows -> T {
    let span = LoginDiagnosticTrace.current?.begin(stage)
    do {
        let result = try perform()
        span?.finish(.succeeded)
        return result
    } catch {
        span?.finish(.failed, reason: v3IsAuthCancellation(error) ? .cancelled : .none, error: error)
        throw error
    }
}

// V3_PROVISIONING_CAUSE_PRODUCER_V1: observe actual boundaries without recovery changes.
// No identifiers, provider text, dynamic type/domain names or userInfo values enter pc1.
private struct V3ProvisioningPortalMetadata: Sendable {
    let http: Int?
    let result: Int?
    let provider: String?
    static let unavailable = Self(http: nil, result: nil, provider: nil)
}

private final class V3ProvisioningPortalObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var http: Int?
    private var result: Int?
    private var provider: String?
    func recordHTTP(_ status: Int?, provider: String?) {
        lock.lock(); defer { lock.unlock() }
        http = status.flatMap { (100...599).contains($0) ? $0 : nil }
        self.provider = provider.flatMap {
            $0.utf8.prefix(65).count <= 64 && V3ProvisioningCauseDiagnostic.providerCodes.contains($0) ? $0 : nil
        }
    }
    func recordResult(_ value: Int) {
        lock.lock(); defer { lock.unlock() }
        result = (-2147483648...2147483647).contains(value) ? value : nil
    }
    func snapshot() -> V3ProvisioningPortalMetadata {
        lock.lock(); defer { lock.unlock() }
        return V3ProvisioningPortalMetadata(http: http, result: result, provider: provider)
    }
}

private func v3ProvisioningPortalRequest<T>(phase: V3ProvisioningCauseDiagnostic.Phase,
    previous: V3ProvisioningCauseRecorder, operation: () async throws -> T) async throws -> T {
    let observation = V3ProvisioningPortalObservation()
    let previousResponse = SideSignPortalDiagnostics.responseObserver
    let previousResult = SideSignPortalDiagnostics.resultCodeObserver
    do {
        return try await SideSignPortalDiagnostics.$responseObserver.withValue({ status, provider in
            observation.recordHTTP(status, provider: provider)
            previousResponse?(status, provider)
        }) {
            try await SideSignPortalDiagnostics.$resultCodeObserver.withValue({ result in
                observation.recordResult(result)
                previousResult?(result)
            }) { try await operation() }
        }
    } catch {
        throw previous.recording(error, phase: phase, metadata: observation.snapshot()).failure(error, phase: phase)
    }
}

private struct V3ProvisioningCauseRecorder {
    private struct Chain {
        let rows: [[String]]
        let truncated: Bool
        let unknown: Bool
        let cycle: Bool
    }
    private let chains: [Chain]
    init() { chains = [] }
    private init(chains: [Chain]) { self.chains = chains }

    func unverified(phase: V3ProvisioningCauseDiagnostic.Phase) -> Self {
        let row = [phase.rawValue, "state", "unverifiedIdentifier", "-", "-", "-", "-",
                   "unobserved", "unavailable", "unavailable", "-", "-", "0"]
        return Self(chains: chains + [Chain(rows: [row], truncated: false, unknown: false, cycle: false)])
    }
    func recording(_ error: Error, phase: V3ProvisioningCauseDiagnostic.Phase,
                   metadata: V3ProvisioningPortalMetadata = .unavailable) -> Self {
        var current: Error? = error
        var rows: [[String]] = []
        var seen = Set<ObjectIdentifier>()
        var cycle = false
        var unknown = false
        var depth = 0
        var visited = 0
        while let value = current, depth < 4, visited < 8 {
            visited += 1
            // Only explicit owned wrappers, not Mirror or arbitrary associated values.
            if let wrapper = value as? V3ProvisioningCauseError { current = wrapper.underlying; continue }
            if let wrapper = value as? V3AccountOperationError { current = wrapper.underlying; continue }
            if let wrapper = value as? V3AuthenticationPhaseError { current = wrapper.underlying; continue }
            if let wrapper = value as? V3AnisetteAttemptError { current = wrapper.underlying; continue }
            let row = Self.row(value, phase: phase, metadata: depth == 0 ? metadata : .unavailable, depth: depth)
            rows.append(row)
            unknown = unknown || row[1] == "unknown" || row[2] == "other" || row[2] == "unknown"
            depth += 1
            if let wrapper = value as? MinimuxerServiceError { current = wrapper.error; continue }
            if let wrapper = value as? ALTWrappedError { current = wrapper.wrappedError; continue }
            // NSError's documented causal link is the only userInfo key inspected.
            // Recognized Swift enums do not have NSError causal links.
            if row[1] == "unknown" || row[1] == "native" || row[1] == "url" {
                let native = value as NSError
                let identity = ObjectIdentifier(native)
                if !seen.insert(identity).inserted { cycle = true; rows.removeLast(); current = nil; break }
                if let next = native.userInfo[NSUnderlyingErrorKey] as? Error {
                    let nextIdentity = ObjectIdentifier(next as NSError)
                    if seen.contains(nextIdentity) { cycle = true; current = nil; break }
                    current = next
                } else { current = nil }
            } else { current = nil }
        }
        if rows.isEmpty {
            rows = [Self.row(V3ProvisioningUnknownCause(), phase: phase, metadata: metadata, depth: 0)]
            unknown = true
        }
        return Self(chains: chains + [Chain(rows: rows, truncated: current != nil, unknown: unknown, cycle: cycle)])
    }
    func failure(_ error: Error, phase: V3ProvisioningCauseDiagnostic.Phase) -> Error {
        // Retain the caller's selected primary error; never promote fallback errors.
        // Cancellation stays the original error, as before this observer existed.
        if v3IsAuthCancellation(error) { return error }
        return V3ProvisioningCauseError(underlying: error, provisioningCause: encoded(phase: phase))
    }
    func encoded(phase: V3ProvisioningCauseDiagnostic.Phase) -> String {
        // Reserve one row per actual boundary before adding underlying-chain rows.
        // A deep live-query error must not hide a separate fallback failure.
        let roots = chains.compactMap { $0.rows.first }
        let descendants = chains.flatMap { Array($0.rows.dropFirst()) }
        let all = roots + descendants
        var rows = Array(all.prefix(V3ProvisioningCauseDiagnostic.maximumRows))
        var truncated = all.count > rows.count || chains.contains { $0.truncated }
        let unknown = chains.contains { $0.unknown }
        let cycle = chains.contains { $0.cycle }
        while !rows.isEmpty {
            let encoded = ["pc1", phase.rawValue, truncated ? "1" : "0", unknown ? "1" : "0", cycle ? "1" : "0",
                rows.map { $0.joined(separator: ",") }.joined(separator: ";")].joined(separator: "|")
            if let safe = V3ProvisioningCauseDiagnostic.validated(encoded) { return safe }
            rows.removeLast()
            truncated = true
        }
        return V3ProvisioningCauseDiagnostic.rejected
    }

    private static func row(_ error: Error, phase: V3ProvisioningCauseDiagnostic.Phase,
                            metadata: V3ProvisioningPortalMetadata, depth: Int) -> [String] {
        var type = "unknown", kind = "unknown", code = "-", shape = "unobserved"
        var mime = "unavailable", size = "unavailable", expected = "-", key = "-"
        var http = metadata.http.map(String.init) ?? "-"
        if error is CancellationError { type = "cancellation"; kind = "cancelled" }
        else if error is MinimuxerServiceError { type = "wrapper"; kind = "minimuxerService" }
        else if error is ALTWrappedError { type = "wrapper"; kind = "altWrapped" }
        else if let operation = error as? OperationError {
            type = "operation"
            switch operation {
            case .noInstalledApps: kind = "noInstalledApps"
            case .noSources: kind = "noSources"
            case .notAuthenticated: kind = "notAuthenticated"
            case .timedOut: kind = "timedOut"
            case .unableToConnectSideJIT: kind = "unableToConnectSideJIT"
            case .unableToRespondSideJITDevice: kind = "unableToRespondSideJITDevice"
            case .unknownResult: kind = "unknownResult"
            case .cacheClearError: kind = "cacheClearError"
            case .certificateExpired: kind = "certificateExpired"
            case .certificateRevoked: kind = "certificateRevoked"
            case .customCertificateExpired: kind = "customCertificateExpired"
            case .customCertificateRevoked: kind = "customCertificateRevoked"
            case .forbidden: kind = "forbidden"
            case .invalidApp: kind = "invalidApp"
            case .invalidPairingFile: kind = "invalidPairingFile"
            case .invalidParameters: kind = "invalidParameters"
            case .invalidResponse: kind = "invalidResponse"
            case .invalidVPN: kind = "invalidVPN"
            case .minimuxerNotStarted: kind = "minimuxerNotStarted"
            case .missingAppBundle: kind = "missingAppBundle"
            case .missingAppGroup: kind = "missingAppGroup"
            case .missingInfoPlist: kind = "missingInfoPlist"
            case .missingProvisioningProfile: kind = "missingProvisioningProfile"
            case .missingUpdate: kind = "missingUpdate"
            case .noConnection: kind = "noConnection"
            case .noDevice: kind = "noDevice"
            case .noVPN: kind = "noVPN"
            case .notReachable: kind = "notReachable"
            case .openAppFailed: kind = "openAppFailed"
            case .pairingNotComplete: kind = "pairingNotComplete"
            case .pledgeInactive: kind = "pledgeInactive"
            case .SideJITIssue: kind = "SideJITIssue"
            case .unknownUDID: kind = "unknownUDID"
            case .unknown: kind = "unknown"
            case .appNotFound: kind = "appNotFound"
            case .invalidOperationContext: kind = "invalidOperationContext"
            case .maximumAppIDLimitReached: kind = "maximumAppIDLimitReached"
            case .sourceNotAdded: kind = "sourceNotAdded"
            case .serverNotFound: kind = "serverNotFound"
            case .connectionFailed: kind = "connectionFailed"
            case .provisioningError: kind = "provisioningError"
            case .certificateChanged: kind = "certificateChanged"
            }
        } else if let minimuxer = error as? MinimuxerError {
            type = "minimuxer"
            switch minimuxer {
            case .noDevice: kind = "noDevice"
            case .noConnection: kind = "noConnection"
            case .notReachable: kind = "notReachable"
            case .noVPN: kind = "noVPN"
            case .invalidVPN: kind = "invalidVPN"
            case .invalidPairing: kind = "invalidPairing"
            case .notStarted: kind = "notStarted"
            case .pairingNotLoaded: kind = "pairingNotLoaded"
            case .connectionModeNotConfigured: kind = "connectionModeNotConfigured"
            case .createCoreDevice: kind = "createCoreDevice"
            case .createLockdown: kind = "createLockdown"
            case .getLockdownValue: kind = "getLockdownValue"
            case .connect: kind = "connect"
            case .noService: kind = "noService"
            default: kind = "other"
            }
        } else if let portal = error as? DeveloperPortalError {
            type = "portal"
            switch portal {
            case .unknown: kind = "unknown"
            case .invalidParameters: kind = "invalidParameters"
            case .incorrectCredentials: kind = "incorrectCredentials"
            case .noTeams: kind = "noTeams"
            case .appSpecificPasswordRequired: kind = "appSpecificPasswordRequired"
            case .invalidDeviceID: kind = "invalidDeviceID"
            case .deviceAlreadyRegistered: kind = "deviceAlreadyRegistered"
            case .invalidCertificateRequest: kind = "invalidCertificateRequest"
            case .certificateDoesNotExist: kind = "certificateDoesNotExist"
            case .invalidAppIDName: kind = "invalidAppIDName"
            case .invalidBundleIdentifier: kind = "invalidBundleIdentifier"
            case .bundleIdentifierUnavailable: kind = "bundleIdentifierUnavailable"
            case .appIDDoesNotExist: kind = "appIDDoesNotExist"
            case .maximumAppIDLimitReached: kind = "maximumAppIDLimitReached"
            case .invalidAppGroup: kind = "invalidAppGroup"
            case .appGroupDoesNotExist: kind = "appGroupDoesNotExist"
            case .invalidProvisioningProfileIdentifier: kind = "invalidProvisioningProfileIdentifier"
            case .provisioningProfileDoesNotExist: kind = "provisioningProfileDoesNotExist"
            case .requiresTwoFactorAuthentication: kind = "requiresTwoFactorAuthentication"
            case .userCancelled: kind = "userCancelled"
            case .incorrectVerificationCode: kind = "incorrectVerificationCode"
            case .authenticationHandshakeFailed: kind = "authenticationHandshakeFailed"
            case .invalidAnisetteData: kind = "invalidAnisetteData"
            case .tooManyCertificates: kind = "tooManyCertificates"
            case .tooManyAttempts: kind = "tooManyAttempts"
            case .accountRepairRequired: kind = "accountRepairRequired"
            case .invalid2FAResponse: kind = "invalid2FAResponse"
            }
        } else if let server = error as? ServerError {
            type = "server"
            switch server {
            case .underlyingError(let value, _):
                kind = "underlyingError"
                // -1 is the detail-only sentinel, not an observed Apple code.
                if value != -1 { code = safeNumber(value) }
            case .badServerResponse(_, let payload):
                kind = "badServerResponse"; (shape, size) = payloadMetadata(payload)
            case .invalidResponseFormat(let payload, let context):
                kind = "invalidResponseFormat"; (shape, size) = payloadMetadata(payload)
                if let context {
                    shape = V3ProvisioningCauseDiagnostic.shapes.contains(context.shape.rawValue) ? context.shape.rawValue : "unobserved"
                    mime = V3ProvisioningCauseDiagnostic.mimes.contains(context.mime.rawValue) ? context.mime.rawValue : "unavailable"
                    if let status = context.httpStatus, (100...599).contains(status) { http = String(status) }
                }
            case .missingKey(let missing, let payload):
                kind = "missingKey"; key = safeKey(missing); (shape, size) = payloadMetadata(payload)
            }
        } else if let decoding = error as? DecodingError {
            type = "decoding"
            switch decoding {
            case .typeMismatch(let value, let context):
                kind = "typeMismatch"; expected = expectedType(value)
                key = context.codingPath.last.map { safeKey($0.stringValue) } ?? "-"
            case .valueNotFound(let value, let context):
                kind = "valueNotFound"; expected = expectedType(value)
                key = context.codingPath.last.map { safeKey($0.stringValue) } ?? "-"
            case .keyNotFound(let missing, _): kind = "keyNotFound"; key = safeKey(missing.stringValue)
            case .dataCorrupted(let context):
                kind = "dataCorrupted"; key = context.codingPath.last.map { safeKey($0.stringValue) } ?? "-"
            @unknown default: kind = "other"
            }
        } else {
            let native = error as NSError
            switch native.domain {
            case NSURLErrorDomain: type = "url"; kind = "transport"; code = safeNumber(native.code)
            case NSPOSIXErrorDomain: type = "native"; kind = "posix"; code = safeNumber(native.code)
            case NSCocoaErrorDomain: type = "native"; kind = "cocoa"; code = safeNumber(native.code)
            case NSOSStatusErrorDomain: type = "native"; kind = "osStatus"; code = safeNumber(native.code)
            default: break // No arbitrary domain, type name, bridge ordinal or payload.
            }
        }
        return [phase.rawValue, type, kind, code, metadata.result.map(safeNumber) ?? "-", http,
            metadata.provider ?? "-", shape, mime, size, expected, key, String(depth)]
    }
    private static func safeNumber(_ value: Int) -> String {
        (-2147483648...2147483647).contains(value) ? String(value) : "-"
    }
    private static func safeKey(_ key: String) -> String {
        // Do not retain the key/path even when it contains an account identifier.
        key.utf8.prefix(65).count <= 64 && V3ProvisioningCauseDiagnostic.codingKeys.contains(key) && key != "-" ? key : "other"
    }
    private static func expectedType(_ type: Any.Type) -> String {
        if type == String.self { return "string" }
        if type == Int.self || type == Int64.self || type == Int32.self || type == UInt.self || type == UInt64.self || type == UInt32.self { return "integer" }
        if type == Bool.self { return "boolean" }
        if type == Double.self || type == Float.self || type == Decimal.self { return "number" }
        if type == Data.self { return "data" }
        if type == Date.self { return "date" }
        return "other"
    }
    private static func payloadMetadata(_ payload: String) -> (String, String) {
        // Bound work, not only output. Never create Data from a large raw response.
        let count = payload.utf8.prefix(4097).count
        let size = count == 0 ? "empty" : count <= 256 ? "1to256" : count <= 4096 ? "257to4096" : "over4096"
        guard count > 0, count <= 4096 else { return ("unobserved", size) }
        let data = Data(payload.utf8)
        if let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            return (object is [String: Any] ? "jsonDictionary" : object is [Any] ? "jsonArray" : "jsonScalar", size)
        }
        if let object = try? PropertyListSerialization.propertyList(from: data, format: nil) {
            return (object is [String: Any] ? "plistDictionary" : object is [Any] ? "plistArray" : "plistScalar", size)
        }
        return ("unrecognized", size)
    }
}

private struct V3ProvisioningUnknownCause: Error {}

// Capture before account unwrapping. Missing evidence is not guessed from error text.
func v3ProvisioningCauseContext(_ error: Error) -> String? {
    var current: Error? = error
    var seen = Set<ObjectIdentifier>()
    for _ in 0..<8 {
        guard let value = current else { return nil }
        if let wrapper = value as? V3ProvisioningCauseError {
            return V3ProvisioningCauseDiagnostic.validated(wrapper.provisioningCause) ?? V3ProvisioningCauseDiagnostic.rejected
        }
        if let wrapper = value as? V3AccountOperationError { current = wrapper.underlying }
        else if let wrapper = value as? V3AuthenticationPhaseError { current = wrapper.underlying }
        else if let wrapper = value as? V3AnisetteAttemptError { current = wrapper.underlying }
        else if let wrapper = value as? MinimuxerServiceError { current = wrapper.error }
        else if let wrapper = value as? ALTWrappedError { current = wrapper.wrappedError }
        else {
            let native = value as NSError
            guard seen.insert(ObjectIdentifier(native)).inserted else { return nil }
            current = native.userInfo[NSUnderlyingErrorKey] as? Error
        }
    }
    return nil
}

// Caller restricts this to provisioning source steps. It never claims a boundary.
func v3UnobservedProvisioningCause(_ error: Error) -> String {
    V3ProvisioningCauseRecorder().recording(error, phase: .unobserved).encoded(phase: .unobserved)
}
