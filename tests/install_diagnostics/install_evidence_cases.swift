// Executed against the maintained declarations: V3InstallFailureBoundary,
// V3InstallMutationEvidence, V3InstallEvidence,
// CombinedFailure.applyingInstallEvidence, V3DirectInstallEvidencePolicy and
// V3MutationReconciliationPolicy. Every injected value is a finite scalar.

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
func check(_ condition: Bool, _ name: String) {
    precondition(condition, name)
    executed += 1
}

let correlation = UUID().uuidString

// Every install sub-stage selects an existing wire stage; none invents one.
for boundary in V3InstallFailureBoundary.allCases {
    switch boundary {
    case .packaging:
        check(boundary.stage == .filePreparation, "packaging stage")
        check(!boundary.mayHaveMutated, "packaging pre-mutation")
    case .provisioning:
        check(boundary.stage == .signing && boundary.sourceStep == .provisioningProfileFetch, "provisioning boundary")
        check(!boundary.mayHaveMutated, "provisioning pre-mutation")
    case .signing:
        check(boundary.stage == .signing && boundary.sourceStep == .localCodeSigning, "signing boundary")
        check(!boundary.mayHaveMutated, "signing pre-mutation")
    case .transport:
        check(boundary.stage == .installation && boundary.sourceStep == nil, "transport boundary")
        check(!boundary.mayHaveMutated, "transport pre-mutation")
    case .installationDispatch, .acknowledgment:
        check(boundary.stage == .installation && boundary.mayHaveMutated, "dispatch mutation")
    case .verification:
        check(boundary.stage == .refreshVerification && boundary.mayHaveMutated, "verification mutation")
    case .reconciliation:
        check(boundary.stage == .persistence && boundary.sourceStep == .refreshRecordUpdate, "reconciliation boundary")
        check(boundary.mayHaveMutated, "reconciliation mutation")
    }
    check(V3InstallRecoveryAction.allCases.contains(boundary.recoveryAction), "boundary recovery finite")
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
    check(V3InstallFailureBoundary.forPipelineStep(step) == expected, "step boundary \(step)")
}

// The shared mutation rule closes Retry on both sides of the install gate:
// a dispatched change with an unproven outcome reconciles, a pre-dispatch or
// settled one keeps its honest disposition.
check(V3MutationReconciliationPolicy.requiresReadback(operation: "install",
    stage: CombinedFailure.Stage.installation.rawValue, code: "failed", retryable: nil),
    "unproven installation requires readback")
check(V3MutationReconciliationPolicy.requiresReadback(operation: "refresh",
    stage: CombinedFailure.Stage.refreshVerification.rawValue, code: "missingResult", retryable: nil),
    "unproven refresh verification requires readback")
check(V3MutationReconciliationPolicy.requiresReadback(operation: "update",
    stage: CombinedFailure.Stage.persistence.rawValue, code: "interrupted", retryable: true),
    "an interruption after dispatch is never retried on a retryable guess")
check(!V3MutationReconciliationPolicy.requiresReadback(operation: "install",
    stage: CombinedFailure.Stage.signing.rawValue, code: "failed", retryable: nil),
    "a pre-dispatch failure is not a mutation risk")
check(!V3MutationReconciliationPolicy.requiresReadback(operation: "install",
    stage: CombinedFailure.Stage.installation.rawValue, code: "failed", retryable: false),
    "a proven non-retryable failure is settled evidence")

// A pre-mutation boundary proves no native install call ran. The record says
// so explicitly, and a missing observation is never encoded as "no".
for boundary in [V3InstallFailureBoundary.packaging, .provisioning, .signing, .transport] {
    let evidence = V3InstallMutationEvidence(
        verification: fixtureVerification(false, acknowledged: false), boundary: boundary)
    check(evidence.retry == .notRequired, "\(boundary) retry not required")
    check(!evidence.requiresReconciliation, "\(boundary) needs no reconciliation")
    check(evidence.admitted == false && evidence.dispatched == false &&
          evidence.acknowledged == false, "\(boundary) proven pre-dispatch")
    check(evidence.verified == nil, "\(boundary) never invents verification")
    check(evidence.retrySafety == nil, "\(boundary) mutation question undecided")
    let record = evidence.evidence(boundary: boundary)
    check(record.origin == .pipeline, "\(boundary) origin is the pipeline")
    check(record.retry == .notRequired && record.recovery == boundary.recoveryAction,
          "\(boundary) recovery reaches record")
    check(record.technicalDetails.contains("install_origin=pipeline"),
          "\(boundary) origin reaches export")
    check(record.technicalDetails.contains("install_boundary=\(boundary.rawValue)"),
          "\(boundary) boundary reaches export")
    check(!V3MutationReconciliationPolicy.requiresReadback(operation: "install",
        stage: boundary.stage.rawValue, code: "failed", retryable: nil, installEvidence: record),
        "\(boundary) does not trigger a device readback")
}

// No boundary and no record: the outcome is unknown, never absent.
let unknown = V3InstallMutationEvidence(verification: nil, boundary: nil)
check(unknown.retry == .unknown && unknown.requiresReconciliation, "unknown stays uncertain")
check(unknown.retrySafety == nil, "unknown mutation state stays unknown")
check(unknown.dispatched == nil && unknown.acknowledged == nil, "missing observation is not absence")
let unknownRecord = unknown.evidence(boundary: nil)
check(unknownRecord.technicalDetails.contains("mutation_dispatched=unknown"), "unknown dispatch token")
check(unknownRecord.technicalDetails.contains("retry_safe=unknown"), "unknown retry token")
check(V3MutationReconciliationPolicy.requiresReadback(operation: "install",
    stage: CombinedFailure.Stage.installation.rawValue, code: "failed", retryable: nil,
    installEvidence: unknownRecord), "unknown install blocks retry")

// Admission at the dispatch boundary without any record is fail-closed.
let admitted = V3InstallMutationEvidence(verification: nil, boundary: .installationDispatch)
check(admitted.admitted == true && admitted.retry == .blocked, "admitted without record is blocked")
check(admitted.dispatched == nil, "admission does not invent dispatch")

// The owned record can still prove no call started even at the dispatch boundary.
let recordedNoDispatch = V3InstallMutationEvidence(
    verification: fixtureVerification(false, acknowledged: false), boundary: .installationDispatch)
check(recordedNoDispatch.admitted == false && recordedNoDispatch.retry == .notRequired,
      "owned record proves pre-dispatch")
// A malformed ack-without-dispatch record is normalized fail-closed, never exported.
let contradictory = V3InstallMutationEvidence(
    verification: fixtureVerification(false, acknowledged: true), boundary: .installationDispatch)
check(contradictory.dispatched == true && contradictory.retry == .blocked,
      "ack implies dispatch")
check(V3InstallEvidence(encoded: contradictory.evidence(boundary: .acknowledgment).encoded) != nil,
      "normalized record remains decodable")
// No boundary but an owned record is still usable evidence.
let recordOnly = V3InstallMutationEvidence(
    verification: fixtureVerification(false, acknowledged: false), boundary: nil)
check(recordOnly.retry == .notRequired, "record alone can prove pre-dispatch")

// Dispatch without an acknowledgment is a possible lost ACK: no blind retry.
let dispatched = V3InstallMutationEvidence(
    verification: fixtureVerification(true, acknowledged: false), boundary: .installationDispatch)
check(dispatched.dispatched == true && dispatched.acknowledged == false &&
      dispatched.requiresReconciliation, "dispatched stays blocked")
check(dispatched.retry == .blocked && dispatched.retrySafety == false, "lost ack blocks retry")
check(dispatched.resolvedBoundary(observed: .installationDispatch) == .acknowledgment, "dispatch resolves to ack boundary")
check(dispatched.code == .missingResult, "dispatched call has no result")
let dispatchedRecord = dispatched.evidence(boundary: .acknowledgment)
check(dispatchedRecord.technicalDetails.contains("install_stage=post_dispatch"), "post-dispatch stage")
check(dispatchedRecord.technicalDetails.contains("mutation_acknowledged=no"), "ack absence exported")
check(dispatchedRecord.technicalDetails.contains("retry_safe=no"), "blocked retry exported")
check(dispatchedRecord.technicalDetails.contains("install_recovery=reconcileDevice"), "reconcile recovery exported")

// An acknowledgment is not verification.
let acknowledged = V3InstallMutationEvidence(
    verification: fixtureVerification(true, acknowledged: true), boundary: .installationDispatch)
check(acknowledged.acknowledged == true && acknowledged.verified == false, "ack is not verification")
check(acknowledged.retry == .blocked, "acknowledged stays blocked")
check(acknowledged.resolvedBoundary(observed: .installationDispatch) == .verification, "ack resolves to verification")
check(acknowledged.evidence(boundary: .verification).technicalDetails.contains("mutation_verified=no"),
      "unverified acknowledgement exported")

// Verification requires a matched store, a valid certificate and an observed renewal.
let verified = V3InstallMutationEvidence(
    verification: fixtureVerification(true, acknowledged: true, store: .matched,
        renewal: .extended, certificate: "valid"), boundary: .verification)
check(verified.verified == true, "verified record")
check(verified.evidence(boundary: .verification).recovery == .reloadStatus, "verified recovery reloads status")
let halfVerified = V3InstallMutationEvidence(
    verification: fixtureVerification(true, acknowledged: true, store: .matched,
        renewal: .unknown, certificate: "valid"), boundary: .verification)
check(halfVerified.verified == false, "partial verification is not verified")

// A preparation failure that never created the pipeline context is provably
// pre-dispatch, but only because the driver task did not exist.
let neverStarted = V3InstallMutationEvidence(verification: nil, boundary: nil, pipelineStarted: false)
check(neverStarted.retry == .notRequired, "unstarted pipeline needs no readback")
check(neverStarted.admitted == false && neverStarted.dispatched == false &&
      neverStarted.acknowledged == false, "unstarted pipeline cannot mutate")
check(!neverStarted.requiresReconciliation, "unstarted is not a mutation risk")
let neverStartedRecord = neverStarted.evidence(boundary: nil)
check(neverStartedRecord.origin == .preparation, "unstarted origin is preparation")
check(neverStartedRecord.technicalDetails.contains("install_origin=preparation"),
      "unstarted origin reaches export")
check(neverStartedRecord.recovery == .reloadStatus, "unstarted recovery reloads status")
check(!V3MutationReconciliationPolicy.requiresReadback(operation: "install",
    stage: CombinedFailure.Stage.installation.rawValue, code: "failed", retryable: nil,
    installEvidence: neverStartedRecord), "unstarted install does not offer reconciliation")

// Rebuilding the failure keeps the correlation, the specific stage and the
// native provenance, and records the bounded install evidence on the wire.
let base = CombinedFailure(operation: "install", stage: .installation, code: .failed,
    id: correlation, underlying: NSError(domain: "SyntheticInstallBoundary", code: 9))
let annotated = base.applyingInstallEvidence(boundary: .acknowledgment, evidence: dispatched)
check(annotated.correlationID == correlation, "correlation preserved")
check(annotated.stage == .installation && annotated.code == .missingResult, "dispatch classification")
check(annotated.retryable == false, "annotated retry closed")
check(annotated.underlyingDomain == "SyntheticInstallBoundary" && annotated.underlyingCode == 9,
      "native provenance preserved")
check(annotated.installContext == dispatchedRecord, "evidence attached")
check(CombinedFailure.decode(annotated.wire, expectedID: correlation)?.installContext == dispatchedRecord,
      "evidence survives the wire allowlist")
var malformedEvidenceWire = annotated.wire
malformedEvidenceWire["installContext"] = "v1|b=transport"
let retainedPrimary = CombinedFailure.decode(malformedEvidenceWire, expectedID: correlation)
check(retainedPrimary != nil && retainedPrimary?.correlationID == correlation,
      "malformed optional evidence keeps the primary failure")
check(retainedPrimary?.installContext == nil, "malformed optional evidence is dropped")

// A more specific stage is never overwritten by the boundary.
let pairing = CombinedFailure(operation: "install", stage: .pairing, code: .failed,
    id: correlation, underlying: NSError(domain: "SyntheticInstallBoundary", code: 7),
    safeCause: .invalidPairingFile)
let preserved = pairing.applyingInstallEvidence(boundary: .transport, evidence:
    V3InstallMutationEvidence(verification: nil, boundary: .signing))
check(preserved.stage == .pairing && preserved.safeCause == .invalidPairingFile, "specific stage preserved")
check(preserved.installContext?.boundary == .transport, "boundary still recorded")

// Each of the eight boundaries reaches the exported record with its stage, and
// only a proven pre-dispatch record reopens the retry gate.
for boundary in V3InstallFailureBoundary.allCases {
    let verification: V3RefreshVerification?
    switch boundary {
    case .packaging, .provisioning, .signing, .transport:
        verification = fixtureVerification(false, acknowledged: false)
    case .installationDispatch:
        verification = fixtureVerification(true, acknowledged: false)
    case .acknowledgment, .verification, .reconciliation:
        verification = fixtureVerification(true, acknowledged: true)
    }
    let evidence = V3InstallMutationEvidence(verification: verification, boundary: boundary)
    let resolved = evidence.resolvedBoundary(observed: boundary)
    let failure = CombinedFailure(operation: "install", stage: resolved?.stage ?? .installation,
        id: correlation, sourceStep: resolved?.sourceStep)
        .applyingInstallEvidence(boundary: resolved, evidence: evidence)
    let exported = CombinedFailure.decode(failure.wire, expectedID: correlation)
    check(exported?.installContext == failure.installContext, "\(boundary) survives decode")
    check(exported?.installContext?.technicalDetails.contains("install_boundary=") == true,
          "\(boundary) boundary exported")
    if evidence.retry == .notRequired {
        check(!V3MutationReconciliationPolicy.requiresReadback(operation: "install",
            stage: exported?.stage.rawValue ?? "", code: "failed", retryable: nil,
            installEvidence: exported?.installContext), "\(boundary) retry gate open")
    } else {
        check(V3MutationReconciliationPolicy.requiresReadback(operation: "install",
            stage: exported?.stage.rawValue ?? "", code: "failed", retryable: nil,
            installEvidence: exported?.installContext), "\(boundary) retry gate closed")
    }
}

// The decoder accepts only the exact finite grammar. A malformed or
// contradictory record is dropped in full rather than repaired.
let validRecord = "v1|o=pipeline|b=transport|a=no|d=no|k=no|v=unknown|r=notRequired|x=checkConnection"
let parsedValid = V3InstallEvidence(encoded: validRecord)
check(parsedValid != nil, "baseline record valid")
check(parsedValid?.origin == .pipeline, "baseline origin")
check(V3InstallEvidence(encoded: "v1|o=pipeline|b=installationDispatch|a=yes|d=yes|k=no|v=unknown|r=blocked|x=reconcileDevice") != nil,
      "post-dispatch record valid")
let rejectedRecords = [
    "",
    "v0|o=pipeline|b=transport|a=no|d=no|k=no|v=unknown|r=notRequired|x=checkConnection",
    "v1|b=transport|a=no|d=no|k=no|v=unknown|r=notRequired|x=checkConnection",
    "v1|o=pipeline|b=transport|a=no|d=no|k=no|v=unknown|r=notRequired",
    "v1|o=pipeline|b=transport|a=no|d=no|k=no|v=unknown|r=notRequired|x=checkConnection|z=extra",
    "v1|o=pipeline|b=transport|a=no|d=no|k=no|v=unknown|r=notRequired|x=checkConnection|b=signing",
    "v1|o=pipeline|b=elsewhere|a=no|d=no|k=no|v=unknown|r=notRequired|x=checkConnection",
    "v1|o=nowhere|b=transport|a=no|d=no|k=no|v=unknown|r=notRequired|x=checkConnection",
    "v1|o=pipeline|b=transport|a=maybe|d=no|k=no|v=unknown|r=notRequired|x=checkConnection",
    "v1|o=pipeline|b=dispatch|a=yes|d=no|k=no|v=unknown|r=blocked|x=reconcileDevice",
    "v1|o=pipeline|b=dispatch|a=no|d=yes|k=no|v=unknown|r=blocked|x=reconcileDevice",
    "v1|o=pipeline|b=installationDispatch|a=yes|d=yes|k=no|v=yes|r=blocked|x=reconcileDevice",
    "v1|o=pipeline|b=transport|a=yes|d=yes|k=no|v=unknown|r=notRequired|x=checkConnection",
    String(repeating: "v1|", count: 80)
]
for (index, record) in rejectedRecords.enumerated() {
    check(V3InstallEvidence(encoded: record) == nil, "malformed record \(index) rejected")
}

// The terminal qualification keeps ACK separate from verification and
// withholds an unqualified retry after dispatch.
let ackOnly = fixtureApply([fixtureEvidence(true, true)])
check(ackOnly["renewalVerified"] as? Bool == false, "ack is not renewal proof")
check(ackOnly["verification"] != nil, "ack evidence retained")
let lostAck = fixtureApply([fixtureEvidence(true, false)])
check(lostAck["outcomeUnknown"] as? Bool == true, "lost ack is unknown")
check(lostAck["retryable"] as? Bool == false, "lost ack is not retryable")
let beforeDispatch = fixtureApply([fixtureEvidence(false, false)], state: "failed")
check(beforeDispatch["outcomeUnknown"] == nil, "pre-dispatch is not unknown")
check(beforeDispatch["retryable"] == nil, "pre-dispatch does not invent retryability")
let renewed = fixtureApply([fixtureEvidence(true, true, store: "matched",
    renewal: "extended", certificate: "valid")])
check(renewed["renewalVerified"] as? Bool == true, "verified renewal retained")
let malformed = fixtureApply([["version": true, "mutationDispatched": true,
    "installAcknowledged": true, "profileStore": "matched", "renewal": "extended",
    "certificate": "valid"]])
check(malformed["outcomeUnknown"] as? Bool == true && malformed["verification"] == nil,
      "malformed evidence is unknown")

// The final retry gate consumes the record: only a proven pre-dispatch state
// keeps Retry available, and every uncertain state stays behind reconciliation.
func fixtureDetails(_ failure: CombinedFailure) -> V3OperationFailureDetails {
    V3OperationFailureDetails(failure)
}

let transportDetails = fixtureDetails(base.applyingInstallEvidence(boundary: .transport,
    evidence: V3InstallMutationEvidence(verification: nil, boundary: .transport)))
check(transportDetails.retryDisposition == .prerequisite, "transport is a prerequisite, not a mutation")
check(transportDetails.recoveryDestination == "connection", "transport recovery points at connection")
check(!transportDetails.requiresReconciliation, "transport needs no device readback")

let signingDetails = fixtureDetails(base.applyingInstallEvidence(boundary: .signing,
    evidence: V3InstallMutationEvidence(verification: nil, boundary: .signing)))
check(signingDetails.retryDisposition == .prerequisite, "signing is a prerequisite")
check(signingDetails.recoveryDestination == "certificates", "signing recovery points at certificates")

let dispatchDetails = fixtureDetails(base.applyingInstallEvidence(boundary: .installationDispatch,
    evidence: V3InstallMutationEvidence(verification: nil, boundary: .installationDispatch)))
check(dispatchDetails.retryDisposition == .blocked, "dispatch without evidence blocks retry")
check(dispatchDetails.requiresReconciliation, "dispatch without evidence reconciles")

let unknownDetails = fixtureDetails(base.applyingInstallEvidence(boundary: nil,
    evidence: V3InstallMutationEvidence(verification: nil, boundary: nil)))
check(unknownDetails.retryDisposition == .blocked, "unknown mutation state blocks retry")
check(unknownDetails.requiresReconciliation, "unknown mutation state reconciles")

let preparationDetails = fixtureDetails(base.applyingInstallEvidence(boundary: nil,
    evidence: V3InstallMutationEvidence(verification: nil, boundary: nil, pipelineStarted: false)))
check(preparationDetails.retryDisposition == .unknown, "preparation keeps retryability unknown")
check(!preparationDetails.requiresReconciliation, "preparation is not a mutation")

let noEvidence = fixtureDetails(base)
check(noEvidence.retryDisposition == .blocked, "no record after installation blocks retry")
check(noEvidence.requiresReconciliation, "no record after installation reconciles")

// V3_CLONE_EXTENSION_IDENTITY_V1: the production rebase changes only the
// leading parent. The negative control executes the historical global
// replacement spelling and shows it corrupting a repeated parent in the suffix.
let cloneParent = "com.example.clone"
let cloneSuffix = ".com.example.clone.widget"
let cloneChild = cloneParent + cloneSuffix
check(V3ExtensionIdentifier.rebase(cloneChild, from: cloneParent, to: "com.example.target")
    == "com.example.target" + cloneSuffix, "clone rebase leading parent")
check(cloneChild.replacingOccurrences(of: cloneParent, with: "com.example.target")
    == "com.example.target.com.example.target.widget",
    "negative control demonstrates global replacement")
check(V3ExtensionIdentifier.rebase("com.example.unrelated.widget",
    from: cloneParent, to: "com.example.target") == nil, "unrelated extension rejected")

print("INSTALL_EVIDENCE_PASS cases=\(executed)")
