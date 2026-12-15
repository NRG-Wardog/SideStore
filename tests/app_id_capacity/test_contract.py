"""App ID capacity and clone-install preflight contracts.

The Swift fixture compiles the real capacity policy with controlled facts. It
never contacts Apple. Python contracts run on every host; the Swift execution
needs a Swift compiler and is skipped (never reported as a pass) without one.
"""
from pathlib import Path
import os
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
CAPACITY = ROOT / 'SideStore/Core/DeveloperServices/AppIDCapacity.swift'
FETCH = ROOT / 'SideStore/Core/Operations/PipelineOperations/FetchProvisioningProfilesOperation.swift'
TEAM = ROOT / 'AltStore/Core/Model/Team.swift'
APP = ROOT / 'AltStore/AppDelegate.swift'
SWIFTC = shutil.which('swiftc')

# Every scenario the executable fixture is required to cover. Removing one
# from the fixture fails this contract even when Swift cannot run here.
REQUIRED_CASES = [
    'free-limit', 'paid-limit-not-invented', 'org-limit-not-invented',
    'unknown-limit-not-invented', 'upper-bound', 'upper-bound-expired', 'unknown-paid',
    'unknown-inventory', 'exactly-sufficient', 'exact-insufficient',
    'boundary-is-not-proof', 'bounded-insufficient', 'unknown-decision',
    'authority-fresh', 'authority-cached', 'authority-stale', 'summary-authority-ages-to-stale',
    'summary-expired', 'summary-upper-bound', 'summary-active-insufficient',
    'summary-paid-unknown', 'summary-no-inventory-count',
    'requirement-reuse-case-insensitive', 'expired-not-reusable', 'expired-insufficient', 'extensions-three',
    'extensions-insufficient', 'requirement-dedupe',
    'unknown-inventory-decision',
]


class AppIDCapacityContract(unittest.TestCase):
    def test_free_limit_has_one_meaning(self):
        team = TEAM.read_text()
        capacity = CAPACITY.read_text()
        self.assertIn('static let maximumFreeAppIDs = 10', team)
        self.assertIn('static let freeAccountAppIDLimit = 10', capacity)

    def test_capacity_is_never_a_fixed_number_for_paid_accounts(self):
        capacity = CAPACITY.read_text()
        self.assertIn('accountType.isFree ? freeAccountAppIDLimit : nil', capacity)
        self.assertIn('case notPublishedByApple', capacity)
        self.assertIn('guard let applicableLimit else { return .unknown(.accountLimitNotPublished) }', capacity)

    def test_reserved_identifiers_keep_capacity_an_upper_bound(self):
        capacity = CAPACITY.read_text()
        self.assertIn('case upperBound(Int)', capacity)
        self.assertIn('case exact(Int)', capacity)
        self.assertIn('Apple keeps deleted identifiers reserved', capacity)

    def test_preflight_precedes_each_mutation(self):
        source = FETCH.read_text()
        preflight = source.index('try await self.preflightAppIDCapacity(for: targetAppBundle, team: team)')
        main = source.index('let profile = try await self.provisionAndFetchProfile(for: targetAppBundle, parentAppBundle: nil, team: team)')
        self.assertLess(preflight, main)
        second = source.index('try await self.preflightAppIDCapacity(for: targetAppBundle, team: team,\n            extensionBundleIdentifiers: extensionBundleIdentifiers)')
        group = source.index('try await withThrowingTaskGroup')
        self.assertLess(second, group)
        register = source[source.index('func registerAppID('):]
        self.assertLess(register.index('observedCount >= limit'), register.index('addAppID(name:'))

    def test_preflight_never_frees_identifiers(self):
        source = FETCH.read_text()
        start = source.index('private func preflightAppIDCapacity')
        end = source.index('private func reuseMainRejectionReasons', start)
        preflight = source[start:end]
        for forbidden in ['deleteAppID', 'revokeCertificate', 'removeAppExtensions', 'useMainProfile = true']:
            self.assertNotIn(forbidden, preflight)
        # The only failure it raises is the typed Apple limit, before any
        # registration call.
        self.assertIn('DeveloperPortalError.maximumAppIDLimitReached', preflight)

    def test_extension_requirement_uses_production_rebase(self):
        source = FETCH.read_text()
        self.assertIn('V3ExtensionIdentifier.rebase(appExtension.bundleIdentifier,\n                from: targetAppBundle.bundleIdentifier, to: parentID)', source)
        self.assertIn('extensionBundleIdentifiers: extensionBundleIdentifiers', source)

    def test_inventory_reply_carries_capacity_without_a_second_fetch(self):
        app = APP.read_text()
        self.assertIn('case "devAppIDs":\n            return try await accountScopedReadEnvelope { try await V3BackendCommands.developerAppIDInventory() }', app)
        inventory = app[app.index('static func developerAppIDInventory()'):]
        inventory = inventory[:inventory.index('static func developerGroups()')]
        self.assertEqual(inventory.count('fetchAppIDs('), 1)
        for key in ['accountType', 'teamIdentifier', 'limitBasis', 'registeredAppIDs',
                    'expiredAppIDs', 'activeAppUsage', 'activeAppLimitIncludesExtensions',
                    'observedAt', 'authority', 'availabilityKind']:
            self.assertIn(key, app)

    def test_apple_rejection_after_preflight_stays_classified(self):
        # A preflight upper bound cannot prove registration will succeed. When
        # Apple rejects the actual addAppID, the typed portal error must keep
        # its existing appIDLimitReached classification rather than degrading
        # to an unknown signing cause.
        executor = (ROOT / 'SideStore/Core/Operations/PipelineExecutor.swift').read_text()
        self.assertIn('case .maximumAppIDLimitReached: return "appIDLimitReached"', executor)
        self.assertIn('guard sourceStep == "appIDRegistration",\n              case .maximumAppIDLimitReached = portal else { throw portal }', executor)
        app = APP.read_text()
        self.assertIn('case .appIDLimitReached: return "App ID limit reached. Apple could not register another App ID for the selected team."', app)
        self.assertIn('case .appIDLimitReached, .provisioningProfileUnavailable, .certificateUnavailable, .signingStorageUnverified:\n                return false', app)

    def test_observed_failure_is_not_claimed_as_capacity(self):
        # The UAT evidence is SS-INSTALL-C11 with every field unknown. The
        # product must not label that as an App ID limit without Apple's code.
        source = FETCH.read_text()
        self.assertIn('guard case .insufficient(let required, let available) = plan.decision else { return }', source)
        self.assertIn('throw DeveloperPortalError.maximumAppIDLimitReached', source)
        # Only a real typed rejection is presented as a limit; the preflight
        # never invents the portal's provider/server codes.
        self.assertNotIn('provider_code', source[source.index('private func preflightAppIDCapacity'):])
        self.assertNotIn('server_code', source[source.index('private func preflightAppIDCapacity'):])

    def test_fixture_covers_every_required_scenario(self):
        cases = (HERE / 'capacity_cases.swift').read_text()
        for name in REQUIRED_CASES:
            self.assertIn('"%s"' % name, cases)

    def test_capacity_policy_executes(self):
        if SWIFTC is None:
            if os.environ.get('REQUIRE_APP_ID_CAPACITY_TESTS') == '1':
                self.fail('Swift compiler required; App ID capacity fixture NOT RUN')
            self.skipTest('swiftc unavailable; capacity fixture runs on macOS CI')
        with tempfile.TemporaryDirectory() as temporary:
            main = Path(temporary) / 'main.swift'
            main.write_text((HERE / 'capacity_cases.swift').read_text())
            binary = Path(temporary) / 'app-id-capacity'
            compiled = subprocess.run([SWIFTC, str(CAPACITY), str(main), '-o', str(binary)],
                                      capture_output=True, text=True, timeout=180)
            self.assertEqual(compiled.returncode, 0, compiled.stdout + compiled.stderr)
            result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn('APP_ID_CAPACITY_PASS cases=', result.stdout)


if __name__ == '__main__':
    unittest.main(verbosity=2)
