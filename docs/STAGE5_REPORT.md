# Stage 5: Experimental Evaluation of Cross-Chain RWA Claim Integrity

Nov 16, 2026 · @Babu

Ten experiments were executed on the Stage 4 testbed: three independent anvil nodes, with real
per-chain reorganisations. The campaign comprised 2,082 runs, 33,930 recorded steps and 8,920
cross-chain transfers. Every configuration ran on identical seeded workloads.

Under the guarded model G, no invariant failed in any of 542 in-model runs (95% CI for the
per-run failure rate: 0–0.7%), and none of 1,494 attack transactions was accepted. Each guard
that a targeted experiment removed was followed by the violation that Stage 2 predicts for it. A
bridge-balance monitor would have missed 36.7% of the lock-and-mint runs that violated claim
conservation.

The guards' gas cost is concentrated in issuance (+83.8%) and user transfers (+6.2%). Debit and
credit cost the same as in the baseline. H4's gas criterion cannot be decided, because no
threshold was registered before the campaign.

All results come from a local, synthetic testbed and are relative to the stated assumptions.

## 1. What was executed

| Item | Value |
| --- | --- |
| Testbed | Stage 4 contracts (unchanged) plus a read-only `ClaimLens` monitor; three anvil 1.5.1 nodes (A 1001, B 1002, registry ledger R 1000) with `--prune-history 64` |
| Configurations | G, B (G1+G2+G3+G7) and G∖G1 … G∖G7, as relevant per experiment; both bridge modes in every experiment |
| Runs | E1 80, E2 180, E3 180, E4 120, E5 160, E6 270, E7 240, E8 432, E9 60, E10 360; total 2,082. Harness crashes: 0 |
| Data | 33,930 steps, 24,950 ownership changes, 8,920 transfers, 1,492 extinctions, 12,956 attestations (`dataset/`, 17 MB) |
| Seeds | master 20261116. The run seed hashes (experiment, mode, parameters, repetition) and excludes the configuration, so every comparison is paired |
| Invariants evaluated after every step | I1, I1⁼, I2, I3, W3, J (lock: escrow identity; burn: bridge accounts empty), frozen ≤ balance |
| Statistics | Wilson 95% CI for proportions; exact McNemar on paired runs (Holm-adjusted in E10); percentile bootstrap (10,000 resamples) for means and medians; linear regression where stated |

The protocol for each experiment (hypothesis, variables, injection, metrics, analysis) is fixed
in `docs/STAGE5_METHODOLOGY.md` and `experiments/catalogue.py`. Two corrections were made before
the reported data were produced, and both are recorded so the history is visible:

- **Monitor tracking order.** The first smoke run showed I1⁼ failing under G in normal operation.
  The monitor registered a new transfer only after recording its step. This was fixed before any
  reported run.
- **Request-tuple semantics.** After the first full execution, E5 data showed negative excess
  after reorganisations. The monitor had keyed settled extinctions by identifier, whereas the
  model's Set contains request tuples. The monitor was corrected to tuple semantics. E5, E8 and
  E10 were then re-executed, and the remaining experiments were re-executed with the same final
  code.

## 2. Results by research question

### RQ1 / H1: supply and bridge balance do not imply claim conservation

In lock-and-mint, the J check is the escrow identity that bridge-balance monitors such as [12]
track. Of the 248 in-model lock-mode runs that violated I1, 91 never violated J at any step:
36.7% [30.9, 42.9].

| Experiment | I1 runs undetected by J |
| --- | --- |
| E5 settlement before a reorganisation, issuance retry | 33 / 33 |
| E9 unauthorised issuance | 20 / 20 |
| E8 finality failures | 20 / 30 |
| E10 random adversarial | 18 / 69 |
| E2 replay, E3 late messages, E6 escrow drain, E7 interruption | 0 of their I1 runs (J detects these) |

This is executed-trace support for H1 and Proposition 2. The failures that J cannot see are
exactly those in the coupling between chain events and registry actions. Burn mode is excluded
from this count: there, the J check only asserts empty bridge accounts and is not the [12] monitor.

### RQ2 / H2: guards are sufficient and individually necessary

**Sufficiency (G).** No invariant was false at any of the 9,376 steps of the 542 in-model G runs.
No attack was accepted (0/1,494).

**Necessity.** Each removed guard reproduced the violation predicted for it:

| Guard removed | Experiment | Observed (both modes unless stated) |
| --- | --- | --- |
| G1 | E2 | Every duplicate credited in burn mode (350/350). In lock mode 332/350: 18 releases from escrow failed once the escrow on A was exhausted. Final excess = (r − 1)·Σamount exactly in all burn runs and in lock runs with r ∈ {2, 3}. |
| G2 | E8 | Transfers credited at depth 0. I1 violated for every reorg depth d ≥ 1 (all k). |
| G3 | E3 | Double claims equal to the share of late messages: 21.2% [13.7, 31.4] (burn, p_late 0.25) and 43.8% [33.4, 54.7] (burn, 0.5); lock 23.8% and 48.8%. G and B: 0 of 240 transfers per configuration and mode. |
| G3 | E7 | Resumed or retried deliveries after timeout refunds: 100% double claims for outages of 1.5×DL and 3×DL and for destination rejection; 0% with G3. |
| G4 | E5, E8 | Settlement on depth-0 evidence followed by a reorganisation: 19/40 E5 runs violate I1 (McNemar p = 3.8×10⁻⁶ vs G). E8: violation for every d ≥ 1. |
| G5 | E6, E10 | Forced transfer out of the escrow violates I1 in lock mode at every timing (9/9 runs each for B and G∖G5); no effect in burn mode (the bridge holds no value), as in Stage 3. |
| G6 | E5, E9, E10 | Issuance retry accepted in 19/19 retried runs. Role-only mint and re-issue on a stale holder view accepted 20/20 each; mean excess 178.7 units. E10 violation rate 70–85%. |
| G7 | E10 | I1⁼ and I2 fail (75% burn, 60% lock) while I1 never fails: Proposition 4. |

**E8 deterministic result.** For all 432 runs, I1 is violated if and only if the reorganisation
depth d exceeds the depth at which the relayer or settler acted. That depth is k with the
relevant guard and 0 without it. Outcomes are identical in both modes. G therefore never fails for
d ≤ k and always fails for d > k: the guarantee is exactly as strong as assumption T2.

**E10 (randomised).** Paired against G (40 pairs, both modes, Holm-adjusted), the following differ
significantly:

| Configuration | Holm-adjusted p |
| --- | --- |
| B | 9.3×10⁻¹⁰ |
| G∖G6 | 6.5×10⁻⁹ |
| G∖G7 | 8.9×10⁻⁸ |
| G∖G1 | 3.0×10⁻⁷ |
| G∖G5 | 6.1×10⁻⁵ |

G∖G2 (5/40 runs), G∖G4 (3/40) and G∖G3 (1/40) are **not** significant. The random mixture rarely
composes their failure conditions: for example, only 2 late-delivery-after-refund attempts
occurred per configuration. E3, E5, E7 and E8 test those guards directly and conclusively.

### RQ3 / H3: model counterexamples are executable failures

Stage 4 replayed CE1–CE6 as Forge tests. Stage 5 adds two kinds of evidence on independent nodes
with real reorganisations:

- **E5 and E8:** CE3 (settlement before a reorganisation) and CE2 (premature credit) arise in
  their original Stage 2 order.
- **E2, E3, E6 and E9:** CE1, CE6, CE4 and CE5 arise under randomised, seeded workloads.

In every case, the configuration lacking the corresponding guard reached the violation and G
rejected the step. No observation contradicts H3. This remains testing evidence, not a proof of
conformance (T4).

### RQ4 / H4: cost of the guards

| Operation (E1, 20 runs per cell) | G − B gas [95% CI] | Overhead |
| --- | --- | --- |
| Debit, Credit, Freeze, Unfreeze, Redeem, IssueAuth | 0 (CI contains 0) | 0% |
| Settle (G4) | +185 [179, 192] burn; +179 [173, 186] lock | 0.14% |
| User transfer (G5) | +2,449 [2,446, 2,452] | 6.2% |
| Issuance (G6: MintAuthorised vs MintByRole) | +33,822 [33,819, 33,826] | 83.8% |
| Recovery path (E7, per refunded transfer) | abort + refund ≈ 188.0k vs timeout refund ≈ 76.4k | +146% |

**Gas criterion of H4.** No threshold was recorded before Stage 5, so this criterion cannot be
evaluated as written. Choosing a threshold now, after seeing the data, would make the test
meaningless. The paper should either report H4's gas criterion as not tested or state openly
that the threshold was set after the fact. Per-transfer gas (debit and credit) is unchanged by
the guards, because B also contains G1, G2 and G7.

**Latency criterion of H4.** In blocks, the added settlement latency is exactly the finality
depth: redemption settlement waits 3 blocks under G and 0 under B. Transfer credits wait 3 blocks
in both, since B includes G2. Contract execution adds no blocks. This supports H4's latency
criterion in block terms.

**Wall-clock latency.** In this earlier campaign, descriptive pooled median debit-to-credit times
were 71.5–72.6 ms across the local Anvil cells. The current E1 analysis uses matched run medians
for statistical comparisons. These historical pooled timings describe the local testbed.
The [counterbalanced follow-up](../results/rq4-latency-followup/README.md) repeats E1 with
randomized G/B order within adjacent seed-matched pairs.

**Concurrency (E4).** Credit gas does not depend on N (regression slopes −0.22 to +0.04 gas per
extra transfer, all p ≥ 0.48). All 1,678 concurrent transfers completed, and 0 of 382
double-spend probes were accepted.

## 3. Unexpected and negative findings

1. **Identifier collision after reorganisation (new, not in the model).** The registry keys
   settlement by rid = (chain, nonce). After a reorganisation, a new redemption can reuse the rid
   of a settled-and-reorged one, and the new redemption then becomes permanently unsettleable.
   This occurred in 16 of 80 E5 runs without G4 and 2 E10 runs, and never under G. It is recorded
   as D20 in `docs/SPEC_DIFFERENCES.md`. Keying settlement by request hash would remove it.
2. **A freeze does not cover units in flight (Lv4, observed).** Freezing the recipient's full
   balance on B while a transfer was in flight left all arriving units unfrozen, in 18/18 runs and
   in every configuration. No guard addresses this. It confirms the Stage 2 statement that
   cross-chain administrative consistency is at best a timing property.
3. **Escrow caps damage in lock mode.** Without G1, replays that release from escrow on A fail
   once the escrow is exhausted (18 of 350 replays). Burn mode has no such cap.
4. **The timeout refund trades safety for recovery speed.** Without G3, transfers stuck behind a
   long outage are refunded at 660 s instead of 900–1,800 s, but every such transfer is later
   credited as well.
5. **Inconclusive cells.** In E10, G∖G2, G∖G3 and G∖G4 show low rates that are not significant
   (see RQ2). The random mixture is a weak test for these guards.

## 4. Uncertainty and threats to validity

- **Determinism.** Several intervals are degenerate (for example, E7 recovery times and E1
  settlement depth). These quantities are fixed by the schedule and the policy, not random, and
  the report says so rather than presenting them as estimates.
- **Reproducibility.** An earlier execution of seven experiments (E1–E4, E6, E7, E9) was compared
  field by field with the reported one (`results/stage5/reproducibility_check.txt`). All outcome
  fields are identical: run results, transfer statuses, ownership changes and messages. Gas
  differed by at most 60 gas (≤ 0.073%) on calls whose calldata embeds timestamps or signatures.
  Absolute block numbers differed where other experiments had run earlier on the same nodes.
- **Internal validity.** The monitor is test code. Its accounting identities (Out = holders +
  in-flight + pending; excess = Out − E) hold on all 33,930 steps. The two monitor defects found
  during the stage (Section 1) were fixed before the reported data were produced. The Stage 4
  suite (109 tests) still passes with the lens contract added.
- **Construct validity.** In burn mode the J check is not the [12] monitor, so RQ1 detection
  results are reported for lock mode only. Baseline B is operated by its natural policy (no
  finality wait for settlement, agent-role issuance). Its weaknesses are those of its missing
  guards, not added defects.
- **External validity.** All data are synthetic and come from anvil with instant mining and a
  k-confirmation rule. Violation rates in E5 and E10 depend on the chosen workload mixtures and
  are not estimates of real-world risk. No public-chain or incident data were used. Network
  latency, real validator behaviour and probabilistic finality were not measured.
- **Operational incident.** The first execution filled the disk: anvil persisted historical
  states, about 30 GB. The nodes were restarted with `--prune-history 64` after a test showed that
  snapshot reverts and receipt removal behave identically. Every reported run used that flag.

## 5. Deliverables

| Path | Content |
| --- | --- |
| `experiments/` | engine (`testbed.py`), catalogue E1–E10, runner, schema, analysis, execution comparison |
| `src/lens/ClaimLens.sol` | read-only monitoring contract |
| `dataset/` | six tables (CSV.gz and raw per experiment), JSON Schemas, data dictionary, manifest (seed, code hash, toolchain), README |
| `results/stage5/` | 16 tables (CSV + Markdown), 5 figures (PNG + PDF), `summary.json`, reproducibility check |
| `docs/STAGE5_METHODOLOGY.md` | pre-specified protocol per experiment |
| `scripts/run_stage5.sh` | full campaign plus analysis (about 60–80 minutes on 2 cores); `--smoke` takes about 6 minutes |

## 6. Outstanding for Stage 6 and beyond

- **H4 threshold.** Decide how to report H4's gas criterion (see RQ4).
- **D20.** Fix the registry key and re-run E5 and E10, or report the defect as a finding.
- **External validation.** A public-chain or incident dataset has not been built.
- **Compromised-committee (T1) campaign.** A campaign beyond the single Stage 4 scenario has not
  been run.
- **Further scope.** More than two chains, fees, and network-latency measurement under realistic
  block times remain out of scope.
