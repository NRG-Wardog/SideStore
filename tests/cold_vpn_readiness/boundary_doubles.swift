// Inert boundaries for unmodified production admission/probe/injection fragments.
final class V3HeadlessPipelineHandler {
    var duringPhase: () -> Void = {}
    func recordPipelinePhase(_ step: Int, downloadUsesNetwork: Bool) async { duringPhase() }
}
struct PhaseContext { var handler: Any }
struct DownloadingApp { var url: URL? = nil }
enum FakeOperation { case refresh, install }
final class NativeCore {
    var calls = 0
    var duringReadiness: () -> Void = {}
    var result: Result<Bool, MinimuxerError> = .success(true)
    func isReady(withNetworkCheck: Bool, withDDIMountCheck: Bool) async -> Result<Bool, MinimuxerError> {
        calls += 1; duringReadiness(); return result
    }
}
final class CellularRefreshManager {
    static let shared = CellularRefreshManager()
    var duringToggle: () -> Void = {}
    var restored = 0
    func turnOffDataIfNeeded() async { duringToggle() }
    func turnOnDataIfNeeded() async { restored += 1 }
}
struct Profile {
    var data: Data = Data()
    var expirationDate = Date.distantFuture
    init() {}
    init(data: Data) throws { self.data = data }
}
// The extracted observation decodes the same boundary bytes as the injection
// path; only the profile representation is a fixture double.
typealias ALTProvisioningProfile = Profile
enum V3PreservationRefreshState {
    static func checkInventoryBounds(_ bytes: [Data]) throws {}
}
enum V3RefreshFailureBoundary {
    case provisioningProfileInstallation, refreshRecordUpdate
    func preserving(_ error: Error) -> Error { error }
}
final class InjectionEvidence {
    static let shared = InjectionEvidence()
    var count = 0
    var afterInjection: () -> Void = {}
}
func installProvisioningProfiles(_ data: Data) async throws {
    InjectionEvidence.shared.count += 1
    InjectionEvidence.shared.afterInjection()
}
func installPreservationProvisioningProfile(_ data: Data) async throws {
    fatalError("Preservation injection requires its actual-source fixture")
}

typealias InstalledApp = Int
final class DatabaseContext {
    func perform(_ body: () throws -> InstalledApp) async throws -> InstalledApp { try body() }
}
// This readiness fixture exercises the standard observation and the
// preservation baseline readback only. Preserve the actual optional dependency
// without manufacturing origin authorization; preservation admission and
// injection are exercised by the separate actual-source suite.
struct InertPreservationRefreshState {
    func validateOriginAdmission() throws {
        fatalError("Preservation origin admission requires its actual-source fixture")
    }
    func validatePostReadback(_ after: [Profile]?) -> Bool {
        fatalError("Preservation post-readback requires its actual-source fixture")
    }
}
final class InjectionContext {
 // Set per executable case. Both the standard observation read and the
 // preservation baseline readback are exercised; preservation-only mutation
 // paths stay inert and fail closed below.
 var isPreservationRefresh = false
 let preservationRefreshState: InertPreservationRefreshState? = nil
 let dbBackgroundContext = DatabaseContext()
 var readInstalledProvisioningProfiles: (() async throws -> [Data])?
 var refreshVerification: V3RefreshVerification?
 var recordRefreshVerification: ((V3RefreshVerification) -> Void)?
}
struct Selection { let profiles: [Profile]; let certificateSerial = "fixture"; let certificateExpiry = Date.distantFuture; let certificateData = Data() }
// Stored fields and enum types are extracted from production by test_contract.py.
// Only evaluation is inert: these cases exercise non-preservation readiness.
extension V3RefreshVerification {
 static func evaluate(expected: [Profile], before: [Profile]?, after: [Profile]?, certificateSerial: String, certificateExpiry: Date, certificateData: Data, now: Date) -> Self { Self() }
}
final class InjectionHarness {
    let context = InjectionContext()
    var persisted = 0
    var reads = 0
    var readableBytes: [Data] = []
    var observedBaselineProfiles: [Profile]?
    var duringRead: () -> Void = {}
    func verificationNow() -> Date { Date() }
    // One read boundary shared with the extracted observation. Preservation
    // inventory bounds remain in the actual-source preservation suite.
    func readProfilesWithoutMutation() async -> [Profile]? {
        guard let read = context.readInstalledProvisioningProfiles else { return nil }
        do { return try await read().map { try Profile(data: $0) } } catch { return nil }
    }
    func setProgress(_ value: Int) {}
    func selectProfiles(_ profiles: [String: Profile], in context: DatabaseContext) throws -> InstalledApp { fatalError("Preservation reselection has its own actual-source fixture") }
    func validateFreshPreservationSnapshot(_ profiles: [String: Profile]) async throws -> [Profile] { fatalError("Preservation path has a separate actual-source integration fixture") }
    func updateInstalledApp(profiles: [String: Profile], in context: DatabaseContext) throws -> InstalledApp {
        persisted += 1; return persisted
    }
}

// Recording doubles for the existing readiness-boundary fixture. The dedicated
// transport-observation suite executes the real recording/configuration methods.
struct V3TransportObservationConfiguration: Equatable {
    static func capture() -> Self { Self() }
}
final class NativeObservationGroup {
    func recordTransportReady(nativeReady: Bool, configurationUnchanged: Bool,
                              checkOwnership: () throws -> Void) rethrows {
        try checkOwnership()
    }
}
