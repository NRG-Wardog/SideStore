"""Owned pre-mutation readiness: extracted production wait with inert probe doubles."""
import os
import platform
import re
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
ROOT = Path(__file__).resolve().parents[2]
RUNNER = ROOT / 'SideStore/Core/Operations/PipelineRunner.swift'

def actual_braced_declaration(source, marker):
    # Match the declaration's own braces so later declarations are never
    # pulled into an extracted runtime fixture.
    start = source.index(marker)
    end = source.index('{', start) + 1
    depth = 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]


def actual_observation_fragment(refresh):
    # Pre-selection read-only observation. The standard path reads here and
    # reuses the inventory as its baseline; the preservation path skips it and
    # performs its own baseline readback below. Stop before selection, which
    # has its own actual-source suite and an inert fixture double.
    return refresh[refresh.index('        let readsBeforeSelection = !self.context.isPreservationRefresh'):
                   refresh.index('        let selection = try await dbContext.perform {')]


def actual_installed_profile_read_model(refresh):
    return actual_braced_declaration(refresh, '    private struct InstalledProfileRead {')


def actual_installed_profile_read_method(refresh):
    return actual_braced_declaration(refresh, '    private func readInstalledProfilesForObservation()')


def actual_injection_fragment(refresh):
    # Preserve the actual pre-mutation baseline and its ownership fence. The
    # standard path reuses the pre-selection read-only observation; the
    # preservation path still performs its own bounded await.
    baseline = refresh[refresh.index('        var before = self.observedBaselineProfiles'):
                       refresh.index('        self.setProgress(10)')]
    # Include the actual local dispatch state used by the typed pre-dispatch
    # catch. Do not synthesize a value or strip the production guard.
    injection = refresh[refresh.index('        var preservationMutationDispatched = false'):]
    injection = injection.split('    private func validateFreshPreservationSnapshot(', 1)[0].rsplit('    }', 1)[0]
    return baseline + injection


def actual_selection_failure(refresh):
    # The catch and its finite facts use the production error type, not a stub.
    return actual_braced_declaration(refresh, 'struct V3RefreshSelectionFailure:')


def actual_post_dispatch_failure(refresh):
    # The preservation guard throws the production post-dispatch error type.
    # Match its own braces so later declarations are never pulled in.
    return actual_braced_declaration(refresh, 'enum V3PreservationPostDispatchFailure:')

def actual_verification_fields(refresh):
    # Use the actual finite enum cases, default fields and wire representation.
    # Only the evaluator is replaced with an inert non-preservation double.
    start = refresh.index('struct V3RefreshVerification:')
    end = refresh.index('    static func readProfiles(', start)
    return refresh[start:end] + '}\n'


class ColdVPNReadinessTests(unittest.TestCase):
    def test_owned_probe_precedes_every_mutation_boundary(self):
        s = RUNNER.read_text()
        b = s.split('// COMBINED_COREDEVICE_PIPELINE_BATCH_V1:', 1)[1].split('func performOperation(', 1)[0]
        self.assertLess(b.index('await transportCore.beginTransportBatch()'), b.index('V3OwnedRefreshReadinessWait.run('))
        self.assertLess(b.index('V3OwnedRefreshReadinessWait.run('), b.index('group.progress.totalUnitCount'))
        self.assertLess(b.index('V3OwnedRefreshReadinessWait.run('), b.index('PreflightChecksOperation('))
        self.assertIn('await transportCore.ownedNetworkReadinessProbe(withNetworkCheck: true)', b)
        self.assertNotIn('isMinimuxerReady()', b)
        self.assertEqual(b.count('await transportCore.endTransportBatch()'), 2)
        self.assertIn('try V3RemoteRequestLeases.admitted?.check()', b)
        self.assertIn('ObjectIdentifier(minimuxer.core) == transportCoreIdentity', b)
        self.assertIn('if !CellularRefreshManager.shared.isEnabled', b)
        self.assertIn('if initialMode == .localVPN {', b)
        remote = b.split('// Remote and unconfigured routes retain', 1)[1].split('try checkReadinessOwnership()', 1)[0]
        self.assertIn('await transportCore.isReady(', remote)
        self.assertNotIn('V3OwnedRefreshReadinessWait.run', remote)
        self.assertNotIn('ownedNetworkReadinessProbe', remote)
        self.assertEqual(b.count('await transportCore.getConnectionMode() == initialMode'), 2)
        self.assertNotIn('applicationState', b)
        self.assertNotIn('.restart(', b)
        self.assertNotIn('performPipeline(', b)
        normal = b.split('taskGroup.addTask {', 1)[1].split('try await self.performOperation', 1)[0]
        self.assertIn('readinessLifetime.check()', normal)
        self.assertIn('V3RemoteRequestLeases.admitted?.check()', normal)
        self.assertIn('ObjectIdentifier(minimuxer.core)', normal)
        host = b.split('for owned in hostOperations {', 1)[1]
        self.assertLess(host.index('checkReadinessOwnership()'), host.index('performOperation('))

    def test_expiry_and_diagnostics_are_finite_and_owned(self):
        s = RUNNER.read_text()
        expiry = s.split('beginBackgroundTask(withName:', 1)[1].split('return taskID', 1)[0]
        self.assertIn('readinessLifetime.expire()', expiry)
        self.assertIn('readinessLifetime.claimEnd()', expiry)
        self.assertIn('backgroundTaskID != .invalid, readinessLifetime.claimEnd()', s)
        helper = s.split('// V3_OWNED_REFRESH_READINESS_WAIT_V1:', 1)[1].split('// V3_OWNED_REFRESH_READINESS_WAIT_END', 1)[0]
        self.assertNotIn('localizedDescription', helper)
        self.assertNotIn('Task.detached', helper)
        self.assertNotIn('ContinuousClock', helper)
        self.assertIn('ProcessInfo.processInfo.systemUptime', helper)
        self.assertIn('case .success(false):', helper)
        self.assertIn('guard let reason = observation.transient', helper)

    def test_refresh_admission_wiring_and_no_post_injection_fence(self):
        runner = RUNNER.read_text()
        executor = (ROOT / 'SideStore/Core/Operations/PipelineExecutor.swift').read_text()
        refresh = (ROOT / 'SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift').read_text()
        self.assertEqual(runner.count('refreshAdmission: checkReadinessOwnership'), 2)
        self.assertEqual(runner.count('refreshAdmission: refreshAdmission'), 1)
        self.assertEqual(runner.count('refreshAdmission: checkTransactionAdmission'), 1)
        operation = runner.split('    func performOperation(for operation:', 1)[1].split('    private func performPipeline(', 1)[0]
        self.assertIn('try transactionAdmission?.check()', operation)
        self.assertIn('try refreshAdmission?()', operation)
        self.assertIn('refreshAdmission: checkTransactionAdmission', operation)
        step = executor.split('private func executeStep(', 1)[1]
        self.assertLess(step.index('await headlessHandler.recordPipelinePhase'), step.index('try refreshAdmission?()'))
        self.assertLess(step.index('try refreshAdmission?()'), step.index('switch step'))
        self.assertIn('if case .refresh = appOperation { step.refreshAdmission = refreshAdmission }', step)
        self.assertEqual(refresh.count('try refreshAdmission?()'), 5)
        execute = refresh.split('    private func validateFreshPreservationSnapshot(', 1)[0]
        self.assertEqual(execute.count('try refreshAdmission?()'), 3)
        observation = actual_observation_fragment(refresh)
        self.assertIn('let readsBeforeSelection = !self.context.isPreservationRefresh', observation)
        self.assertIn('preflightRead = await self.readInstalledProfilesForObservation()', observation)
        self.assertIn('self.observedBaselineProfiles = preflightRead.profiles', observation)
        self.assertNotIn('let selection', observation)
        read = actual_installed_profile_read_method(refresh)
        self.assertIn('context.readInstalledProvisioningProfiles', read)
        self.assertIn('V3PreservationRefreshState.checkInventoryBounds(bytes)', read)
        fragment = actual_injection_fragment(refresh)
        self.assertEqual(fragment.count('before = await self.readProfilesWithoutMutation()'), 1)
        self.assertLess(fragment.index('var before ='), fragment.index('try refreshAdmission?()'))
        self.assertLess(fragment.index('try refreshAdmission?()'), fragment.index('turnOffDataIfNeeded()'))
        self.assertIn('before: before, after: after', fragment)
        self.assertNotIn('let before = nil', fragment)
        self.assertLess(refresh.index('try refreshAdmission?()'), refresh.index('turnOffDataIfNeeded()'))
        self.assertLess(refresh.index('turnOffDataIfNeeded()'), execute.rindex('try refreshAdmission?()'))
        self.assertLess(refresh.index('try refreshAdmission?()'), refresh.index('installProvisioningProfiles(p.value.data)'))
        self.assertNotIn('refreshAdmission', execute.split('installProvisioningProfiles(p.value.data)', 1)[1])
        local = runner.split('if initialMode == .localVPN {', 1)[1].split('} else {', 1)[0]
        self.assertEqual(local.count('await transportCore.isReady('), 1)
        self.assertLess(local.index('V3OwnedRefreshReadinessWait.run'), local.index('await transportCore.isReady('))
        native = local.split('let nativeResult =', 1)[1]
        self.assertIn('try checkReadinessOwnership()', native)
        self.assertNotIn('deadline', native)

    def test_injection_source_closure_keeps_dispatch_state_and_real_failure_type(self):
        refresh = (ROOT / 'SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift').read_text()
        fragment = actual_injection_fragment(refresh)
        declaration = actual_selection_failure(refresh)
        self.assertEqual(fragment.count('var preservationMutationDispatched = false'), 1)
        self.assertLess(fragment.index('var preservationMutationDispatched = false'), fragment.index('turnOffDataIfNeeded()'))
        self.assertLess(fragment.index('preservationMutationDispatched = true'), fragment.index('installProvisioningProfiles(p.value.data)'))
        self.assertIn('catch let selection as V3RefreshSelectionFailure where context.isPreservationRefresh && !preservationMutationDispatched', fragment)
        self.assertIn('await CellularRefreshManager.shared.turnOnDataIfNeeded()\n            throw selection', fragment)
        self.assertIn('struct V3RefreshSelectionFailure: Error, Sendable', declaration)
        self.assertIn('var facts: [String: String]', declaration)
        self.assertIn('preservation_conflict', declaration)
        self.assertEqual(refresh.count(declaration), 1)
        self.assertIn(fragment[fragment.index('        var preservationMutationDispatched = false'):], refresh)
        doubles = (ROOT / 'tests/cold_vpn_readiness/boundary_doubles.swift').read_text()
        self.assertNotIn('struct V3RefreshSelectionFailure', doubles)
        self.assertNotIn('struct V3RefreshVerification', doubles)
        postDispatch = actual_post_dispatch_failure(refresh)
        self.assertIn('enum V3PreservationPostDispatchFailure:', postDispatch)
        self.assertIn('static func outcome(for verification: V3RefreshVerification)', postDispatch)
        self.assertNotIn('V3InstalledProfileObservation', postDispatch)
        fields = actual_verification_fields(refresh)
        self.assertIn('enum ProfileStore: String, Sendable { case matched, mismatch, unavailable }', fields)
        self.assertIn('enum Renewal: String, Sendable { case extended, unchanged, shortened, unknown }', fields)
        self.assertIn('var certificate = "unknown"', fields)
        self.assertIn('var mutationDispatched = true', fields)
        self.assertIn('fatalError("Preservation injection requires its actual-source fixture")', doubles)
        self.assertIn('fatalError("Preservation post-readback requires its actual-source fixture")', doubles)
        self.assertNotIn('preservationMutationDispatched', doubles)
        self.assertIn('var isPreservationRefresh = false', doubles)
        self.assertIn('let preservationRefreshState: InertPreservationRefreshState? = nil', doubles)
        self.assertIn('fatalError("Preservation origin admission requires its actual-source fixture")', doubles)
        self.assertIn('try context.preservationRefreshState?.validateOriginAdmission()', fragment)
        self.assertLess(fragment.index('try await dbContext.perform'), fragment.index('validateOriginAdmission()'))
        self.assertLess(fragment.index('validateOriginAdmission()'), fragment.index('preservationMutationDispatched = true'))

    def test_native_production_wait_and_expiry(self):
        compiler = shutil.which('swiftc')
        if not compiler:
            if os.environ.get('REQUIRE_SWIFT_COLD_VPN_TESTS') == '1':
                self.fail('Native Swift compiler required')
            self.skipTest('Swift unavailable locally; extracted production runtime required in CI')
        s = RUNNER.read_text()
        production = s.split('final class V3RefreshReadinessLifetime:', 1)[1].split('// V3_OWNED_REFRESH_READINESS_WAIT_END', 1)[0]
        source = '''import Foundation
// Inert boundary types. The wait/lifetime below are unmodified production source.
enum OperationError: Error, Equatable { case timedOut; case minimuxerNotStarted(reason: String); case invalidParameters(String) }
enum MinimuxerError: Error, Equatable { case waiting; case terminal; case noVPN; case noDevice; case invalidVPN; case noConnection }
enum MinimuxerOwnedReadinessTransient: String { case wifiPending, vpnInterfacePending, peerAddressPending, peerProbePending }
struct MinimuxerOwnedReadinessObservation {
 let result: Result<Bool, MinimuxerError>
 let transient: MinimuxerOwnedReadinessTransient?
}
final class V3RefreshReadinessLifetime:''' + production
        # Extract the actual executor admission, native one-shot, and profile
        # injection blocks. Boundary doubles only replace UIKit/CoreData/network.
        executor = (ROOT / 'SideStore/Core/Operations/PipelineExecutor.swift').read_text()
        phase = executor.split('// V3_PIPELINE_PHASE_REPORTING_V1:', 1)[1]
        phase = phase[phase.index('        if let headlessHandler'):phase.index('        var result: Any?')]
        native = s.split('                    let nativeResult =', 1)[1].split('                } else {', 1)[0]
        native = 'let nativeResult =' + native
        refresh = (ROOT / 'SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift').read_text()
        injection = actual_injection_fragment(refresh)
        observation = actual_observation_fragment(refresh)
        source += '\n' + actual_selection_failure(refresh)
        source += '\n' + actual_post_dispatch_failure(refresh)
        source += '\n' + actual_verification_fields(refresh)
        source += '\n' + actual_installed_profile_read_model(refresh)
        source += (ROOT / 'tests/cold_vpn_readiness/boundary_doubles.swift').read_text()
        source += '\nfunc extractedPhase(context: PhaseContext, downloadingApp: DownloadingApp, step: Int, appOperation: FakeOperation, refreshAdmission: (() throws -> Void)?) async throws {\n' + phase + '\n}\n'
        source += '\nfunc extractedNative(transportCore: NativeCore, checkReadinessOwnership: () throws -> Void) async throws {\nlet group = NativeObservationGroup(); let transportObservationConfiguration = V3TransportObservationConfiguration.capture()\n' + native + '\n}\n'
        source += ('\nextension InjectionHarness {\n' + actual_installed_profile_read_method(refresh) +
                   '\nfunc run(profiles: [String: Profile], refreshAdmission: (() throws -> Void)?, preservation: Bool = false) async throws -> InstalledApp {\n' +
                   'context.isPreservationRefresh = preservation\n' +
                   'context.readInstalledProvisioningProfiles = { [unowned self] in reads += 1; duringRead(); return readableBytes }\n' +
                   'let dbContext = context.dbBackgroundContext\n' +
                   'let selection = Selection(profiles: Array(profiles.values))\n' +
                   observation + injection + '\n} }\n')
        production_source = source
        source += (ROOT / 'tests/cold_vpn_readiness/runtime_cases.swift').read_text()
        with tempfile.TemporaryDirectory(prefix='cold-vpn-') as tmp:
            p = Path(tmp).resolve()
            (p/'production.swift').write_text(production_source)
            if platform.system() == 'Darwin':
                project = (ROOT / 'AltStore.xcodeproj/project.pbxproj').read_text()
                targets = set(re.findall(r'IPHONEOS_DEPLOYMENT_TARGET = ([0-9.]+);', project))
                self.assertEqual(targets, {'15.0'}, 'Update reviewed deployment qualification with target changes')
                sdk = subprocess.check_output(['xcrun', '--sdk', 'iphonesimulator', '--show-sdk-path'], text=True).strip()
                arch = platform.machine()
                self.assertIn(arch, ('arm64', 'x86_64'))
                subprocess.run([compiler, '-typecheck', '-target', arch + '-apple-ios15.0-simulator',
                                '-sdk', sdk, str(p/'production.swift')], check=True)
            elif os.environ.get('REQUIRE_SWIFT_COLD_VPN_TESTS') == '1':
                self.fail('Required iOS15 SDK typecheck needs macOS/Xcode')
            (p/'main.swift').write_text(source)
            subprocess.run([compiler, '-parse-as-library', str(p/'main.swift'), '-o', str(p/'fixture')], check=True)
            subprocess.run([str(p/'fixture')], check=True, timeout=45)

def load_tests(loader, tests, pattern):
    import importlib.util
    path = ROOT / 'tests/cold_vpn_readiness/test_transport_observation.py'
    spec = importlib.util.spec_from_file_location('transport_observation_tests', path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    tests.addTests(loader.loadTestsFromModule(module))
    return tests

if __name__ == '__main__': unittest.main(verbosity=2)
