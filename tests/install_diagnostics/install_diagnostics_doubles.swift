// Minimal model shells for the executable install-boundary fixture. The
// declarations under test (V3DirectInstallEvidencePolicy,
// V3InstallFailureBoundary, V3InstallMutationEvidence) are the maintained
// production sources; only their SDK-heavy surroundings are doubled here.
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
    enum SafeCause: String { case invalidPairingFile }
    enum SourceStep: String {
        case provisioningProfileFetch, certificateValidation, localCodeSigning
        case refreshApplication, refreshRecordUpdate, certificateSelection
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
    var requestContext: String?

    init(operation: String, stage: Stage, code: Code = .failed, id: String,
         underlying: Error? = nil, retryable: Bool? = nil, safeCause: SafeCause? = nil,
         sourceStep: SourceStep? = nil, signingContext: [String: String] = [:],
         launchContext: String? = nil) {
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
        self.requestContext = nil
    }
}

enum V3WireContract {
    static func strictBool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}
