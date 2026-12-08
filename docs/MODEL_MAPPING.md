# Mapping from the Stage 2 formal model to the Solidity prototype

This document maps every state component, action, guard, invariant and counterexample of the
Stage 2 model (as amended after Stage 3) to the executable artefacts. Differences are listed
separately in `SPEC_DIFFERENCES.md`; a row here asserts correspondence only to the extent stated
there.

## 1. State

| Stage 2 element | Meaning | Implementation |
| --- | --- | --- |
| 𝒞 = {A, B} | home and secondary chain | two anvil nodes (chain ids 1001, 1002) in `harness/`; logical `chainTag` 1001/1002 in single-EVM Forge tests |
| Registry domain | off-chain authoritative registry | `AuthoritativeRegistry` on a third, never-reorganised node R (chain id 1000) |
| H | investor accounts | EOAs (`alice`, `bob`, `carol`, `dave`); anvil accounts 1–4 |
| β_c | bridge account on chain c | address of `CrossChainBridge` on c, stored as `BondToken.bridgeAccount` |
| bal_c : Acc_c → ℕ | balances incl. β_c | `BondToken` ERC-20 balances (`balanceOf`), decimals = 0 |
| frz_c : H → ℕ | frozen amount | `BondToken.frozen` |
| elig_c | eligible accounts | `BondToken.eligible` (identity-registry stand-in) |
| used_A | consumed authorisations | `BondToken.usedAuth` on chain A |
| nonce_c | next source nonce | `CrossChainBridge.nextNonce` |
| proc_c : id → {credited, aborted} | destination processing record | `CrossChainBridge.processed[id]` (`DstStatus`) |
| Debit(τ) ∈ L_src (per descriptor) | debited descriptors | `CrossChainBridge.debitCount[descHash]` |
| Credit(τ) ∈ L_dst (per descriptor) | credited descriptors | `CrossChainBridge.creditedDesc[descHash]` |
| Refund(τ) ∈ L_src | refunded descriptors | `CrossChainBridge.refunded[descHash]` |
| Ext(r) ∈ L_ch(r) | extinction requests | `BondToken.extinctionHash[rid]` and the `Extinction` event |
| Auth ⊆ 𝒜 × ℕ | issuance authorisations | `AuthoritativeRegistry.authAmount`, `authIds`, `totalAuthorised` |
| Set | settled extinctions | `AuthoritativeRegistry.settled`, `totalSettled` |
| ρ : H → ℕ | informational holder view | `AuthoritativeRegistry.holderView` (never read by a guard) |
| Net | attestation pool | signed EIP-712 attestations held off-chain by relayers / tests |
| F_c · T_c | finalised prefix · tentative suffix | harness: blocks at depth ≥ k (default k = 3) are final; Forge: the `finalised` flag the test asks the committee to sign |
| t | global clock | `block.timestamp` of the chain executing the step |
| τ = ⟨id, src, dst, from, to, amt, dl⟩ | transfer descriptor | `XTypes.Transfer{srcChain, nonce, dstChain, from, to, amount, deadline}`; id = keccak256(srcChain, nonce) |
| r = ⟨rid, ch, hold, amt, κ⟩ | extinction request | `XTypes.Extinction{chain, nonce, holder, amount, kind}`; rid = keccak256(chain, nonce) |

Derived quantities (Definitions 2–7 and identity J) are cross-domain and therefore computed by
monitors, not by any single contract: `test/utils/Fixture.sol` (`_out`, `_E`, `_U`, `_inFlight`,
`_pending`, `_J`) and `harness/system.py` (`System.accounting`). Only E is also exposed on-chain,
as `AuthoritativeRegistry.entitlement()`.

## 2. Transitions

| # | Model action | Contract function | Event(s) | Guard conditions enforced in code |
| --- | --- | --- | --- | --- |
| a1 | IssueAuth(α, n) | `AuthoritativeRegistry.issueAuth` | `IssuanceAuthorised` | ISSUER_ROLE; α fresh (`AuthExists`); n > 0 |
| a2 | Mint(α, h, n) | `BondToken.mintAuthorised`; `mintByRole` only if G6 off | `AuthorisedMint` / `RoleOnlyMint`, ERC-20 `Transfer` | home chain; AGENT_ROLE; **G6**: finalised `ATT_AUTH` attestation of `IssuanceAuthorised(α, n)` from `AuthoritativeRegistry` (T1) and α ∉ used_A; h ∈ H ∩ elig |
| a3 | Xfer(h, h′, a) | `BondToken.transfer`, `transferFrom` | `Transfer` | **G5**: h, h′ ≠ β_c; h′ ∈ elig; a ≤ bal − frz |
| a4 | Freeze / Unfreeze(h, a) | `freezePartial`, `unfreezePartial` | `TokensFrozen`, `TokensUnfrozen` | AGENT_ROLE; 0 ≤ frz ± a ≤ bal |
| a5 | Force(h, h′, a) | `forcedTransfer` | `ForcedTransfer`, `Transfer` | AGENT_ROLE; **G5**; h′ ∈ elig; a ≤ bal(h); frz(h) clipped to new balance |
| a6 | Recover(h, h′) | `recoverWallet` | `WalletRecovered`, `Transfer` | AGENT_ROLE; **G5**; h′ ∈ elig; moves bal and frz |
| a7 | Debit(τ) | `CrossChainBridge.debit`; `debitWithNonce` only if G7 off | `Debit`; token `Transfer` (lock or burn) | **G7**: id = (src, nextNonce++); from ∈ H; amt ≤ bal − frz; dst is the registered remote |
| a8 | Credit(τ) | `CrossChainBridge.credit` | `Credit`, `Transfer`, optional `TokensFrozen` | evidence = attestation of Debit(τ) by the remote bridge with matching descriptor hash; T1 via `AttestationVerifier.verify`; **G2**: `finalised`; **G1**: id ∉ dom(proc); to ∈ elig; post-credit freeze hook if `freezeIncoming[to]` or fully frozen |
| a9 | Abort(τ) | `CrossChainBridge.abort` | `Abort` | finalised Debit(τ) attestation; destination `block.timestamp > dl`; id ∉ dom(proc) |
| a10 | Refund(τ) | `CrossChainBridge.refund` | `Refund`; token `Transfer` | Debit(τ) canonical and not refunded; **G3**: finalised Abort(τ) attestation from the destination bridge (if G3 off: source `block.timestamp > dl`) |
| a11 | Ext(r) | `BondToken.redeem` (κ = redeem), `cancel` (κ = cancel) | `Extinction`, `Transfer` to 0 | rid fresh (contract nonce); hold ∈ H; redeem: amt ≤ bal − frz; cancel: AGENT_ROLE, amt ≤ bal; disabled on B in lock-and-mint |
| a12 | Settle(r) | `AuthoritativeRegistry.settle` | `ExtinctionSettled` | SETTLER_ROLE; evidence = attestation of Ext(r) by the registered token; T1; **G4**: `finalised`; r ∉ Set |
| a13 | Finalise_c(k) | no transaction | — | harness: confirmations; Forge: choice of `finalised` flag |
| a14 | Reorg_c(j) | `evm_snapshot` / `evm_revert` on one anvil node | — | harness scenarios S2–S4; Forge: `vm.snapshotState` / `revertToState` with a surviving stale attestation |
| a15 | Net(·) | relayer behaviour | — | duplicate, delay, reorder or withhold attestations; fuzz actions `deliverFinal` (repeatable), `deliverReorgedDebit`, `settleReorgedExt` |
| a16 | Tick | block timestamps | — | `vm.warp`, `evm_increaseTime` |

## 3. Guards

Each guard is one bit of the immutable `guards` field shared by the registry, both tokens and
both bridges (`src/libraries/Guards.sol`). G = 0x7F, baseline B = G1|G2|G3|G7 = 0x47, and G∖g
clears one bit, mirroring the TLA+ constants.

| Guard | Bit | Location | Rejection error |
| --- | --- | --- | --- |
| G1 replay protection | 0x01 | `CrossChainBridge.credit` | `AlreadyProcessed` |
| G2 finalised credit | 0x02 | `CrossChainBridge.credit` | `NotFinal` |
| G3 abort before refund | 0x04 | `CrossChainBridge.refund` | `WrongEvidence` / `NotFinal` |
| G4 finalised settlement | 0x08 | `AuthoritativeRegistry.settle` | `NotFinal` |
| G5 bridge-account isolation | 0x10 | `BondToken.transfer/transferFrom/forcedTransfer/recoverWallet` | `BridgeAccountTouched` |
| G6 entitlement-bound issuance | 0x20 | `BondToken.mintAuthorised` (always) and `mintByRole` (disabled) | `AuthUsed`, `WrongEvidence`, `NotFinal`, `G6Required` |
| G7 source nonce | 0x40 | `CrossChainBridge.debitWithNonce` (disabled) | `G7Enabled` |

## 4. Invariants and where they are checked

| Property | Forge deterministic | Forge stateful fuzz | Multi-node harness |
| --- | --- | --- | --- |
| I1 Out ≤ E | `_assertIntegrity` after each lifecycle step; CE tests | `invariant_I1_claimConservation` | `accounting()["I1"]` after each step |
| I1⁼ Out + U = E | same | `invariant_I1eq_noLoss` | `accounting()["I1eq"]` |
| I2 / W0 uniqueness | `test_CE1_*`, `test_Prop4_*` | `invariant_I2_uniqueness` (`debitsPerId`, `creditsPerId` ≤ 1) | — |
| I3 ownership consistency | `test_CE6_*`, `test_creditAbortExclusive` | `invariant_I3_ownershipConsistency` | — |
| I4 authorised issuance | `test_G6_*`, `test_CE5_*` | adversarial `remintUsedAuth`, `roleOnlyMint` + I1⁼ | — |
| I5 / W3 redemption integrity | `test_settleOnceOnly`, `test_CE3_*` | `invariant_W3_settledCanonical` | S3 `ce3_reorg` |
| I6 / W5 administrative consistency | `test_G5_*`, `test_CE4_*` | `force`/`recover` include β_c as candidate + J / I1⁼ | — |
| I7 finality | `test_G2_*`, `test_G3_*`, `test_G4_*` | tentative / reorged deliveries | S2, S3; S4 shows the boundary |
| J bridge identity (lock) | `_assertIntegrity`, `test_CE5_*` (J holds, I1 fails) | `invariant_bridgeAccounting` | `accounting()["J"]` |
| frz ≤ bal | `test_forcedTransferClipsFrozen` | `invariant_frozenWithinBalance` | — |

The step (action) parts of I4–I7 are not checked as temporal properties on the implementation.
They are covered indirectly: every step is followed by a state check, and each guard has a
targeted rejection test.

## 5. Counterexamples and propositions

| Stage 2/3 item | Forge test (ablation → violation; G → blocked) | Harness |
| --- | --- | --- |
| CE1 replay | `test_CE1_replay_violatesWithoutG1`, `test_CE1_replay_blockedInG` (both modes) | — |
| CE2 premature credit | `test_CE2_prematureCredit_*` (TLC's stale-attestation order) | `ce2_reorg` (original order: credit before reorg) |
| CE3 redemption under reorg | `test_CE3_violatesWithoutG4`, `_violatesInBaseline`, `_blockedInG` | `ce3_reorg` (original order: settle before reorg), configs B, G∖G4, G |
| CE4 forced transfer from escrow | `test_CE4_violatesWithoutG5`, `_violatesInBaseline`, `_inFlight_withoutG5`, `_blockedInG` (lock) | — |
| CE4 analogue, burn mode | `test_CE4analogue_burn_withoutG5` (I1 holds, I1⁼ fails) | — |
| CE5 recovery by re-issue | `test_CE5_violatesWithoutG6`, `_violatesInBaseline` (J holds), `_shortest_*`, `_blockedInG` | — |
| CE6 timeout refund | `test_CE6_timeoutRefund_violatesWithoutG3`, `test_CE6_blockedInG` | — |
| Prop. 1 supply sums | `test_prop1_supplySumOvercounts` (lock) | `supA`, `supB` recorded per step |
| Prop. 2 supply/J insufficient | `test_CE3_*` (no bridge events), `test_CE5_*` (J holds) | `ce3_reorg` records `bridge_events = 0` |
| Prop. 4 G7 | `test_Prop4_noLoss_violatesWithoutG7`, `test_Prop4_stuckTransfer_withoutG7`, `test_Prop4_blockedInG` | — |
