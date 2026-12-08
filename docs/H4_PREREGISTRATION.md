# Pre-Registered RQ4 / H4 Gas Overhead Thresholds

Recorded prior to running the updated Stage 5 campaign (`experiments/catalogue.py`, `H4_GAS_THRESHOLDS`).
Hypothesis **H4** predicts that per-operation gas overhead of guarded configuration **G** relative to baseline **B**
stays within the thresholds below across both burn-and-mint and lock-and-mint modes in **E1**.

| Operation | Guards exercised | Max relative overhead (%) | Max absolute extra gas | Evaluation rule |
| --- | --- | --- | --- | --- |
| `Debit` | G7 (same in G and B) | ≤ 5.0% | ≤ 5,000 | `overhead_pct <= 5.0 and extra_gas <= 5000` |
| `Credit` | G1, G2 (same in G and B) | ≤ 5.0% | ≤ 5,000 | `overhead_pct <= 5.0 and extra_gas <= 5000` |
| `Xfer` | G5 (packed `_holderState` bitmask) | ≤ 10.0% | ≤ 3,000 | `overhead_pct <= 10.0 and extra_gas <= 3000` |
| `Settle` | G4 (finality flag check) | ≤ 1.0% | ≤ 1,000 | `overhead_pct <= 1.0 and extra_gas <= 1000` |
| `IssuanceBatchPerHolder` | G6 (`mintAuthorisedBatch`, n = 4) vs `MintByRole` | ≤ 35.0% | ≤ 15,000 | `overhead_pct <= 35.0 and extra_gas <= 15000` |
| `IssuanceMerkleProof` | G6 (`mintAuthorisedWithProof`) vs `MintByRole` | ≤ 25.0% | ≤ 10,000 | `overhead_pct <= 25.0 and extra_gas <= 10000` |

## Optimizations Applied for H4
1. **G6 Merkle-root authorization batches** (`AuthoritativeRegistry.issueAuthMerkleBatch`, `BondToken.registerAuthRoot`, `BondToken.mintAuthorisedWithProof`): amortizes one `AttestationVerifier` threshold check across an entire batch while preserving single-use `usedAuth[alpha]` per holder mint.
2. **G6 same-tx batch mint** (`AuthoritativeRegistry.issueAuthBatch`, `BondToken.mintAuthorisedBatch`): amortizes one attestation across multiple synchronous mints.
3. **G5 packed `_holderState`** (`BondToken._holderState`): packs `eligible`, `isBridge`, `freezeIncoming`, and `frozen` (`uint248`) into a single `uint256` slot per account so `_checkXfer` validates both `G5` endpoints and `eligible`/`frozen` without an extra `bridgeAccount` `SLOAD`.
