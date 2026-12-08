# Differences between the formal specification and the executable contracts

Each item is classified as follows. A **refinement** adds detail that the model abstracts away
and does not admit behaviour the model forbids. An **approximation** realises a model element
by a mechanism whose equivalence rests on an assumption stated here. A **deviation** is a
behaviour that differs from the model. An **omission** is a model or standard element that is
not implemented.

Conformance between the contracts and model G (assumption T4) is supported by testing only:
deterministic tests, stateful fuzzing and multi-node scenarios. No property of the Solidity code
has been proved.

## Approximations

**D1 — Registry authorisation reaches chain A via `AttestationVerifier` (closed T6′ gap).** In the model, guard G6 reads Auth directly. Originally the prototype accepted a single-key EIP-712 signature from a registrar key (`T6'`, stronger than `T6`). `BondToken.mintAuthorised` now verifies a finalised `AttestationVerifier` attestation (`ATT_AUTH`) of `IssuanceAuthorised(alpha, n)` emitted by the registered `AuthoritativeRegistry` on ledger R, together with `alpha notin used_A`. This unifies registry-to-chain evidence with the bridge's `T1` verifier-soundness model and eliminates the standalone `T6'` assumption; `test_CE5_unrecordedRegistrarSignature_blockedInG` verifies that an unrecorded single-key registrar signature is rejected.

**D2 — Verification soundness (T1) is a 2-of-3 committee.** `AttestationVerifier` accepts an
attestation signed by a threshold of distinct committee members. Each attestation carries an
explicit `finalised` flag. In the TLA+ specification, guard G2 restricts which events enter Net;
in code, G2 is the consumer refusing `finalised = false`. The two coincide if the committee is
honest, meaning it signs `finalised = true` only for events in the finalised prefix. Scenario S5
(`compromised_committee`) shows what happens outside T1: two compromised keys suffice to credit
500 units that were never debited.

**D3 — Finality (T2) is a k-confirmation rule.** The harness attester treats a block at depth ≥ k
(default k = 3) as final. Real chains provide either probabilistic finality or economic finality
with their own rules. Scenario S4 (`deep_reorg`) reorganises A deeper than k, removes a debit that
had already been credited, and shows I1 failing under G. The guarantees are conditional on T2.

**D4 — One global clock becomes two chain clocks.** Abort compares the destination's
`block.timestamp` with dl. The timeout refund, reachable only without G3, compares the source's
`block.timestamp`. Clock skew between chains is not modelled. Under G it affects only liveness
(how soon Abort becomes enabled), not safety.

**D5 — Reorganisation in single-EVM Forge tests.** `vm.revertToState` reverts every domain
together. The Forge tests therefore represent a reorganisation of A by an attestation that
survives the revert and is delivered afterwards. This is the shorter CE2 and CE3 ordering that
TLC found. The original Stage 2 ordering, with delivery *before* the reorganisation of A, needs
independent nodes and is executed only in the harness (`ce2_reorg`, `ce3_reorg`).

**D6 — T1 in the stateful fuzzer.** The fuzz handler holds the committee keys. It signs
`finalised = true` only for events present in current state, and `finalised = false` for
arbitrary descriptors, which stand for debits or extinctions removed by a reorganisation. The
adversary can therefore replay, delay and reorder any genuine attestation and present tentative
evidence for any fact, but cannot forge finality. The fuzzer does not model reorganisations of
already-applied state.

**D20. Settlement is keyed by the request identifier, not the request (fixed).** This was found in Stage 5.
The model's Set contains request tuples r. Originally `AuthoritativeRegistry.settled` was keyed by rid =
(chain, nonce). After a reorganisation removes an extinction, the token's extinction nonce rolls
back, so a later, different request can reuse the rid. If the removed request had already been
settled, which is possible only without G4, the registry rejected the new request (`AlreadySettled`),
and that request could never be settled. This liveness defect did not occur under G, because G4 settles
only finalised requests, which are never reverted, and occurred in 16 of the 80 Stage 5 E5 runs without G4
(8 each in B and G∖G4) and in 2 E10 runs (one each). `AuthoritativeRegistry.settled` is now keyed by
`r.hash()` (full request tuple hash, matching model `Set` semantics), with regression coverage in
`AuthoritativeRegistry.t.sol`.

## Refinements

**D7 — Stronger identifiers and evidence binding.** id = keccak256(srcChain, nonce). The
attestation binds the kind of fact, the emitting contract and the hash of the *full* descriptor
(src, nonce, dst, from, to, amount, deadline), and its EIP-712 domain binds the consuming
verifier and chain. A Debit attestation cannot be presented as an Abort, replayed to another
chain or another bridge, or reused for a descriptor with altered fields
(`test_creditRejectsTamperedDescriptor`, `test_domainSeparation`).

**D8 — Eligibility is implemented and modeled.** Stage 2 includes elig_c in a2, a3 and a8;
the original Stage 3 TLA+ specification omitted it. In the contracts, a credit to an ineligible
recipient reverts and the transfer can only be aborted after its deadline and then refunded
(`test_fullLifecycle`). The generalized TLA+ model (`formal/tla/RWACrossChainMulti.tla`) now
explicitly models `elig[c]`, `SetEligible`, and the abort-and-refund recovery path (`Lv1d_Multi`).

**D9 — Amounts.** Amounts are `uint256` with decimals = 0, against the original TLC bound {1}.
Arithmetic is checked by Solidity 0.8. Partial transfers, partial freezes and frozen fractions
are exercised by the fuzzer and are now modeled in `formal/tla/RWACrossChainMulti.tla` with
`Amounts = {1, 2}` (`MultiChain_*_3chains_Amounts12.cfg`).

**D10 — Signed entitlement.** `entitlement()` returns `int256`, so a baseline run in which
settlements exceed authorisations is recorded rather than reverting. E ∈ ℕ holds in every
G-reachable state.

**D11 — Debit without a per-descriptor uniqueness check.** Without G7 the model admits two Debit
events with identical descriptors. The bridge therefore counts debits per descriptor
(`debitCount`) instead of rejecting a repeat, so that the ablation G∖G7 is faithful
(`test_Prop4_noLoss_violatesWithoutG7`).

## Deviations

**D12 — Forced transfer and recovery check recipient eligibility (ERC-3643 alignment).** Originally omitted to mirror Stage 2 actions a5 and a6 directly, `forcedTransfer` and `recoverWallet` now check `eligible[to]` / `eligible[replacement]` like ERC-3643 `forcedTransfer` and `recoveryAddress`. This tightens administrative transfers without weakening any safety invariant (when G5 is disabled for ablations, the test harness marks the bridge account eligible so G∖G5 ablations remain executable).

**D13 — Ext on chain B is disabled in lock-and-mint.** This is the restriction under which
Lemma 3 (J) was proved. The model's burn-and-mint configuration allows extinction on both
chains, and so does the code.

**D14 — The bridge contract is the bridge account.** β_c is the bridge contract's address. Value
moves into or out of β_c only through `bridgeDebit`, `bridgeCredit` and `bridgeRefund`
(BRIDGE_ROLE). G5 governs user and agent moves, as in the model. A token administrator holding
DEFAULT_ADMIN_ROLE could grant BRIDGE_ROLE to another address; this is covered by T5 (issuer key
integrity) and is not tested.

## Omissions

**D15 — Registry settlement is a single call.** Custodian payment (L4) is not modelled.
`SETTLER_ROLE` records settlement as if payment had occurred.

**D16 — Simplified ERC-3643 surface.** The prototype has no ONCHAINID identity claims, no
compliance modules, no pause, no batch operations, no separate agent roles per function, and no
upgradeability or timelocks (`setFreezeIncoming` and automatic freezing of arriving credits for
fully-frozen recipients provide a post-credit freeze hook on `bridgeCredit` to bound the in-flight
freeze window). `BondToken` is not the T-REX reference implementation, and conformance to ERC-3643
is not claimed.

**D17 — Monitors are off-chain.** Out, U, InF and Pend span three domains and are computed by test
code and by `harness/system.py`. No contract enforces I1 directly: the guards are the
enforcement mechanism, as in the model.

**D18 — Out of scope in the Solidity prototype:** fees, multi-chain deployment (>2 chains) and
multi-chain native issuance (now modeled formally in `formal/tla/RWACrossChainMulti.tla` with guard
`G8`), partial redemption payments, multi-issue portfolios, FreezeOrder and liveness property Lv4,
and relayer incentives.

**D19 — Liveness.** Lv1 and Lv1d were checked by TLC on the model; no liveness property is tested
on the contracts. The harness shows individual transfers completing (`happy_*`) and the abort
and refund path completing (`test_fullLifecycle`), which is evidence of reachability, not of
eventual completion under fairness.
