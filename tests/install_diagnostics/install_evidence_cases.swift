// Executed against the maintained declarations: V3InstallFailureBoundary,
// V3InstallMutationEvidence, CombinedFailure.applyingInstallEvidence and
// V3DirectInstallEvidencePolicy. Every injected value is a finite scalar.

func fixtureVerification(_ dispatched: Bool = true, acknowledged: Bool = true,
                         store: V3RefreshVerification.ProfileStore = .unavailable,
                         renewal: V3RefreshVerification.Renewal = .unknown,
                         certificate: String = "unknown") -> V3RefreshVerification {
    var value = V3RefreshVerification()
    value.mutationDispatched = dispatched
    value.installAcknowledged = acknowledged
    value.profileStore = store
    value.renewal = renewal
    value.certificate = certificate
    return value
}

func fixtureEvidence(_ dispatched: Bool = true, _ acknowledged: Bool = true,
                     store: String = "unavailable", renewal: String = "unknown",
                     certificate: String = "unknown") -> [String: Any] {
    ["version": 1, "mutationDispatched": dispatched, "installAcknowledged": acknowledged,
     "profileStore": store, "renewal": renewal, "certificate": certificate]
}

func fixtureApply(_ observations: [[String: Any]], state: String = "completed",
                  kind: String = "install", started: Bool = true) -> [String: Any] {
    V3DirectInstallEvidencePolicy.applying(["state": state, "stopConfirmed": true],
        kind: kind, observations: observations, operationStarted: started)
}

var executed = 0

// Every install sub-stage selects an existing wire stage; none invents one.
for boundary in V3InstallFailureBoundary.allCases {
    switch boundary {
    case .packaging:
        precondition(boundary.stage == .filePreparation)
        precondition(!boundary.mayHaveMutated)
    case .provisioning:
        precondition(boundary.stage == .signing && boundary.sourceStep == .provisioningProfileFetch)
        precondition(!boundary.mayHaveMutated)
    case .signing:
        precondition(boundary.stage == .signing && boundary.sourceStep == .localCodeSigning)
        precondition(!boundary.mayHaveMutated)
    case .transport:
        precondition(boundary.stage == .installation && boundary.sourceStep == nil)
        precondition(!boundary.mayHaveMutated)
    case .installationDispatch, .acknowledgment:
        precondition(boundary.stage == .installation && boundary.mayHaveMutated)
    case .verification:
        precondition(boundary.stage == .refreshVerification && boundary.mayHaveMutated)
    case .reconciliation:
        precondition(boundary.stage == .persistence && boundary.sourceStep == .refreshRecordUpdate)
        precondition(boundary.mayHaveMutated)
    }
    precondition(boundary.recovery?.isEmpty == false)
    executed += 1
}

// The pipeline step mapping covers each executable install step exactly once.
let stepExpectations: [(PipelineStep, V3InstallFailureBoundary?)] = [
    (.createIPA, .packaging), (.exportResignedIPA, .packaging),
    (.fetchProvisioningProfiles, .provisioning),
    (.resignApp, .signing), (.verifyCertificate, .signing), (.updateAppCertificate, .signing),
    (.sendApp, .transport), (.installApp, .installationDispatch),
    (.cacheResignedMetadata, .reconciliation),
    (.downloadApp, nil), (.verifyApp, nil), (.stageApp, nil), (.userCustomization, nil),
    (.cleanStagedApp, nil), (.refreshApp, nil)
]
for (step, expected) in stepExpectations {
    precondition(V3InstallFailureBoundary.forPipelineStep(step) == expected,
                 "unexpected boundary for \(step)")
    executed += 1
}

// The shared mutation rule closes Retry on both sides of the install gate:
// a dispatched change with an unproven outcome reconciles, a pre-dispatch or
// settled one keeps its honest disposition.
precondition(V3MutationReconciliationPolicy.requiresReadback(operation: "install",
    stage: CombinedFailure.Stage.installation.rawValue, code: "failed", retryable: nil))
precondition(V3MutationReconciliationPolicy.requiresReadback(operation: "refresh",
    stage: CombinedFailure.Stage.refreshVerification.rawValue, code: "missingResult", retryable: nil))
precondition(V3MutationReconciliationPolicy.requiresReadback(operation: "update",
    stage: CombinedFailure.Stage.persistence.rawValue, code: "interrupted", retryable: true),
    "an interruption after dispatch is never retried on a retryable guess")
precondition(!V3MutationReconciliationPolicy.requiresReadback(operation: "install",
    stage: CombinedFailure.Stage.signing.rawValue, code: "failed", retryable: nil),
    "a pre-dispatch failure is not a mutation risk")
precondition(!V3MutationReconciliationPolicy.requiresReadback(operation: "install",
    stage: CombinedFailure.Stage.installation.rawValue, code: "failed", retryable: false),
    "a proven non-retryable failure is settled evidence")
executed += 1

// Pre-mutation boundaries decide retry from their own evidence only.
for boundary in [V3InstallFailureBoundary.packaging, .provisioning, .signing, .transport] {
    let evidence = V3InstallMutationEvidence(
        verification: fixtureVerification(false, acknowledged: false), boundary: boundary)
    precondition(evidence.retrySafety == nil)
    precondition(!evidence.admitted && !evidence.dispatched && !evidence.acknowledged && !evidence.verified)
    executed += 1
}

// Dispatch without an acknowledgment is a possible lost ACK: no blind retry.
let dispatched = V3InstallMutationEvidence(
    verification: fixtureVerification(true, acknowledged: false), boundary: .installationDispatch)
precondition(dispatched.dispatched && !dispatched.acknowledged && !dispatched.verified)
precondition(dispatched.retrySafety == false)
precondition(dispatched.resolvedBoundary(observed: .installationDispatch) == .acknowledgment)
executed += 1

// An acknowledgment is not verification.
let acknowledged = V3InstallMutationEvidence(
    verification: fixtureVerification(true, acknowledged: true), boundary: .installationDispatch)
precondition(acknowledged.acknowledged && !acknowledged.verified)
precondition(acknowledged.retrySafety == false)
precondition(acknowledged.resolvedBoundary(observed: .installationDispatch) == .verification)
executed += 1

// Verification requires a matched store, a valid certificate and an observed renewal.
let verified = V3InstallMutationEvidence(
    verification: fixtureVerification(true, acknowledged: true, store: .matched,
        renewal: .extended, certificate: "valid"), boundary: .verification)
precondition(verified.verified)
let halfVerified = V3InstallMutationEvidence(
    verification: fixtureVerification(true, acknowledged: true, store: .matched,
        renewal: .unknown, certificate: "valid"), boundary: .verification)
precondition(!halfVerified.verified)
executed += 2

// Admission without any verification record is fail-closed.
let admitted = V3InstallMutationEvidence(verification: nil, boundary: .installationDispatch)
precondition(admitted.admitted && admitted.retrySafety == false)
let preDispatch = V3InstallMutationEvidence(verification: nil, boundary: .signing)
precondition(!preDispatch.admitted && preDispatch.retrySafety == nil)
executed += 2

// Rebuilding the failure keeps the correlation, the specific stage and the
// native provenance, and records the bounded install evidence in host context.
let correlation = UUID().uuidString
let base = CombinedFailure(operation: "install", stage: .installation, code: .failed,
    id: correlation, underlying: NSError(domain: "SyntheticInstallBoundary", code: 9))
let annotated = base.applyingInstallEvidence(boundary: .acknowledgment, evidence: dispatched)
precondition(annotated.correlationID == correlation)
precondition(annotated.stage == .installation && annotated.code == .missingResult)
precondition(annotated.retryable == false)
precondition(annotated.underlyingDomain == "SyntheticInstallBoundary" && annotated.underlyingCode == 9)
precondition(annotated.requestContext?.contains("install_boundary=acknowledgment") == true)
precondition(annotated.requestContext?.contains("mutation_dispatched=yes") == true)
precondition(annotated.requestContext?.contains("retry_safe=no") == true)
// An acknowledged call has a result; it is only unverified.
let acknowledgedFailure = base.applyingInstallEvidence(boundary: .verification, evidence: acknowledged)
precondition(acknowledgedFailure.code == .failed)
let pairing = CombinedFailure(operation: "install", stage: .pairing, code: .failed,
    id: correlation, underlying: NSError(domain: "SyntheticInstallBoundary", code: 7),
    safeCause: .invalidPairingFile)
let preserved = pairing.applyingInstallEvidence(boundary: .transport, evidence: preDispatch)
precondition(preserved.stage == .pairing && preserved.safeCause == .invalidPairingFile)
executed += 3

// The terminal qualification keeps ACK separate from verification and
// withholds an unqualified retry after dispatch.
let ackOnly = fixtureApply([fixtureEvidence(true, true)])
precondition(ackOnly["renewalVerified"] as? Bool == false)
precondition(ackOnly["verification"] != nil)
let lostAck = fixtureApply([fixtureEvidence(true, false)])
precondition(lostAck["outcomeUnknown"] as? Bool == true)
precondition(lostAck["retryable"] as? Bool == false)
let beforeDispatch = fixtureApply([fixtureEvidence(false, false)], state: "failed")
precondition(beforeDispatch["outcomeUnknown"] == nil)
precondition(beforeDispatch["retryable"] == nil)
let renewed = fixtureApply([fixtureEvidence(true, true, store: "matched",
    renewal: "extended", certificate: "valid")])
precondition(renewed["renewalVerified"] as? Bool == true)
let malformed = fixtureApply([["version": true, "mutationDispatched": true,
    "installAcknowledged": true, "profileStore": "matched", "renewal": "extended",
    "certificate": "valid"]])
precondition(malformed["outcomeUnknown"] as? Bool == true && malformed["verification"] == nil)
executed += 5

// V3_CLONE_EXTENSION_IDENTITY_V1: the production rebase changes only the
// leading parent. The negative control executes the historical global
// replacement spelling and shows it corrupting a repeated parent in the suffix.
let cloneParent = "com.example.clone"
let cloneSuffix = ".com.example.clone.widget"
let cloneChild = cloneParent + cloneSuffix
precondition(V3ExtensionIdentifier.rebase(cloneChild, from: cloneParent, to: "com.example.target")
    == "com.example.target" + cloneSuffix)
precondition(cloneChild.replacingOccurrences(of: cloneParent, with: "com.example.target")
    == "com.example.target.com.example.target.widget",
    "negative control must demonstrate the global-replacement defect")
precondition(V3ExtensionIdentifier.rebase("com.example.unrelated.widget",
    from: cloneParent, to: "com.example.target") == nil)
executed += 3

print("INSTALL_EVIDENCE_PASS cases=\(executed)")
