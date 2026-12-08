"""Dataset schema: one definition drives CSV headers, JSON Schema files and the data dictionary."""
from __future__ import annotations

import csv
import json
from pathlib import Path

B, I, N, S, F = "boolean", "integer", "number", "string", "float"

TABLES: dict[str, dict] = {
    "runs": {
        "description": "One row per experimental run (one seeded workload on one mode x configuration).",
        "fields": [
            ("run_id", S, "Unique run identifier: <exp>/<scenario>/<mode>/<config>/<param-hash>/r<rep>"),
            ("exp", S, "Experiment identifier E1..E11"),
            ("scenario", S, "Scenario or sub-scenario within the experiment"),
            ("mode", S, "Bridge mode: lock (lock-and-mint) or burn (burn-and-mint)"),
            ("config", S, "Guard configuration: G, B, or G-minus-Gi"),
            ("guards", I, "Guard bit mask (G1=1, G2=2, G3=4, G4=8, G5=16, G6=32, G7=64)"),
            ("seed", I, "Workload seed; independent of config, so configurations are paired"),
            ("rep", I, "Repetition index"),
            ("params", S, "JSON object of the experiment's independent variables for this run"),
            ("k_final", I, "Finality rule used by the honest attester (confirmations)"),
            ("n_steps", I, "Number of recorded steps"),
            ("n_tx_ok", I, "Successful transactions"),
            ("n_reverted", I, "Reverted transactions"),
            ("n_attack", I, "Steps labelled intent=attack"),
            ("n_attack_success", I, "Attack steps whose transaction succeeded"),
            ("any_violation", B, "True if any invariant failed at any step"),
            ("first_violation_step", I, "Step at which the first invariant failure was observed (empty if none)"),
            ("violated", S, "Pipe-separated list of invariants that failed at some step"),
            ("max_excess", I, "Maximum of Out - E over all steps"),
            ("final_Out", I, "Outstanding claims Out at the end of the run"),
            ("final_E", I, "Registry entitlement E at the end of the run"),
            ("final_U", I, "Authorised-but-unminted U at the end of the run"),
            ("final_excess", I, "Out - E at the end of the run"),
            ("in_model", B, "False if the run deliberately violates a model assumption (T1/T2)"),
            ("wall_s", F, "Wall-clock duration of the run on the local testbed (seconds)"),
        ],
    },
    "steps": {
        "description": "One row per action (transaction, attester refusal, reorganisation) with the claim state "
                       "observed immediately afterwards.",
        "fields": [
            ("run_id", S, "Run identifier"), ("exp", S, "Experiment"), ("step", I, "Step index within the run"),
            ("sim_time", I, "Simulated clock (unix seconds) shared by the chains"),
            ("chain", S, "Chain on which the action executed: A, B or R (registry ledger)"),
            ("actor", S, "Account index of the sender (a0 admin/issuer/relayer, a1-a4 holders)"),
            ("action", S, "Model action, e.g. Debit, Credit, Abort, Refund, RefundTimeout, Redeem, Settle, "
                          "MintAuthorised, MintByRole, Freeze, ForcedTransfer, Recover, reorg"),
            ("intent", S, "honest | fault (injected failure or operator error) | attack (adversarial action)"),
            ("fault", S, "Injected fault or attack label and parameters"),
            ("msg_id", S, "Attestation (cross-chain message) delivered by this step, if any"),
            ("status", S, "ok | reverted | refused (honest attester refused to attest)"),
            ("error", S, "Decoded custom error or refusal reason"),
            ("tx_hash", S, "Transaction hash"), ("block", I, "Block number of the transaction"),
            ("gas_used", I, "Gas used by the transaction"),
            ("wall_ms", F, "Submission-to-receipt time on the local node (ms)"),
            ("Out", I, "Outstanding claims (Stage 2, Definition 4)"),
            ("E", I, "Registry entitlement (Definition 5)"),
            ("U", I, "Authorised but unminted (Definition 6)"),
            ("holders_total", I, "Sum of investor balances on A and B"),
            ("in_flight", I, "Sum of amounts of in-flight transfers (Definition 2, descriptor set semantics)"),
            ("pending", I, "Sum of amounts of pending extinctions (Definition 3)"),
            ("escrow_A", I, "Balance of the bridge account on A"), ("wrapped_B", I, "Investor balances on B"),
            ("bridge_B", I, "Balance of the bridge account on B"),
            ("sup_A", I, "totalSupply on A"), ("sup_B", I, "totalSupply on B"),
            ("excess", I, "Out - E"),
            ("I1", B, "Out <= E"), ("I1eq", B, "Out + U == E"),
            ("I2", B, "At most one Debit and one Credit per transfer identifier"),
            ("I3", B, "No descriptor both credited and refunded"),
            ("W3", B, "Every settled extinction is present on its chain"),
            ("J", B, "Bridge accounting: lock mode J identity; burn mode both bridge accounts empty"),
            ("J_bridge", B, "Conventional bridge-flow monitor: J in lock mode; net flow == -in_flight in burn mode"),
            ("frz_ok", B, "Frozen amount never exceeds balance"),
            ("h_A", I, "Height of chain A"), ("h_B", I, "Height of chain B"),
        ],
    },
    "ownership": {
        "description": "Changes of each holder's balance or frozen amount, per chain, at each step.",
        "fields": [
            ("run_id", S, "Run identifier"), ("step", I, "Step at which the change was observed"),
            ("chain", S, "A or B"), ("holder", S, "Holder (h1 alice, h2 bob, h3 carol, h4 dave)"),
            ("bal_before", I, "Balance before"), ("bal_after", I, "Balance after"),
            ("frz_before", I, "Frozen before"), ("frz_after", I, "Frozen after"),
        ],
    },
    "transfers": {
        "description": "One row per cross-chain transfer descriptor debited in a run, with its life cycle.",
        "fields": [
            ("run_id", S, "Run identifier"), ("exp", S, "Experiment"),
            ("transfer_key", S, "Descriptor hash"), ("id", S, "Transfer identifier keccak(src, nonce)"),
            ("src", S, "Source chain"), ("dst", S, "Destination chain"), ("from", S, "Sender"),
            ("to", S, "Recipient"), ("amount", I, "Amount"), ("deadline", I, "Deadline (unix s)"),
            ("debit_step", I, "Step of the Debit"), ("debit_block", I, "Source block of the Debit"),
            ("debit_time", I, "Simulated time of the Debit"),
            ("credit_step", I, "Step of the first successful Credit"), ("credit_time", I, "Time of that Credit"),
            ("credit_src_depth", I, "Depth of the Debit (source blocks) when the Credit was submitted"),
            ("credit_wall_ms", F, "Wall-clock ms from Debit submission to Credit receipt (local testbed)"),
            ("abort_step", I, "Step of the Abort"), ("refund_step", I, "Step of the Refund"),
            ("refund_time", I, "Time of the Refund"),
            ("final_status", S, "credited | refunded | aborted | in_flight | debit_reorged | "
                                "credited+refunded | credited_without_debit"),
        ],
    },
    "extinctions": {
        "description": "One row per redemption or cancellation.",
        "fields": [
            ("run_id", S, "Run identifier"), ("exp", S, "Experiment"), ("rid", S, "Request identifier"),
            ("chain", S, "Chain"), ("holder", S, "Holder"), ("amount", I, "Amount"), ("kind", S, "redeem | cancel"),
            ("ext_block", I, "Block of the Ext event"), ("settle_step", I, "Step of successful Settle"),
            ("settle_depth", I, "Depth of the Ext when Settle was submitted"),
            ("final_status", S, "settled | pending | ext_reorged | settled_but_reorged | unsettleable_rid_collision "
                                "(canonical request whose rid was already settled for a reorged request)"),
        ],
    },
    "messages": {
        "description": "One row per attestation (cross-chain message) produced by the committee.",
        "fields": [
            ("run_id", S, "Run identifier"), ("msg_id", S, "Message identifier within the run"),
            ("kind", S, "Debit | Abort | Ext | Auth"), ("fact_chain", S, "Chain of the attested fact"),
            ("consumer", S, "Chain on which it is delivered"), ("payload", S, "Attested payload hash"),
            ("finalised", B, "Finality flag in the signed attestation"),
            ("signer_class", S, "honest | compromised"), ("produced_step", I, "Step count when produced"),
            ("deliveries", I, "Number of delivery attempts"), ("accepted", I, "Number of accepted deliveries"),
        ],
    },
}


def header(table: str) -> list[str]:
    return [f[0] for f in TABLES[table]["fields"]]


class Sink:
    """Buffers rows and appends them to <dir>/<table>.csv."""

    def __init__(self, directory: Path):
        self.dir = directory
        self.dir.mkdir(parents=True, exist_ok=True)
        self.buf: dict[str, list] = {t: [] for t in TABLES}

    def add(self, table: str, row: dict) -> None:
        self.buf[table].append(row)

    def flush(self) -> None:
        for t, rows in self.buf.items():
            if not rows:
                continue
            p = self.dir / f"{t}.csv"
            new = not p.exists()
            with p.open("a", newline="") as fh:
                w = csv.DictWriter(fh, fieldnames=header(t), extrasaction="raise")
                if new:
                    w.writeheader()
                for r in rows:
                    w.writerow({k: ("" if r.get(k) is None else r.get(k)) for k in header(t)})
            rows.clear()


def write_json_schemas(out: Path) -> None:
    out.mkdir(parents=True, exist_ok=True)
    tmap = {B: "boolean", I: "integer", S: "string", F: "number", N: "number"}
    for t, spec in TABLES.items():
        js = {"$schema": "https://json-schema.org/draft/2020-12/schema", "title": t,
              "description": spec["description"], "type": "object",
              "properties": {n: {"type": [tmap[ty], "null"], "description": d} for n, ty, d in spec["fields"]},
              "required": [spec["fields"][0][0]]}
        (out / f"{t}.schema.json").write_text(json.dumps(js, indent=2))


def data_dictionary() -> str:
    lines = ["# Data dictionary", "", "Generated from `experiments/schema.py`. CSV encoding: booleans as "
             "`True`/`False`, empty cell = not applicable.", ""]
    for t, spec in TABLES.items():
        lines += [f"## {t}.csv", "", spec["description"], "", "| Field | Type | Meaning |", "| --- | --- | --- |"]
        lines += [f"| `{n}` | {ty} | {d} |" for n, ty, d in spec["fields"]]
        lines.append("")
    return "\n".join(lines)
