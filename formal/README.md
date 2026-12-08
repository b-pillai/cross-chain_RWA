# Formal Mechanization & Decomposed Inductive Proofs (Section IX)

This directory addresses the Section VII-E / Section IX gaps:
1. **`tla/RWACrossChainInductive.tla` + `Stage*.cfg`**: Decomposes the monolithic TLA+ inductive invariant (`IndInv = TypeOK /\ WF+ /\ (E = Out + U)`) for **Apalache** by:
   - Replacing recursive log folds (`fold`) in `Next` with incremental state + `ReorgStep(c)` + incremental ghost sums (`sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth`).
   - Separating the proof obligations into three staged invariants:
     - `StageA_Type.cfg` (`IndInv_Type`): types, freeze bounds, finality bounds, monotone nonces.
     - `StageB_WFPlus.cfg` (`IndInv_WFPlus`): log well-formedness `WF+` (**Lemma 2**).
     - `StageC_Accounting.cfg` (`IndInv_Accounting`): counting identity (**Lemma 1**), claim conservation (**Theorem 1** / **Corollary 1**), and supply identities (**Proposition 1**).
2. The Isabelle/HOL theory and session definition provide state-level accounting and conditional reachable-state results. See the preservation obligation below.
3. **`verify_inductive_steps.py`**: Executable Python verification of all 18 transitions (`a1`–`a16`) across both `"burn"` and `"lock"` modes against all three decomposed stages and Propositions 1–2.
4. **`tla/RWACrossChainMulti.tla` + `MultiChain_*.cfg` + `verify_multi_chain.py`**: Generalizes the model with **D8** (per-chain recipient eligibility `elig[c]` and `SetEligible`), **D9** (non-unit amounts `{1, 2}` and general partial amounts), and **Section VIII-D** ($N > 2$ chains, multi-chain native issuance across `IssuanceChains`, generalized lock-mode escrow invariant `J_Multi`, and cross-chain authorization-uniqueness guard **G8** blocking counterexample `CE8`).

## Archived checker evidence

The [checker archive](checker-evidence/README.md) gives verdicts, bounds, and replay commands.
Its [manifest](checker-evidence/manifest.json) records tool versions, log hashes, and exact
input snapshots for fresh runs. Recovered Apalache logs are listed separately with their
original command arguments and the limitations of historical input provenance.

## Running
- Local Python inductive cross-checks:
  ```bash
  python3 formal/verify_inductive_steps.py
  python3 formal/verify_multi_chain.py
  ```
- Apalache (requires `apalache-mc`):
  ```bash
  # Bounded Init checks (Lock & Burn, length=3):
  apalache-mc check --cinit=CInit_Lock --init=Init --next=Next --inv=IndInv_Accounting --length=3 formal/tla/RWACrossChainInductive.tla
  apalache-mc check --cinit=CInit_Burn --init=Init --next=Next --inv=IndInv_Accounting --length=3 formal/tla/RWACrossChainInductive.tla

  # Decomposed 1-step inductive checks (length=1, Len(log[c]) <= 1 symbolic pre-states):
  apalache-mc check --config=formal/tla/StageA_Type.cfg --length=1 formal/tla/RWACrossChainInductive.tla
  apalache-mc check --cinit=CInit_Burn --init=InitInd_StageB --next=Next --inv=IndInv_WFPlus --length=1 formal/tla/RWACrossChainInductive.tla
  apalache-mc check --cinit=CInit_Burn --init=InitInd_StageC --next=Next --inv=IndInv_Accounting --length=1 formal/tla/RWACrossChainInductive.tla
  apalache-mc check --config=formal/tla/StageB_WFPlus.cfg --length=1 formal/tla/RWACrossChainInductive.tla
  apalache-mc check --cinit=CInit_Lock --init=InitInd_StageC --next=Next --inv=IndInv_AccountingDelta --length=1 formal/tla/RWACrossChainInductive.tla
  ```
- TLC multi-chain / D8 / D9 / G8 & Proposition 2 checks (requires `tla2tools.jar` + Java):
  - `MultiChain_G_3chains_Amounts12.cfg` (3 chains, burn mode, `Amounts = {1, 2}`, multi-chain issuance with `G8 = TRUE`)
  - `MultiChain_Lock_3chains_Amounts12.cfg` (3 chains, lock mode, `Amounts = {1, 2}`, generalized escrow `J_Multi`)
  - `MultiChain_NoG8_CE8.cfg` & `MultiChain_NoG1.cfg`..`MultiChain_NoG7.cfg` (single-guard ablations exhibiting violations when each guard `G1`–`G8` is removed)
  - `Prop2_Lock_SilentUnderJ.cfg` / `Prop2_Burn_SilentUnderJburn.cfg` (exhibits reachable Proposition 2 / H1 counterexample traces under Baseline `B` where `J_Multi` holds with bridged circulation `sumC > 0` while `Out > Ent`)
  - `MultiChain_Lv1d_Multi.cfg` (liveness `Lv1d_Multi` under `FairSpec` + `Lv1dConstraint`) and `MultiChain_Witness_*.cfg` (`Witness_3ChainHop`, `Witness_D8_AbortRefund`, `Witness_D9_PartialFreeze`, `Witness_MultiNative`) non-vacuity checks in `RWACrossChainMulti.tla`
  - **Note on inductive scope**: In `RWACrossChainInductive.tla`, `IndInv_Type` standalone uses `ForwardNext` in `Mode = "burn"` (`Mode = "lock"` escrow positivity `bal["A"]["beta_A"] >= 0` depends on `IndInv_WFPlus`, configured with full `Next` in `StageB_WFPlus.cfg` and `IndInv_AccountingDelta`), and symbolic pre-states in `InitSymBase` bound `Len(log[c]) <= 1` (`Init -> Next --length=3` checks reachability up to length 3).
- Isabelle/HOL (requires `isabelle`):
  ```bash
  isabelle build -D formal/isabelle
  ```

## Isabelle preservation obligation

The Isabelle/HOL development provides state-level accounting theorems and a conditional reachable-state corollary. Ordinary and forced self-transfers preserve balances, as in the Solidity and TLA+ models. Forced self-transfers still apply the freeze adjustment. A shared balance-update function expresses the forward and inverse movement.

The counterexample in lemma wf_plus_step_counterexample explains the failure of the previous all-state implication. The accounting equations admit a pre-state whose balance disagrees with an ordinary transfer recorded in its log. Rolling back that entry changes the aggregate balance. The corollary now requires preservation from reachable pre-states as an explicit, open premise.

To discharge the premise, the induction needs a relation between each chain's log and its live rollback state, including balances, freezes, nonces, and processing state. A local Isabelle build is required to check the proof scripts.
