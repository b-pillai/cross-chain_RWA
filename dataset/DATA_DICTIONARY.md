# Data dictionary

Generated from `experiments/schema.py`. CSV encoding: booleans as `True`/`False`, empty cell = not applicable.

## runs.csv

One row per experimental run (one seeded workload on one mode x configuration).

| Field | Type | Meaning |
| --- | --- | --- |
| `run_id` | string | Unique run identifier: <exp>/<scenario>/<mode>/<config>/<param-hash>/r<rep> |
| `exp` | string | Experiment identifier E1..E11 |
| `scenario` | string | Scenario or sub-scenario within the experiment |
| `mode` | string | Bridge mode: lock (lock-and-mint) or burn (burn-and-mint) |
| `config` | string | Guard configuration: G, B, or G-minus-Gi |
| `guards` | integer | Guard bit mask (G1=1, G2=2, G3=4, G4=8, G5=16, G6=32, G7=64) |
| `seed` | integer | Workload seed; independent of config, so configurations are paired |
| `rep` | integer | Repetition index |
| `params` | string | JSON object of the experiment's independent variables for this run |
| `k_final` | integer | Finality rule used by the honest attester (confirmations) |
| `n_steps` | integer | Number of recorded steps |
| `n_tx_ok` | integer | Successful transactions |
| `n_reverted` | integer | Reverted transactions |
| `n_attack` | integer | Steps labelled intent=attack |
| `n_attack_success` | integer | Attack steps whose transaction succeeded |
| `any_violation` | boolean | True if any invariant failed at any step |
| `first_violation_step` | integer | Step at which the first invariant failure was observed (empty if none) |
| `violated` | string | Pipe-separated list of invariants that failed at some step |
| `max_excess` | integer | Maximum of Out - E over all steps |
| `final_Out` | integer | Outstanding claims Out at the end of the run |
| `final_E` | integer | Registry entitlement E at the end of the run |
| `final_U` | integer | Authorised-but-unminted U at the end of the run |
| `final_excess` | integer | Out - E at the end of the run |
| `in_model` | boolean | False if the run deliberately violates a model assumption (T1/T2) |
| `wall_s` | float | Wall-clock duration of the run on the local testbed (seconds) |

## steps.csv

One row per action (transaction, attester refusal, reorganisation) with the claim state observed immediately afterwards.

| Field | Type | Meaning |
| --- | --- | --- |
| `run_id` | string | Run identifier |
| `exp` | string | Experiment |
| `step` | integer | Step index within the run |
| `sim_time` | integer | Simulated clock (unix seconds) shared by the chains |
| `chain` | string | Chain on which the action executed: A, B or R (registry ledger) |
| `actor` | string | Account index of the sender (a0 admin/issuer/relayer, a1-a4 holders) |
| `action` | string | Model action, e.g. Debit, Credit, Abort, Refund, RefundTimeout, Redeem, Settle, MintAuthorised, MintByRole, Freeze, ForcedTransfer, Recover, reorg |
| `intent` | string | honest | fault (injected failure or operator error) | attack (adversarial action) |
| `fault` | string | Injected fault or attack label and parameters |
| `msg_id` | string | Attestation (cross-chain message) delivered by this step, if any |
| `status` | string | ok | reverted | refused (honest attester refused to attest) |
| `error` | string | Decoded custom error or refusal reason |
| `tx_hash` | string | Transaction hash |
| `block` | integer | Block number of the transaction |
| `gas_used` | integer | Gas used by the transaction |
| `wall_ms` | float | Submission-to-receipt time on the local node (ms) |
| `Out` | integer | Outstanding claims (Stage 2, Definition 4) |
| `E` | integer | Registry entitlement (Definition 5) |
| `U` | integer | Authorised but unminted (Definition 6) |
| `holders_total` | integer | Sum of investor balances on A and B |
| `in_flight` | integer | Sum of amounts of in-flight transfers (Definition 2, descriptor set semantics) |
| `pending` | integer | Sum of amounts of pending extinctions (Definition 3) |
| `escrow_A` | integer | Balance of the bridge account on A |
| `wrapped_B` | integer | Investor balances on B |
| `bridge_B` | integer | Balance of the bridge account on B |
| `sup_A` | integer | totalSupply on A |
| `sup_B` | integer | totalSupply on B |
| `excess` | integer | Out - E |
| `I1` | boolean | Out <= E |
| `I1eq` | boolean | Out + U == E |
| `I2` | boolean | At most one Debit and one Credit per transfer identifier |
| `I3` | boolean | No descriptor both credited and refunded |
| `W3` | boolean | Every settled extinction is present on its chain |
| `J` | boolean | Bridge accounting: lock mode J identity; burn mode both bridge accounts empty |
| `J_bridge` | boolean | Conventional bridge-flow monitor: J in lock mode; net flow == -in_flight in burn mode |
| `frz_ok` | boolean | Frozen amount never exceeds balance |
| `h_A` | integer | Height of chain A |
| `h_B` | integer | Height of chain B |

## ownership.csv

Changes of each holder's balance or frozen amount, per chain, at each step.

| Field | Type | Meaning |
| --- | --- | --- |
| `run_id` | string | Run identifier |
| `step` | integer | Step at which the change was observed |
| `chain` | string | A or B |
| `holder` | string | Holder (h1 alice, h2 bob, h3 carol, h4 dave) |
| `bal_before` | integer | Balance before |
| `bal_after` | integer | Balance after |
| `frz_before` | integer | Frozen before |
| `frz_after` | integer | Frozen after |

## transfers.csv

One row per cross-chain transfer descriptor debited in a run, with its life cycle.

| Field | Type | Meaning |
| --- | --- | --- |
| `run_id` | string | Run identifier |
| `exp` | string | Experiment |
| `transfer_key` | string | Descriptor hash |
| `id` | string | Transfer identifier keccak(src, nonce) |
| `src` | string | Source chain |
| `dst` | string | Destination chain |
| `from` | string | Sender |
| `to` | string | Recipient |
| `amount` | integer | Amount |
| `deadline` | integer | Deadline (unix s) |
| `debit_step` | integer | Step of the Debit |
| `debit_block` | integer | Source block of the Debit |
| `debit_time` | integer | Simulated time of the Debit |
| `credit_step` | integer | Step of the first successful Credit |
| `credit_time` | integer | Time of that Credit |
| `credit_src_depth` | integer | Depth of the Debit (source blocks) when the Credit was submitted |
| `credit_wall_ms` | float | Wall-clock ms from Debit submission to Credit receipt (local testbed) |
| `abort_step` | integer | Step of the Abort |
| `refund_step` | integer | Step of the Refund |
| `refund_time` | integer | Time of the Refund |
| `final_status` | string | credited | refunded | aborted | in_flight | debit_reorged | credited+refunded | credited_without_debit |

## extinctions.csv

One row per redemption or cancellation.

| Field | Type | Meaning |
| --- | --- | --- |
| `run_id` | string | Run identifier |
| `exp` | string | Experiment |
| `rid` | string | Request identifier |
| `chain` | string | Chain |
| `holder` | string | Holder |
| `amount` | integer | Amount |
| `kind` | string | redeem | cancel |
| `ext_block` | integer | Block of the Ext event |
| `settle_step` | integer | Step of successful Settle |
| `settle_depth` | integer | Depth of the Ext when Settle was submitted |
| `final_status` | string | settled | pending | ext_reorged | settled_but_reorged | unsettleable_rid_collision (canonical request whose rid was already settled for a reorged request) |

## messages.csv

One row per attestation (cross-chain message) produced by the committee.

| Field | Type | Meaning |
| --- | --- | --- |
| `run_id` | string | Run identifier |
| `msg_id` | string | Message identifier within the run |
| `kind` | string | Debit | Abort | Ext | Auth |
| `fact_chain` | string | Chain of the attested fact |
| `consumer` | string | Chain on which it is delivered |
| `payload` | string | Attested payload hash |
| `finalised` | boolean | Finality flag in the signed attestation |
| `signer_class` | string | honest | compromised |
| `produced_step` | integer | Step count when produced |
| `deliveries` | integer | Number of delivery attempts |
| `accepted` | integer | Number of accepted deliveries |
