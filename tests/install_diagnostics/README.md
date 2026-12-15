# Install diagnostics

Executable contract for the direct installation pipeline. The fixture composes
the maintained `V3InstallFailureBoundary`, `V3InstallMutationEvidence`,
`V3InstallEvidence`, `CombinedFailure.applyingInstallEvidence`,
`V3DirectInstallEvidencePolicy` and `V3MutationReconciliationPolicy`
declarations; only SDK-heavy surroundings are doubled.

## Boundaries

| Boundary | Stage | Source step | May have mutated |
|---|---|---|---|
| `packaging` | `filePreparation` | unknown | no |
| `provisioning` | `signing` | `provisioningProfileFetch` | no |
| `signing` | `signing` | `localCodeSigning` | no |
| `transport` | `installation` | unknown | no |
| `installationDispatch` | `installation` | unknown | yes |
| `acknowledgment` | `installation` | unknown | yes |
| `verification` | `refreshVerification` | unknown | yes |
| `reconciliation` | `persistence` | `refreshRecordUpdate` | yes |

`transport` is the AFC send step, which precedes the native install call.
`installationDispatch` is the native install call itself.

## Mutation lifecycle

`install_origin` is `preparation` when the install pipeline never started and
`pipeline` otherwise, so the next attempt can tell a preparation refusal from an
in-pipeline failure.

`mutation_admitted`, `mutation_dispatched`, `mutation_acknowledged` and
`mutation_verified` are tri-state (`yes`/`no`/`unknown`). A missing observation
is `unknown`, never `no`. The record is `retry_safe=not_required` only when all
three mutation fields are proven `no`; otherwise it is `no` (blocked) or
`unknown`, and the host must reconcile before another attempt.

The record crosses the service boundary in the `installContext` wire field and
is validated by both processes. Malformed or contradictory records are
dropped in full; the primary failure is retained.

## Run

From the repository root:

```sh
python3 -m unittest discover -s tests/install_diagnostics -p 'test_contract.py' -v
```

The Swift fixture runs when `swiftc` is available (macOS CI). A missing
toolchain is a skip, never a pass.
