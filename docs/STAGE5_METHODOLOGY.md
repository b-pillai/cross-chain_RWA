# Stage 5 experimental methodology

The protocol below was fixed in `experiments/catalogue.py` before the full campaign was run.
Hypotheses and expected outcomes are therefore predictions, not descriptions of results. Results
are reported in `results/stage5/` and in the Stage 5 report.

## 1. Testbed and controlled conditions

| Aspect | Setting |
| --- | --- |
| Chains | three independent anvil 1.5.1 nodes: A (chain id 1001, home), B (1002, secondary), R (1000, registry ledger, never reorganised) |
| Contracts | Stage 4 contracts, unchanged; guard configuration set by the immutable bit mask |
| Configurations | G (all guards, 0x7F); B (baseline: G1, G2, G3, G7; 0x47); G∖Gi (one guard removed) |
| Modes | burn-and-mint and lock-and-mint, for every experiment |
| Genesis per run | 4 holders × (800 units on A + 200 on B), fully authorised: E = 4000, U = 0, Out = 4000. Snapshot-restored before each run, so runs are independent |
| Verifier (T1) | 2-of-3 committee. Honest attester: signs only facts on the current canonical chain; `finalised` iff depth ≥ k |
| Finality rule | k = 3 confirmations, except E8, which varies k ∈ {1, 3, 6} |
| Clock | one simulated clock; `advance(s)` sets the next block timestamp on A, B and R |
| Reorganisation | E5, E8, E10: per-chain snapshot before every block; a reorg of depth d reverts the last d blocks of one chain and mines d replacement blocks |
| Honest operating policy | each configuration is operated by its own rules: credits wait for k confirmations iff G2 is on; settlement waits for k iff G4 is on; issuance uses registry-authorised minting iff G6 is on, otherwise the conventional agent-role mint after the registry records the authorisation |
| Seeds | master seed 20261116; run seed = SHA-256(master, experiment, mode, parameters, repetition). The configuration is excluded, so every configuration executes the same workload (paired design) |
| Labels | each step has intent `honest`, `fault` (injected failure, operator error, reorganisation) or `attack`. An attack *succeeds* if its transaction is accepted |

**Baseline fairness.** B is the same code as G with three guards switched off, and it is
operated by the policy natural to a design without those guards. B's relayer still waits for
finality (G2 is part of B), and B's issuer still records every issuance in the registry. B's
weaknesses are therefore exactly those of the missing guards. No weakness was added to B's
implementation.

**Primary dependent variables.** These are evaluated after every step:

- violation of I1 (Out ≤ E), I1⁼ (Out + U = E), I2, I3, W3, J, and the cross-mode bridge-flow monitor J_bridge (J in lock mode; net bridge flow == −in_flight with empty bridge accounts in burn mode), and whether frozen amounts stay within balances;
- excess claims Out − E;
- attacks accepted;
- gas used;
- settlement depth in blocks;
- simulated time to a terminal state;
- local wall time.

## 2. Experiments

### E1 Normal cross-chain transfers
- **Objective:** establish correctness and cost of honest operation.
- **Hypothesis H-E1:** G and B both complete all honest operations without any invariant failure. G costs extra gas only on issuance (G6) and user transfers (G5), and adds k blocks of redemption-settlement latency (G4); transfer latency is k in both, because B includes G2.
- **Pre-registered RQ4 / H4 gas thresholds (`H4_GAS_THRESHOLDS`, see `docs/H4_PREREGISTRATION.md`):** Debit ≤ 5% (≤ 5,000 gas), Credit ≤ 5% (≤ 5,000 gas), Xfer ≤ 10% (≤ 3,000 gas), Settle ≤ 1% (≤ 1,000 gas), batched issuance `MintAuthorisedBatch` amortized per holder (n = 4) ≤ 35% (≤ 15,000 gas), and individual Merkle-proofed issuance `MintAuthorisedWithProof` ≤ 25% (≤ 10,000 gas) relative to unguarded `MintByRole`.
- **Independent variables:** configuration {G, B}; mode.
- **Controlled:** genesis; k = 3; workload seed.
- **Workload:** 10 transfers in random directions with random amounts, then issuance, a domestic transfer, a freeze and unfreeze, and a redemption followed by settlement.
- **Injection:** none.
- **Expected:** 100% completion, no violations, equal debit and credit gas, higher issuance gas in G.
- **Metrics:** gas per action; credit and settlement depth (blocks); local wall time from debit to credit.
- **Repetitions:** 20 per cell.
- **Statistics:** bootstrap 95% CI of mean gas and of the G − B difference. Pooled transfer wall-clock medians are descriptive. The two-sided exact sign test uses one median per run and matches G and B by mode, scenario, repetition, and workload seed. It excludes ties. The fixed configuration order makes the wall-clock comparison exploratory.

### E2 Message replay and duplication
- **Hypothesis H-E2:** with G1 (G and B), no duplicate or cross-destination replay is accepted. Without G1, each duplicate is credited, and final excess = (r − 1) × Σ amount exactly.
- **Independent variables:** duplication factor r ∈ {2, 3, 5}; configuration {G, B, G∖G1}; mode.
- **Workload:** 5 transfers; every finalised attestation is delivered r times in random order; one cross-destination replay per run.
- **Metrics:** replays accepted; violations; excess compared with its prediction.
- **Repetitions:** 10 per cell.
- **Statistics:** counts and exact prediction check.

### E3 Delayed and reordered messages
- **Hypothesis H-E3:** with G3, every transfer ends credited or refunded, never both. Without G3, every message delivered after a timeout refund is credited, so the share of double claims rises with the share of late messages.
- **Independent variables:** p_late ∈ {0, 0.25, 0.5}; configuration {G, B, G∖G3}; mode.
- **Workload:** 8 transfers, deadline 600 s. Delivery delays are U(30, 540) s on time and U(601, 1800) s when late, in random order.
- **Recovery:** the sender's agent acts at deadline + 120 s, using abort and refund with G3, or a timeout refund without G3.
- **Injection:** late delivery.
- **Metrics:** transfer final status; double-claim share.
- **Repetitions:** 10 per cell.
- **Statistics:** Wilson 95% CI.

### E4 Concurrent transfers
- **Hypothesis H-E4:** all transfers complete in any delivery order; every double-spend probe is rejected; credit gas does not depend on N.
- **Independent variables:** N ∈ {2, 8, 32} in flight; configuration {G, B}; mode.
- **Injection:** with probability 0.25 after each debit, the sender attempts to redeem its remaining free balance + 1 (a double-spend probe).
- **Metrics:** completion; probes accepted; violations; credit gas.
- **Repetitions:** 10 per cell.
- **Statistics:** Wilson CI; linear regression of credit gas on N.

### E5 Issuance and redemption races
- **Hypothesis H-E5:** G never violates I1. Without G4 (B, G∖G4), an in-model reorganisation (depth 1..k) after settlement leaves claims above E. Without G6 (B, G∖G6), an issuance retry duplicates claims. The transfer–redemption race never lets both operations succeed.
- **Independent variable:** configuration {G, B, G∖G4, G∖G6}; mode. Per run, a reorganisation occurs with probability 0.5 and an issuance retry with probability 0.5, both seeded.
- **Metrics:** violations; settled-but-reorged redemptions; retries accepted; race outcome.
- **Repetitions:** 20 per cell.
- **Statistics:** Wilson CI; exact McNemar against G.

### E6 Administrative freezing during settlement
- **Hypothesis H-E6:** freeze, recovery and cancellation never break I1. A forced transfer out of the escrow breaks I1 in lock mode iff G5 is off. A freeze on one chain does not stop units already in flight.
- **Independent variables:**
  - action ∈ {freeze_sender_src, freeze_recipient_dst, recover_sender_src, cancel_recipient_dst, force_escrow};
  - timing ∈ {before_debit, in_flight, after_credit};
  - configuration {G, B, G∖G5};
  - mode.
- **Workload:** one transfer A→B.
- **Metrics:** violations; transfer outcome.
- **Repetitions:** 3 per cell.

### E7 Bridge interruption and recovery
- **Hypothesis H-E7:** with G3 each transfer ends in exactly one terminal state. Without G3, deliveries resumed or retried after a timeout refund are credited. G3 makes recovery take as long as the relayer is unavailable (it needs the destination's abort), whereas a timeout refund needs only the source.
- **Independent variables:** kind ∈ {relayer_outage, destination_reject}; outage duration D ∈ {0.5, 1.5, 3.0} × deadline (600 s); configuration {G, B, G∖G3}; mode.
- **Workload:** 6 transfers.
- **Metrics:** final status; simulated time from debit to first terminal state; recovery gas.
- **Repetitions:** 10 per cell.
- **Statistics:** median with bootstrap CI; Wilson CI.

### E8 Simulated finality failures
- **Hypothesis H-E8:**
  - A configuration that acts at depth k never violates I1 for d ≤ k, and violates it for every d > k.
  - A configuration that acts at depth 0 violates it for every d ≥ 1. This covers transfers without G2, and redemptions without G4, including B for redemptions.
  - The latency cost of safety is exactly k blocks.
- **Independent variables:**
  - k ∈ {1, 3, 6};
  - d ∈ {0..8};
  - object ∈ {transfer, redemption};
  - configuration {G, B, G∖G2, G∖G4};
  - mode.
- **Note:** runs with d > k violate assumption T2 and are flagged `in_model = False`.
- **Metrics:** violation; action depth.
- **Repetitions:** 1 per cell. The outcome is deterministic given (config, k, d, object); determinism is checked across the two modes.

### E9 Unauthorised issuance attempts
- **Hypothesis H-E9:** under G every unauthorised attempt is rejected and authorised issuance succeeds. Without G6 (B, G∖G6), role-only mint and re-issue on a stale holder view succeed and create claims beyond E.
- **Attempts (each run, seeded order):**
  - role-only mint;
  - reuse of a consumed authorisation;
  - amount inflation;
  - forged registrar signature;
  - a non-agent using a valid signature;
  - a mint on the secondary chain;
  - a signature issued for another token;
  - re-issue on a stale holder view;
  - an honest control issuance.
- **Configuration:** {G, B, G∖G6}; mode.
- **Repetitions:** 10 per cell.

### E10 Asset-claim consistency under a randomised adversarial workload
- **Hypothesis H-E10:** G shows no invariant failure in any run. Each ablation and B fails in a non-zero share of runs, on the invariant protected by the missing guard.
- **Workload:** 40 actions per run. With probability 0.7 an action is honest, drawn from 11 weighted action types. With probability 0.3 it is adversarial or a fault, drawn uniformly from:
  - replay of a credited message;
  - in-model reorganisation (depth 1..k) of A or B;
  - delivery after a refund;
  - forced transfer from a bridge account;
  - recovery of a bridge account;
  - role-only mint;
  - reuse of a consumed authorisation;
  - identifier reuse.
- **Independent variable:** configuration (all 9); mode.
- **Repetitions:** 20 per cell.
- **Statistics:** Wilson CI per cell; exact McNemar against G, paired by (mode, rep).

### E11 Realistic network delay, inter-chain clock skew (D4), and probabilistic / Casper-FFG finality
- **Hypothesis H-E11:** Under G, inter-chain clock skew (`skew_b ∈ {-180, 0, +180}` s), non-zero block intervals (`block_time_s ∈ {2, 12}` s), and propagation delay (`net_delay_s ∈ {15, 120}` s) affect only liveness/recovery timing and never violate I1 or I3; in-model reorgs under either `k_conf` (`k = 3`) or `casper_ffg` (2-epoch finality) are safe while deeper reorgs violate T2 (`in_model = False`). Without G3 (B, G∖G3), positive skew or delay causes premature timeout refunds and double claims.
- **Independent variables:** `finality_model ∈ {k_conf, casper_ffg}`; `block_time_s ∈ {2, 12}`; `net_delay_s ∈ {15, 120}`; `skew_b ∈ {-180, 0, +180}`; `reorg_d ∈ {0, 2, 4}`; configuration {G, B, G∖G3}; mode.
- **Repetitions:** 5 per cell.

## 3. What the experiments can and cannot establish

The dataset is entirely synthetic. It was generated on local anvil nodes with controlled fault
injection; no public-chain or proprietary financial data was used. A historical-incident dataset
was not built in this stage, so external validity against deployed bridges is not established.

The dataset can establish:

- which guard configurations admit which violations under the injected conditions;
- with what frequency they do so under the stated workloads;
- the gas cost of each guard on these contracts;
- the latency cost of each guard in blocks, under a k-confirmation rule.

The dataset cannot establish:

- network latency or throughput, because anvil mines instantly and wall times measure only local RPC processing;
- behaviour under real consensus finality or real validator sets;
- frequencies of failure in production;
- any legal property.

Violation rates in E5 and E10 depend on the chosen workload mixture and are not estimates of
real-world risk. Their role is to compare configurations on identical inputs.
