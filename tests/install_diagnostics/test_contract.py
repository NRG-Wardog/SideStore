"""Installation boundary diagnostics against maintained production declarations.

The Swift fixture composes the actual CombinedFailure model, the terminal
qualification policy and the install boundary policy, then injects one finite
failure per boundary. It never performs a device, network or database action.
"""
from pathlib import Path
import os
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
APP = ROOT / 'AltStore/AppDelegate.swift'
INSTALL = ROOT / 'SideStore/Core/Operations/PipelineOperations/InstallAppOperation.swift'
PIPELINE = ROOT / 'SideStore/Core/Operations/PipelineExecutor.swift'
BOUNDARY = ROOT / 'SideStore/Core/Operations/InstallFailureBoundary.swift'
SWIFTC = shutil.which('swiftc')


def declaration(source, signature):
    start = source.index(signature)
    end = source.index('{', start) + 1
    depth = 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]


def fixture_source():
    app = APP.read_text()
    direct = declaration(app, 'enum V3DirectInstallEvidencePolicy {')
    mutation = declaration(app, 'enum V3MutationReconciliationPolicy {')
    details = declaration(app, 'struct V3OperationFailureDetails {')
    fetch = (ROOT / 'SideStore/Core/Operations/PipelineOperations/FetchProvisioningProfilesOperation.swift').read_text()
    rebase = declaration(fetch, 'enum V3ExtensionIdentifier {')
    doubles = (HERE / 'install_diagnostics_doubles.swift').read_text()
    cases = (HERE / 'install_evidence_cases.swift').read_text()
    return '\n'.join([doubles, direct, mutation, details, BOUNDARY.read_text(), rebase, cases])


class InstallDiagnosticContract(unittest.TestCase):
    def test_pipeline_keeps_install_responsibility(self):
        pipeline = PIPELINE.read_text()
        self.assertIn('V3InstallFailureBoundary.forPipelineStep(step)', pipeline)
        self.assertIn('installBoundary = V3InstallFailureBoundary.forPipelineStep(step)', pipeline)
        # Refresh keeps its five dedicated boundaries untouched.
        self.assertIn('if case .refresh = appOperation {\n                installBoundary = nil', pipeline)
        # A typed cause is recorded for installs too, not only refreshes.
        facts = pipeline[pipeline.index('var facts: [String: String] = [:]'):]
        facts = facts[:facts.index('throw lcStructuredSigningFailure(')]
        self.assertEqual(facts.count('facts.merge(lcRefreshFailureFacts(error, sourceStep: sourceStep))'), 2)
        self.assertIn('} else {', facts)

    def test_install_boundaries_are_finite_and_exhaustive(self):
        source = BOUNDARY.read_text()
        for name in ['packaging', 'provisioning', 'signing', 'transport',
                     'installationDispatch', 'acknowledgment', 'verification', 'reconciliation']:
            self.assertIn('case ' + name, source)
        # Only existing wire vocabulary is borrowed.
        stage = declaration(source, '    var stage: CombinedFailure.Stage {')
        for existing in ['.filePreparation', '.signing', '.installation', '.refreshVerification', '.persistence']:
            self.assertIn('return ' + existing, stage)
        self.assertIn('does not append cases there', source)

    def test_terminal_derives_mutation_evidence_before_retry(self):
        app = APP.read_text()
        terminal = declaration(app, '    private func terminalFailure(')
        self.assertIn('V3InstallMutationEvidence(verification: verification,', terminal)
        self.assertIn('pipelineStarted: pipelineStarted)', terminal)
        self.assertIn('evidence.resolvedBoundary(observed: observedBoundary)', terminal)
        self.assertIn('failure.applyingInstallEvidence(', terminal)
        # A preparation failure that never created the pipeline context is
        # still allowed to name its typed packaging boundary.
        self.assertIn('if !pipelineStarted, observedBoundary == nil, error is CombinedIPAFileError', terminal)
        # A typed service refusal keeps its own finite stage/code instead of
        # inheriting the requested operation's default stage.
        self.assertIn('preparationFailure(error, kind: kind, id: id)', terminal)
        preparation = declaration(app, '    private func preparationFailure(')
        for branch in ('.notReady:', '.invalidRequest:', '.notFound:', '.unsupported:',
                       '.busy:', '.authRequired:', '.persistenceUnverified:',
                       '.catalogSourceUnavailable:'):
            self.assertIn(branch, preparation)
        self.assertIn('retryable: retryable, safeCause: safeCause)', preparation)

    def test_install_evidence_is_never_absence_without_observation(self):
        evidence = BOUNDARY.read_text()
        # A missing verification record must stay unknown, not become "no".
        self.assertIn('dispatched = verification.mutationDispatched', evidence)
        self.assertIn('acknowledged = verification.installAcknowledged', evidence)
        self.assertNotIn('?? false', evidence)
        self.assertIn('case unknown', evidence)
        self.assertIn('guard let value else { return "unknown" }', evidence)
        # Only a proven pre-dispatch record may open the gate.
        self.assertIn('!(admitted == false && dispatched == false && acknowledged == false)', evidence)
        self.assertIn('if admitted == true || dispatched == true || acknowledged == true { return false }', evidence)

    def test_install_evidence_crosses_the_wire_allowlist(self):
        app = APP.read_text()
        combined = declaration(app, 'public struct CombinedFailure: Error, LocalizedError {')
        wire = combined[combined.index('    public var wire: [String: Any] {'):]
        wire = wire[:wire.index('    public var encodedString')]
        self.assertIn('if let installContext { result["installContext"] = installContext.encoded }', wire)
        self.assertIn('"signingContext", "installContext"]', combined)
        decode = combined[combined.index('    public static func decode('):]
        decode = decode[:decode.index('    private static func strictInteger')]
        self.assertIn('installContext = V3InstallEvidence(encoded: encoded)', decode)
        # Optional evidence is dropped on malformed input; the primary failure
        # is never invalidated by it.
        self.assertIn('guard let encoded = raw as? String else { return nil }', decode)
        # Reconstructions retain the record instead of silently dropping it.
        for signature in ('    public func correlating(to id: String) -> CombinedFailure {',
                          '    public static func preserving(_ error: Error?'):
            member = declaration(combined, signature)
            self.assertIn('installContext', member)
        # The technical export renders the record.
        self.assertIn('installContext.map { " " + $0.technicalDetails }', combined)

    def test_retry_policy_matches_the_mirrored_host_contract(self):
        app = APP.read_text()
        retry = declaration(app, '    var retryDisposition: V3RetryDisposition {')
        self.assertIn('if requiresReconciliation { return .blocked }', retry)
        self.assertIn('if let installContext, installContext.retry != .notRequired { return .blocked }', retry)
        self.assertIn('return .blocked', retry)
        details = declaration(app, 'struct V3OperationFailureDetails {')
        self.assertIn('V3MutationReconciliationPolicy.requiresReadback', details)
        self.assertIn('installEvidence: installContext', details)
        policy = declaration(app, 'enum V3MutationReconciliationPolicy {')
        for operation in ('"install"', '"update"', '"installURL"', '"installSharedIPA"', '"refresh"'):
            self.assertIn(operation, policy)
        for stage in ('.installation', '.refreshVerification', '.persistence'):
            self.assertIn('CombinedFailure.Stage' + stage + '.rawValue', policy)
        self.assertIn('if let installEvidence { return installEvidence.retry != .notRequired }', policy)
        # An acknowledged but unverified install cannot be presented as renewed.
        policy = declaration(app, 'enum V3DirectInstallEvidencePolicy {')
        self.assertIn('acknowledged && store == "matched" && renewal == "extended" && certificate == "valid"', policy)

    def test_clone_extension_identity_rebases_only_the_leading_parent(self):
        install = INSTALL.read_text()
        self.assertIn('V3ExtensionIdentifier.rebase(resignedBundleID,', install)
        self.assertNotIn('replacingOccurrences(of: resignedParentBundleID', install)
        self.assertIn('throw OperationError.invalidApp(', install)

    def test_post_ack_persistence_is_not_reported_as_installation(self):
        install = INSTALL.read_text()
        save = install[install.index('if context.legacyReplacementBinding != nil {'):]
        save = save[:save.index('self.setProgress(100)')]
        self.assertIn('V3RefreshFailureBoundary.refreshRecordUpdate.preserving(error)', save)

    def test_actual_boundary_and_terminal_evidence_execute(self):
        if SWIFTC is None:
            if os.environ.get('REQUIRE_INSTALL_DIAGNOSTICS_TESTS') == '1':
                self.fail('Swift compiler required; install diagnostics fixture NOT RUN')
            self.skipTest('swiftc unavailable; install diagnostics fixture runs in macOS CI')
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary)
            source = path / 'main.swift'
            source.write_text(fixture_source())
            binary = path / 'install-diagnostics'
            compiled = subprocess.run([SWIFTC, str(source), '-o', str(binary)],
                                      capture_output=True, text=True, timeout=180)
            self.assertEqual(compiled.returncode, 0, compiled.stdout + compiled.stderr)
            result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn('INSTALL_EVIDENCE_PASS cases=', result.stdout)


if __name__ == '__main__':
    unittest.main(verbosity=2)
