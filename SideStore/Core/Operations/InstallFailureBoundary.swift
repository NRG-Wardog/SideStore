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

    // Finite recovery vocabulary for the install boundaries. Presentation
    // consumes retrySafety first; this names the concrete next action when a
    // boundary-specific row is rendered.
    var recovery: String? {
        switch self {
        case .packaging:
            return "Select the app again so SideStore can rebuild its signed package."
        case .provisioning:
            return "Copy Diagnostics and review the selected certificate and provisioning profiles before retrying."
        case .signing:
            return "Copy Diagnostics and review the app's signing identity before retrying."
        case .transport:
            return "Check the device connection and LocalDevVPN, then start a new attempt. This step did not install anything."
        case .installationDispatch, .acknowledgment, .verification, .reconciliation:
            return "Check whether the app is installed and whether its expiration changed before starting another attempt. Do not repeat the installation until its state is known."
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

// V3_INSTALL_MUTATION_EVIDENCE_V1: the mutation lifecycle is derived from the
// existing V3RefreshVerification wire. No new serialized field is introduced.
struct V3InstallMutationEvidence: Equatable {
    var admitted: Bool
    var dispatched: Bool
    var acknowledged: Bool
    var verified: Bool

    init(verification: V3RefreshVerification?, boundary: V3InstallFailureBoundary?) {
        dispatched = verification?.mutationDispatched ?? false
        acknowledged = verification?.installAcknowledged ?? false
        admitted = boundary?.mayHaveMutated == true || dispatched || acknowledged
        verified = verification.map {
            $0.installAcknowledged && $0.profileStore == .matched &&
                $0.certificate == "valid" && ($0.renewal == .extended || $0.renewal == .unchanged)
        } ?? false
    }

    // nil means the evidence does not decide; false is fail-closed for any
    // attempt that may already have changed the device.
    var retrySafety: Bool? {
        if dispatched || acknowledged { return false }
        if admitted { return false }
        return nil
    }

    // The mutation record outranks the last progress phase: an acknowledged
    // install is not still "dispatching", and a dispatched one is not still
    // "transferring".
    func resolvedBoundary(observed: V3InstallFailureBoundary?) -> V3InstallFailureBoundary? {
        if acknowledged { return .verification }
        if dispatched { return .acknowledgment }
        return observed
    }

    // A dispatched native call that threw has no returned result. This is a
    // fact about the reply, not a claim that the device mutation failed.
    var code: CombinedFailure.Code? {
        dispatched && !acknowledged ? .missingResult : nil
    }

    var technicalFields: String {
        "install_stage=\((dispatched || acknowledged) ? "post_dispatch" : "pre_dispatch")" +
            " mutation_admitted=\(admitted ? "yes" : "no")" +
            " mutation_dispatched=\(dispatched ? "yes" : "no")" +
            " mutation_acknowledged=\(acknowledged ? "yes" : "no")" +
            " mutation_verified=\(verified ? "yes" : "no")" +
            " retry_safe=\(retrySafety.map { $0 ? "yes" : "no" } ?? "unknown")"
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
        var annotated = CombinedFailure(
            operation: operation, stage: resolvedStage, code: evidence.code ?? code, id: correlationID,
            underlying: NSError(domain: underlyingDomain, code: underlyingCode),
            retryable: evidence.retrySafety ?? retryable,
            safeCause: safeCause, sourceStep: sourceStep ?? boundary?.sourceStep,
            signingContext: signingContext, launchContext: launchContext)
        let stageFields = (boundary.map { "install_boundary=\($0.rawValue) " } ?? "") +
            evidence.technicalFields
        annotated.requestContext = [requestContext, stageFields]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return annotated
    }
}
