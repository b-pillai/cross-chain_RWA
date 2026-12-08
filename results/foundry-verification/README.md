# Foundry verification report

On December 8, 2026, Forge listed **147 test cases across 12 suites** after compiling the
current sources. The scoped execution passed **101 of 101 selected cases across all 12
suites**, with zero failures and zero reported skips. Eleven of these passes have no
same-name entry in the historical pass log. [Compiled inventory](forge-list.log) ·
[Current execution](forge-current.log)

The historical log records **128 passes across 11 suites**. Eight archived names are
absent from the current inventory. Matching by test file, suite, and function name
leaves 30 current names with historical passes only and 16 with neither result.
Historical name matches establish the reported result for that name at the time of
the original run. [Historical log](../logs/forge_test.log) · [Per-test reconciliation](reconciliation.csv)

| Suite | Compiled | Current pass | Historical pass only | No matching result |
| --- | ---: | ---: | ---: | ---: |
| AttestationVerifierTest | 7 | 7 | 0 | 0 |
| AuthoritativeRegistryTest | 13 | 11 | 2 | 0 |
| BondTokenTest | 20 | 20 | 0 | 0 |
| CrossChainBridgeTest | 14 | 14 | 0 | 0 |
| ClaimIntegrityBurnInvariant | 7 | 7 | 0 | 0 |
| ClaimIntegrityLockInvariant | 7 | 7 | 0 | 0 |
| LifecycleBurnTest | 7 | 7 | 0 | 0 |
| LifecycleLockTest | 7 | 7 | 0 | 0 |
| AdaptersTest | 10 | 3 | 5 | 2 |
| CounterexamplesBurnTest | 23 | 7 | 10 | 6 |
| CounterexamplesLockTest | 30 | 9 | 13 | 8 |
| RQ4CostTest | 2 | 2 | 0 | 0 |
| **Total** | **147** | **101** | **30** | **16** |

## Execution scope

The selected cases cover unit checks, guarded lifecycles, burn and lock invariants,
guard rejection checks in the adapter and counterexample suites, and both RQ4 cost
tests. The 46 cases outside the current execution scope exercise behavior with guards
disabled. The cost tests measure ordinary operations, including cost comparisons
under different guard settings. Invariants ran with all seven guards enabled
(`FUZZ_GUARDS=127`) and coverage export disabled. Foundry records 128 runs and 7,680
calls for each of the 14 invariant cases.

The run used Forge 1.5.1 (commit `b0a9dd9c`) and Solidity 0.8.24
(`e11b9ed9`) on Windows AMD64, with the default project profile, Cancun EVM,
and 200 optimizer runs. The fuzz configuration specifies seed `0x5eed` and 256 runs.
The invariant configuration specifies depth 60. The manifest records commands as argument arrays, the
selection filter, environment overrides, compiler input hashes, and dependency
revisions. Run the commands from the repository root with the indicated binaries
and a fresh scratch directory. Log line endings are normalized, and the local
user directory in a Forge cache warning is redacted.
[Verification manifest](manifest.json) · [Solidity compiler index](https://binaries.soliditylang.org/windows-amd64/list.json)
