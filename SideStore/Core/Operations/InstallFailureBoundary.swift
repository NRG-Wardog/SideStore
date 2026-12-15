//
//  InstallFailureBoundary.swift
//  SideStore
//
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation

// V3_INSTALL_FAILURE_BOUNDARIES_V1: one finite responsibility token per
// observable installation sub-stage. The token selects an existing wire
// Stage/SourceStep and is exported in the host technical context; it never
// invents native evidence.
//
// SourceStep is a two-process wire contract (the embedded host decodes it), so
// this deliberately does not append cases there. A sub-stage whose existing
// vocabulary is not literally accurate stays source_step=unknown instead of
// borrowing a refresh step that would misdescribe it.
enum V3InstallFailureBoundary: String, CaseIterable {
    case packaging
    case provisioning
    case signing
    case transport
    case installationDispatch
    case acknowledgment
    case verification
    case reconciliation

    var stage: CombinedFailure.Stage {
        switch self {
        case .packaging: return .filePreparation
        case .provisioning, .signing: return .signing
        case .transport, .installationDispatch, .acknowledgment: return .installation
        case .verification: return .refreshVerification
        case .reconciliation: return .persistence
        }
    }

    // Only steps whose existing vocabulary is literally accurate are mapped.
    var sourceStep: CombinedFailure.SourceStep? {
        switch self {
        case .provisioning: return .provisioningProfileFetch
        case .signing: return .localCodeSigning
        case .reconciliation: return .refreshRecordUpdate
        case .packaging, .transport, .installationDispatch, .acknowledgment, .verification:
            return nil
        }
    }

    // Everything from the native install call onward may have changed the
    // device. Packaging, provisioning, signing and AFC transfer cannot.
    var mayHaveMutated: Bool {
        switch self {
        case .installationDispatch, .acknowledgment, .verification, .reconciliation:
            return true
        case .packaging, .provisioning, .signing, .transport:
            return false
        }
    }

    // V3_INSTALL_EVIDENCE_WIRE_V1: finite recovery vocabulary. Presentation
    // consumes retry first; this names the concrete next action when a
    // boundary-specific row is rendered. The token crosses the process
    // boundary; the prose stays local to each process.
    var recoveryAction: V3InstallRecoveryAction {
        switch self {
        case .packaging: return .rebuildPackage
        case .provisioning: return .reviewProvisioning
        case .signing: return .reviewSigning
        case .transport: return .checkConnection
        case .installationDispatch, .acknowledgment: return .reconcileDevice
        case .verification, .reconciliation: return .reloadStatus
        }
    }

    static func forPipelineStep(_ step: PipelineStep) -> Self? {
        switch step {
        case .createIPA, .exportResignedIPA:
            return .packaging
        case .fetchProvisioningProfiles:
            return .provisioning
        case .updateAppCertificate, .verifyCertificate, .embedSigningCert,
             .resignApp, .cacheSigningCert:
            return .signing
        case .sendApp:
            return .transport
        case .installApp:
            return .installationDispatch
        case .cacheResignedMetadata:
            return .reconciliation
        default:
            return nil
        }
    }

    // A last recorded phase is weaker than a step marker, but it is still a
    // finite observation and keeps a terminal failure out of "unknown".
    static func forPhase(_ phase: V3OperationPhase) -> Self? {
        switch phase {
        case .preparingIPA, .preparingInstallation: return .packaging
        case .fetchingProvisioningProfile: return .provisioning
        case .preparingSigning, .signing, .verifying: return .signing
        case .transferringToDevice: return .transport
        case .installing: return .installationDispatch
        case .cleaningUp: return .reconciliation
        default: return nil
        }
    }
}

// The recovery token is the only recovery text that crosses the process
// boundary. Each process owns its own prose for these finite values.
enum V3InstallRecoveryAction: String, CaseIterable {
    case rebuildPackage
    case reviewProvisioning
    case reviewSigning
    case checkConnection
    case reconcileDevice
    case reloadStatus

    var destination: String? {
        switch self {
        case .rebuildPackage: return "ipa"
        case .reviewProvisioning, .reviewSigning: return "certificates"
        case .checkConnection: return "connection"
        case .reconcileDevice, .reloadStatus: return nil
        }
    }
}

// V3_INSTALL_EVIDENCE_WIRE_V1: the mutation lifecycle is a bounded record that
// is validated identically by both processes. Absence is encoded as "unknown",
// never as "no": a missing observation must not claim that no mutation ran.
enum V3InstallRetryDisposition: String, CaseIterable {
    case notRequired
    case blocked
    case unknown
}

// Whether the failure was observed before the install pipeline existed or
// inside it. This is the one fact that separates a preparation refusal from an
// unproven device mutation.
enum V3InstallOrigin: String, CaseIterable {
    case preparation
    case pipeline
}

public struct V3InstallEvidence: Equatable {
    static let maximumBytes = 192

    let origin: V3InstallOrigin
    let boundary: V3InstallFailureBoundary?
    let admitted: Bool?
    let dispatched: Bool?
    let acknowledged: Bool?
    let verified: Bool?
    let retry: V3InstallRetryDisposition
    let recovery: V3InstallRecoveryAction

    init(origin: V3InstallOrigin, boundary: V3InstallFailureBoundary?,
         admitted: Bool?, dispatched: Bool?, acknowledged: Bool?, verified: Bool?,
         retry: V3InstallRetryDisposition, recovery: V3InstallRecoveryAction) {
        self.origin = origin
        self.boundary = boundary
        self.admitted = admitted
        self.dispatched = dispatched
        self.acknowledged = acknowledged
        self.verified = verified
        self.retry = retry
        self.recovery = recovery
    }

    private static func token(_ value: Bool?) -> String {
        guard let value else { return "unknown" }
        return value ? "yes" : "no"
    }

    // The double optional distinguishes a malformed token (nil) from the
    // legitimate "unknown" token (.some(nil)).
    private static func parse(_ value: String?) -> Bool?? {
        switch value {
        case "yes": return .some(true)
        case "no": return .some(false)
        case "unknown": return .some(nil)
        default: return nil
        }
    }

    private static func consistent(admitted: Bool?, dispatched: Bool?,
                                   acknowledged: Bool?, verified: Bool?,
                                   retry: V3InstallRetryDisposition) -> Bool {
        if acknowledged == true && dispatched != true { return false }
        if dispatched == true && admitted != true { return false }
        if admitted == false && (dispatched == true || acknowledged == true) { return false }
        if verified == true && acknowledged != true { return false }
        switch retry {
        case .notRequired:
            return admitted == false && dispatched == false && acknowledged == false
        case .blocked:
            return !(admitted == false && dispatched == false && acknowledged == false)
        case .unknown:
            return admitted == nil && dispatched == nil && acknowledged == nil
        }
    }

    var encoded: String {
        ["v1",
         "o=" + origin.rawValue,
         "b=" + (boundary?.rawValue ?? "unknown"),
         "a=" + Self.token(admitted),
         "d=" + Self.token(dispatched),
         "k=" + Self.token(acknowledged),
         "v=" + Self.token(verified),
         "r=" + retry.rawValue,
         "x=" + recovery.rawValue].joined(separator: "|")
    }

    init?(encoded: String) {
        guard encoded.utf8.count <= Self.maximumBytes else { return nil }
        let parts = encoded.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 9, parts[0] == "v1" else { return nil }
        var values: [String: String] = [:]
        for part in parts.dropFirst() {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, values[String(pair[0])] == nil else { return nil }
            values[String(pair[0])] = String(pair[1])
        }
        guard values.count == 8,
              let origin = values["o"].flatMap(V3InstallOrigin.init(rawValue:)),
              let rawBoundary = values["b"],
              let admitted = Self.parse(values["a"]),
              let dispatched = Self.parse(values["d"]),
              let acknowledged = Self.parse(values["k"]),
              let verified = Self.parse(values["v"]),
              let retry = values["r"].flatMap(V3InstallRetryDisposition.init(rawValue:)),
              let recovery = values["x"].flatMap(V3InstallRecoveryAction.init(rawValue:)) else {
            return nil
        }
        let boundary: V3InstallFailureBoundary?
        if rawBoundary == "unknown" {
            boundary = nil
        } else if let parsed = V3InstallFailureBoundary(rawValue: rawBoundary) {
            boundary = parsed
        } else {
            return nil
        }
        guard Self.consistent(admitted: admitted, dispatched: dispatched,
                              acknowledged: acknowledged, verified: verified,
                              retry: retry) else { return nil }
        self.init(origin: origin, boundary: boundary, admitted: admitted,
                  dispatched: dispatched, acknowledged: acknowledged, verified: verified,
                  retry: retry, recovery: recovery)
    }

    var technicalDetails: String {
        let installStage: String
        if dispatched == true || acknowledged == true {
            installStage = "post_dispatch"
        } else if retry == .notRequired {
            installStage = "pre_dispatch"
        } else {
            installStage = "unknown"
        }
        let retrySafety: String
        switch retry {
        case .notRequired: retrySafety = "not_required"
        case .blocked: retrySafety = "no"
        case .unknown: retrySafety = "unknown"
        }
        return "install_origin=\(origin.rawValue)" +
            " install_boundary=\(boundary?.rawValue ?? "unknown")" +
            " install_stage=\(installStage)" +
            " mutation_admitted=\(Self.token(admitted))" +
            " mutation_dispatched=\(Self.token(dispatched))" +
            " mutation_acknowledged=\(Self.token(acknowledged))" +
            " mutation_verified=\(Self.token(verified))" +
            " retry_safe=\(retrySafety)" +
            " install_recovery=\(recovery.rawValue)"
    }
}

// V3_INSTALL_MUTATION_EVIDENCE_V1: the mutation lifecycle is derived from the
// owned verification record, the last recorded pipeline boundary and whether
// the pipeline ever started. It never turns a missing observation into "no".
struct V3InstallMutationEvidence: Equatable {
    let origin: V3InstallOrigin
    var admitted: Bool?
    var dispatched: Bool?
    var acknowledged: Bool?
    var verified: Bool?

    init(verification: V3RefreshVerification?, boundary: V3InstallFailureBoundary?,
         pipelineStarted: Bool = true) {
        origin = pipelineStarted ? .pipeline : .preparation
        if !pipelineStarted {
            // No driver task was ever created, so this session could not have
            // reached the native install call.
            admitted = false
            dispatched = false
            acknowledged = false
            verified = nil
            return
        }
        if let verification {
            dispatched = verification.mutationDispatched
            acknowledged = verification.installAcknowledged
        } else if boundary?.mayHaveMutated == false {
            // Every pre-mutation boundary precedes the single native install
            // call of the direct install pipeline.
            dispatched = false
            acknowledged = false
        } else {
            dispatched = nil
            acknowledged = nil
        }
        // An acknowledgment can only exist after a dispatch. A malformed owned
        // record is normalized in the fail-closed direction, never exported as
        // an impossible combination that the host would reject wholesale.
        if acknowledged == true { dispatched = true }
        if dispatched == true || acknowledged == true {
            admitted = true
        } else if let verification, !verification.mutationDispatched {
            // The owned record is authoritative that no native call started.
            admitted = false
        } else if let boundary {
            admitted = boundary.mayHaveMutated
        } else {
            admitted = nil
        }
        if admitted == false {
            dispatched = false
            acknowledged = false
        }
        if let verification, verification.installAcknowledged {
            let renewalObserved: Bool
            switch verification.renewal {
            case .extended, .unchanged: renewalObserved = true
            case .shortened, .unknown: renewalObserved = false
            }
            verified = verification.profileStore == .matched &&
                verification.certificate == "valid" && renewalObserved
        } else {
            verified = nil
        }
    }

    // true means the device may already have changed and must be reconciled.
    var requiresReconciliation: Bool {
        !(admitted == false && dispatched == false && acknowledged == false)
    }

    var retry: V3InstallRetryDisposition {
        if !requiresReconciliation { return .notRequired }
        if admitted == true || dispatched == true || acknowledged == true { return .blocked }
        return .unknown
    }

    // false is fail-closed for any attempt with positive admission, dispatch
    // or acknowledgment evidence. nil keeps a genuinely unknown mutation state
    // unknown; the bounded record still blocks the host retry.
    var retrySafety: Bool? {
        if admitted == true || dispatched == true || acknowledged == true { return false }
        return nil
    }

    // The mutation record outranks a weaker phase label, but a later observed
    // boundary (verification, reconciliation) is never rewritten as dispatch.
    // Without any observed phase, an acknowledged call only proves that the
    // failure happened after the install returned; it does not prove where.
    func resolvedBoundary(observed: V3InstallFailureBoundary?) -> V3InstallFailureBoundary? {
        if acknowledged == true {
            guard let observed else { return nil }
            if [.verification, .reconciliation].contains(observed) { return observed }
            return .verification
        }
        if dispatched == true {
            if let observed, [.acknowledgment, .verification, .reconciliation].contains(observed) { return observed }
            return .acknowledgment
        }
        return observed
    }

    // A dispatched native call that threw has no returned result. This is a
    // fact about the reply, not a claim that the device mutation failed.
    var code: CombinedFailure.Code? {
        dispatched == true && acknowledged != true ? .missingResult : nil
    }

    func evidence(boundary: V3InstallFailureBoundary?) -> V3InstallEvidence {
        let recovery: V3InstallRecoveryAction
        if retry == .notRequired {
            recovery = boundary?.recoveryAction ?? .reloadStatus
        } else if verified == true {
            recovery = .reloadStatus
        } else {
            recovery = .reconcileDevice
        }
        return V3InstallEvidence(origin: origin, boundary: boundary, admitted: admitted,
            dispatched: dispatched, acknowledged: acknowledged, verified: verified,
            retry: retry, recovery: recovery)
    }

    var technicalFields: String {
        evidence(boundary: nil).technicalDetails
    }
}

extension CombinedFailure {
    // Rebuild with the finite install observations while retaining every
    // existing classification. A more specific stage (pairing, authentication,
    // network, file preparation) always wins over the step boundary.
    func applyingInstallEvidence(boundary: V3InstallFailureBoundary?,
                                 evidence: V3InstallMutationEvidence) -> CombinedFailure {
        let resolvedStage: Stage
        if let boundary, [.command, .installation].contains(stage) {
            resolvedStage = boundary.stage
        } else {
            resolvedStage = stage
        }
        let installEvidence = evidence.evidence(boundary: boundary)
        return CombinedFailure(
            operation: operation, stage: resolvedStage, code: evidence.code ?? code,
            id: correlationID,
            underlying: NSError(domain: underlyingDomain, code: underlyingCode),
            retryable: evidence.retrySafety ?? retryable,
            safeCause: safeCause, sourceStep: sourceStep ?? boundary?.sourceStep,
            signingContext: signingContext, launchContext: launchContext,
            installContext: installEvidence)
    }
}
