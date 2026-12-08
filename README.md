# Cross-chain tokenised bond prototype: Stage 4 implementation

This is an executable Solidity prototype of the Stage 2 model "Formal System Model for Cross-Chain
RWA Claim Integrity", verified with TLA+ in Stage 3. It represents one tokenised government bond
issue on two EVM chains (A home, B secondary). It supports lock-and-mint and burn-and-mint
transfers and an authoritative registry on a third ledger.

The seven protocol guards G1–G7 are configuration bits. The guarded model G, the baseline B and
every single-guard ablation G∖g are therefore the *same contracts* with different flags, exactly
as in the TLA+ specification. This makes controlled security experiments like-for-like.

This is a research prototype for controlled experiments on local chains. It is not
production-ready financial infrastructure, it has not been audited, and it does not implement
ERC-3643 (see `docs/SPEC_DIFFERENCES.md`, D16).

## Contents

```
src/
  AttestationVerifier.sol     m-of-n committee verifier (assumption T1), EIP-712 attestations
  AuthoritativeRegistry.sol   Auth, Set, rho, entitlement E; Settle with guard G4
  BondToken.sol               bond token (decimals 0), eligibility, partial freeze, forced transfer,
                              recovery, redeem/cancel, bridge hooks; guards G5, G6
  CrossChainBridge.sol        Debit / Credit / Abort / Refund, lock or burn mode; guards G1, G2, G3, G7
  libraries/Guards.sol        guard bit flags (G = 0x7F, B = 0x47)
  libraries/XTypes.sol        transfer descriptor, extinction request, attestation, hashing
script/
  Deploy.s.sol, Wire.s.sol    Foundry deployment per domain and cross-domain wiring
test/
  utils/Fixture.sol           single-EVM fixture: A, B and R; Out/E/U/InF/Pend/J accounting
  unit/                       47 unit tests (verifier, registry, token, bridge)
  integration/Lifecycle.t.sol full lifecycle, concurrency, races, freeze during settlement (both modes)
  integration/Counterexamples.t.sol  CE1–CE6, Prop. 1, 2, 4: violation under G∖g or B, blocked under G
  invariant/                  stateful fuzzing: 23 handler actions incl. adversarial; 7 invariants
harness/                      Python: three anvil nodes, deployment, honest attester with k-confirmation
                              finality, integrity monitor, real per-chain reorganisation scenarios
scripts/                      setup, deploy_local, run_ablation_fuzz, reproduce, result parsers
docs/MODEL_MAPPING.md         states, transitions, guards, invariants, counterexamples -> code and tests
docs/SPEC_DIFFERENCES.md      every difference between the specification and the contracts
results/                      outputs of the runs recorded in this package (see "Recorded results")
deployments/                  addresses written by deploy_local.sh and the harness (regenerated on each run)
```

## Dependency versions (as used for the recorded results)

| Component | Version |
| --- | --- |
| Foundry (forge, anvil, cast) | 1.5.1-stable, commit b0a9dd9c |
| Solidity compiler | 0.8.24, EVM cancun, optimizer 200 runs |
| OpenZeppelin Contracts | v5.1.0 (69c8def5f222ff96f2b5beff05dfba996368aa79) |
| forge-std | v1.11.0 (8e40513d678f392f398620b3ef2b418648b33e89) |
| Python | 3.13.18 (3.10 or later should work; only 3.13 was tested) |
| web3 / eth-account / eth-abi | 7.6.0 / 0.14.0 / 6.0.0 |

The Solidity dependency revisions are pinned in `foundry.lock`, and the Python ones in
`harness/requirements.txt`. Fuzzing is configured with the seed `0x5eed` (`foundry.toml`).
Two runs of identical code nevertheless produced different call sequences in this Forge version
(the per-action counts in `results/invariant_coverage_summary.txt` differed by a few percent).
Fuzz *verdicts* were the same in every run made, but exact call counts are not reproducible.

## Installation

1. Install Foundry 1.5.1: `curl -L https://foundry.paradigm.xyz | bash && foundryup --install 1.5.1`,
   or download the release archive for your platform from
   github.com/foundry-rs/foundry/releases and put `forge`, `anvil` and `cast` on the PATH.
2. In a Git checkout, run `git submodule update --init --recursive` to check out the
   pinned Solidity dependencies. From this directory, run `./scripts/setup.sh`. It initialises git if needed, installs the
   pinned libraries with `forge install`, installs the Python requirements and compiles. On a
   system-managed Python, add `PIP_FLAGS=--break-system-packages` or use a virtual environment.

## Running

| Command | What it does |
| --- | --- |
| `forge test` | project test suites, including unit, integration, and invariant checks |
| `make unit` / `make integration` / `make invariant` | subsets |
| `./scripts/run_ablation_fuzz.sh` | invariant suite against G, G∖G1 … G∖G7 and B in both modes; writes `results/ablation_fuzz.tsv` |
| `python3 -m harness.scenarios [name]` | three-node scenarios with real reorganisations (starts and stops anvil) |
| `./scripts/deploy_local.sh` | starts three anvil nodes and deploys with Foundry scripts (`MODE=lock\|burn`, `GUARDS=0..127`) |
| `make gas`, `make coverage` | gas report and line/branch coverage |
| `./scripts/reproduce.sh` | regenerates every file in `results/` |

The [Foundry verification report](results/foundry-verification/README.md) reconciles the
compiled inventory with the historical log and the latest scoped run.

Guard configurations: G = 127, B = 71, G∖G1 = 126, G∖G2 = 125, G∖G3 = 123, G∖G4 = 119,
G∖G5 = 111, G∖G6 = 95, G∖G7 = 63.

Chains in the harness: A = chain id 1001 on port 8545, B = 1002 on 8546, R (registry ledger) =
1000 on 8547. Accounts are anvil's public development keys: 0 admin/issuer/relayer, 1–4 holders,
5–7 committee (threshold 2), 8 registrar.

## Recorded results

All of the following were produced by actual runs in the build environment on 16 November 2026.
The logs are in `results/`.

- **Compilation:** `forge build` succeeded with no errors or warnings (`results/logs/forge_build.log`).
- **Tests:** 109 passed, 0 failed (`results/logs/forge_test.log`). Breakdown: 47 unit, 12
  lifecycle (6 per mode), 36 counterexample (15 burn, 21 lock), and 14 invariant (7 per mode,
  each 128 runs × 60 calls).
- **Invariant coverage under G:** every honest action took effect in more than 100 of the 903
  recorded runs per mode (the minimum, for `unfreeze`, varies between runs). The seven adversarial actions took effect zero times: role-only mint,
  re-mint of a consumed authorisation, chosen-nonce debit, tentative credit, credit of a
  reorged debit, timeout refund, and settlement on reorged evidence
  (`results/invariant_coverage_summary.txt`; regenerate with `RECORD_COVERAGE=true forge test`
  after deleting `results/invariant_coverage_*.csv`, as `reproduce.sh` does). The 903 records exceed the 7 × 128 = 896 runs by 7,
  because `afterInvariant` was invoked 7 more times than there were runs. The cause was not
  investigated; it does not affect the totals materially.
- **Ablation fuzzing** (`results/ablation_fuzz.tsv`, from the final `reproduce.sh` campaign): G
  passes all seven invariants in both modes, and every G∖g and B violates at least one. The
  pattern agrees with Stage 3: G∖G5 in burn mode and G∖G7 in both modes did not violate I1 in either campaign. G∖G7
  violates I2 in both modes, but its I1⁼ violation (Proposition 4) was not found in this
  campaign. An earlier campaign found it in burn mode only. The fuzzer therefore reaches it only
  occasionally; the deterministic test `test_Prop4_noLoss_violatesWithoutG7` exhibits it in both
  modes.
- **Multi-node harness** (`results/harness/`, `results/harness_console.txt`): G preserves I1 and
  I1⁼ in the happy paths of both modes and in CE2/CE3 with real reorganisations. G∖G2 (CE2), and
  G∖G4 and B (CE3), end with Out > E. Two scenarios deliberately violate an assumption: S4
  (reorganisation deeper than k, T2) and S5 (compromised committee, T1). Both end with Out > E
  under G, which marks the boundary of the guarantees.
- **Coverage** (`results/logs/forge_coverage.log`, compiled with `--ir-minimum`): contracts 98.1%
  of lines, 93.6% of statements, 71.9% of branches.
- **Gas** (`results/logs/forge_gas_report.log`): aggregated over all non-invariant test calls,
  which mix configurations and code paths. It is an indication only, not a controlled
  measurement. Controlled gas and latency measurement belongs to Stage 5.

## What these results do and do not establish

They show that the contracts behave as model G prescribes on every executed trace, that each
guard blocks its Stage 2 counterexample, and that removing a guard re-enables the
counterexample in the code. That is evidence for implementation conformance (T4) obtained by
testing. It is not a proof: no property of the Solidity code has been formally verified. The
single-EVM tests approximate reorganisations; only the harness performs real per-chain
reorganisations, and only for the scenarios listed. Nothing here measures performance under
realistic network conditions, and nothing bears on legal entitlement (assumptions L1–L6).

## Stage 5: experimental evaluation

Ten experiments (E1–E10) compare G, the baseline B and the single-guard ablations on identical
seeded workloads. They run on three anvil nodes with real per-chain reorganisations. The
recorded campaign comprises 2,082 runs and 33,930 steps.

| Path | Content |
| --- | --- |
| `docs/STAGE5_METHODOLOGY.md` | protocol per experiment: hypothesis, variables, injection, metrics, statistics |
| `docs/STAGE5_REPORT.md` | results, uncertainty, threats to validity |
| `experiments/` | engine, catalogue, runner, schema, analysis, execution comparison |
| `dataset/` | runs, steps, ownership, transfers, extinctions, messages; JSON Schemas; data dictionary; manifest |
| `results/stage5/` | tables, figures, `summary.json`, reproducibility check |

Run it with `./scripts/run_stage5.sh` (full campaign plus analysis, about 60–80 minutes on 2
cores) or `./scripts/run_stage5.sh --smoke`. The analysis additionally needs
`pip install -r harness/requirements-analysis.txt` (versions used: numpy 2.5.3, scipy 1.18.1, pandas 3.0.5, matplotlib 3.11.2, tabulate 0.10.0).

The [RQ4 latency follow-up](results/rq4-latency-followup/README.md) repeats the honest E1
workload with randomized, balanced G/B order and analyzes paired run medians.
