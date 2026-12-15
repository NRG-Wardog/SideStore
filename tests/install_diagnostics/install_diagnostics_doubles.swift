// Minimal model shells for the executable install-boundary fixture. The
// declarations under test (V3DirectInstallEvidencePolicy,
// V3InstallFailureBoundary, V3InstallMutationEvidence, V3InstallEvidence) are
// the maintained production sources; only their SDK-heavy surroundings are
// doubled here.
import Foundation
import CoreFoundation

enum V3OperationPhase: String, CaseIterable {
    case working, preparing, preparingIPA, verifying, preparingSigning
    case fetchingProvisioningProfile, signing, preparingInstallation
    case transferringToDevice, installing, cleaningUp
}

enum PipelineStep {
    case createIPA, exportResignedIPA, fetchProvisioningProfiles, updateAppCertificate
    case verifyCertificate, embedSigningCert, resignApp, cacheSigningCert
    case sendApp, installApp, cacheResignedMetadata
    case downloadApp, verifyApp, stageApp, userCustomization, cleanStagedApp, refreshApp
}

struct V3RefreshVerification {
    enum ProfileStore: String { case matched, mismatch, unavailable }
    enum Renewal: String { case extended, unchanged, shortened, unknown }
    var profileStore: ProfileStore = .unavailable
    var renewal: Renewal = .unknown
    var certificate = "unknown"
    var installAcknowledged = true
    var mutationDispatched = true
}

struct CombinedFailure {
    enum Stage: String {
        case command, installation, signing, filePreparation, refreshVerification
        case persistence, pairing, network, authentication
    }
    enum Code: String { case failed, cancelled, missingResult }
    enum SafeCause: String {
        case invalidPairingFile, catalogSourceUnavailable, responseEncodingFailed, responseTooLarge
        case certificateUnavailable, provisioningProfileUnavailable, operationInProgress
        case responseCapacityUnavailable, authResponseCapacityUnavailable
        case sourceNetworkFailure, sourceInvalidManifest, sourcePersistenceUnverified
        case sourceInvalidURL, sourceAddBusy, catalogUnavailable, pairingRequired
        case staleRefreshAttempt, signingNetworkConnectionLost, signingNetworkTimedOut
        case signingNetworkUnavailable, appIDLimitReached
        case networkConnectionLost, networkTimedOut, networkUnavailable
        case wifiUnavailable, localDevVPNUnavailable
        case sourceBlocked, sourceChangedID, sourceDuplicate, sourceUnsupported
        case sourceValidationFailed, sourceRemoveBusy
    }
    enum SourceStep: String {
        case provisioningProfileFetch, certificateValidation, localCodeSigning
        case refreshApplication, refreshRecordUpdate, certificateSelection, refreshReadiness
        case sourceDownload, manifestParsing
    }

    let operation: String
    let stage: Stage
    let code: Code
    let correlationID: String
    let underlyingDomain: String
    let underlyingCode: Int
    let retryable: Bool?
    let safeCause: SafeCause?
    let sourceStep: SourceStep?
    let signingContext: [String: String]
    let launchContext: String?
    let installContext: V3InstallEvidence?
    var requestContext: String?

    init(operation: String, stage: Stage, code: Code = .failed, id: String,
         underlying: Error? = nil, retryable: Bool? = nil, safeCause: SafeCause? = nil,
         sourceStep: SourceStep? = nil, signingContext: [String: String] = [:],
         launchContext: String? = nil, installContext: V3InstallEvidence? = nil) {
        self.operation = operation
        self.stage = stage
        self.code = code
        self.correlationID = id
        let native = underlying as NSError?
        self.underlyingDomain = native?.domain ?? "none"
        self.underlyingCode = native?.code ?? 0
        self.retryable = retryable
        self.safeCause = safeCause
        self.sourceStep = sourceStep
        self.signingContext = signingContext
        self.launchContext = launchContext
        self.installContext = installContext
        self.requestContext = nil
    }

    // Presentation stubs: the retry/disposition policy under test does not
    // read prose, only the finite fields below.
    var safeMessage: String { "" }
    var recovery: String { "" }
    var technicalDetails: String { installContext?.technicalDetails ?? "" }

    // Mirrors the maintained wire member: only the finite fields cross, and
    // install evidence is an explicit allowlisted member.
    var wire: [String: Any] {
        var result: [String: Any] = ["version": 1, "operation": operation,
            "stage": stage.rawValue, "code": code.rawValue,
            "correlationID": correlationID, "underlyingDomain": underlyingDomain,
            "underlyingCode": underlyingCode]
        if let retryable { result["retryable"] = retryable }
        if let safeCause { result["safeCause"] = safeCause.rawValue }
        if let sourceStep { result["sourceStep"] = sourceStep.rawValue }
        if !signingContext.isEmpty { result["signingContext"] = signingContext }
        if let installContext { result["installContext"] = installContext.encoded }
        return result
    }

    // Mirrors the maintained decode allowlist and the strict install parse.
    static func decode(_ value: [String: Any], expectedID: String) -> CombinedFailure? {
        guard Set(value.keys).isSubset(of: ["version", "operation", "stage", "code",
                  "correlationID", "underlyingDomain", "underlyingCode", "retryable",
                  "safeCause", "sourceStep", "signingContext", "installContext"]),
              (value["version"] as? NSNumber)?.intValue == 1,
              value["correlationID"] as? String == expectedID,
              let operation = value["operation"] as? String,
              let stage = (value["stage"] as? String).flatMap(Stage.init(rawValue:)),
              let code = (value["code"] as? String).flatMap(Code.init(rawValue:)),
              let domain = value["underlyingDomain"] as? String,
              let number = value["underlyingCode"] as? NSNumber else { return nil }
        let installContext: V3InstallEvidence?
        if let raw = value["installContext"] {
            guard let encoded = raw as? String else { return nil }
            installContext = V3InstallEvidence(encoded: encoded)
        } else { installContext = nil }
        return CombinedFailure(operation: operation, stage: stage, code: code,
            id: expectedID, underlying: NSError(domain: domain, code: number.intValue),
            retryable: value["retryable"] as? Bool,
            safeCause: (value["safeCause"] as? String).flatMap(SafeCause.init(rawValue:)),
            sourceStep: (value["sourceStep"] as? String).flatMap(SourceStep.init(rawValue:)),
            installContext: installContext)
    }
}

enum V3WireContract {
    static func strictBool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}

enum V3RetryDisposition: Equatable {
    case allowed, unknown, prerequisite, blocked
}
