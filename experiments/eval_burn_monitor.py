"""Offline evaluation of the burn-and-mint bridge-balance monitor J_burn on the recorded
Stage 5 dataset (dataset/raw/E1..E10), quantifying RQ1's detection gap in both modes.

Reconstructs canonical per-step bridge debits, credits, and refunds (including reorgs)
from runs.csv, steps.csv, transfers.csv, and messages.csv, evaluates `burn_bridge_monitor`
at every step, and writes results/stage5/tables/T14b_RQ1_undetected_by_J_bridge.{csv,md}.
"""
from __future__ import annotations

import csv
import math
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from harness.monitor import burn_bridge_monitor  # noqa: E402

RAW = ROOT / "dataset" / "raw"
OUT_TAB = ROOT / "results" / "stage5" / "tables"


def wilson(k: int, n: int, z: float = 1.959963984540054) -> tuple[float, float, float]:
    if n == 0:
        return 0.0, 0.0, 0.0
    p = k / n
    den = 1.0 + z * z / n
    ctr = (p + z * z / (2 * n)) / den
    rad = z * math.sqrt((p * (1 - p) + z * z / (4 * n)) / n) / den
    return 100 * p, 100 * max(0.0, ctr - rad), 100 * min(1.0, ctr + rad)


def fmt_ci(k: int, n: int) -> str:
    p, lo, hi = wilson(k, n)
    return f"{p:.1f} [{lo:.1f}, {hi:.1f}]"


def evaluate_dataset() -> dict[str, dict]:
    results: dict[str, dict[str, int]] = {"burn": {}, "lock": {}}
    by_exp: dict[tuple[str, str], list[int]] = {}

    for exp_dir in sorted(RAW.glob("E*")):
        exp = exp_dir.name
        runs_p = exp_dir / "runs.csv"
        steps_p = exp_dir / "steps.csv"
        tr_p = exp_dir / "transfers.csv"
        msg_p = exp_dir / "messages.csv"
        if not (runs_p.exists() and steps_p.exists()):
            continue

        # Load run metadata
        runs_meta: dict[str, dict] = {}
        with runs_p.open(newline="") as f:
            for r in csv.DictReader(f):
                runs_meta[r["run_id"]] = r

        # Map (run_id, transfer_key) -> amount, and (run_id, debit_step) / (run_id, refund_step) -> amount
        t_amt_by_key: dict[tuple[str, str], int] = {}
        debit_amt_by_step: dict[tuple[str, int], int] = {}
        refund_amt_by_step: dict[tuple[str, int], int] = {}
        if tr_p.exists():
            with tr_p.open(newline="") as f:
                for tr in csv.DictReader(f):
                    rid = tr["run_id"]
                    amt = int(tr["amount"])
                    t_amt_by_key[(rid, tr["transfer_key"])] = amt
                    if tr["debit_step"]:
                        debit_amt_by_step[(rid, int(tr["debit_step"]))] = amt
                    if tr["refund_step"]:
                        refund_amt_by_step[(rid, int(tr["refund_step"]))] = amt

        # Map (run_id, msg_id) -> payload (transfer_key)
        msg_payload: dict[tuple[str, str], str] = {}
        if msg_p.exists():
            with msg_p.open(newline="") as f:
                for m in csv.DictReader(f):
                    msg_payload[(m["run_id"], m["msg_id"])] = m["payload"]

        # Track lock-mode from runs.csv directly (already evaluated J at every step)
        for rid, rm in runs_meta.items():
            if rm["in_model"] != "True":
                continue
            viols = rm["violated"].split("|") if rm["violated"] else []
            if "I1" not in viols:
                continue
            if rm["mode"] == "lock":
                key = ("lock", exp)
                by_exp.setdefault(key, [0, 0])
                by_exp[key][0] += 1
                if "J" not in viols:
                    by_exp[key][1] += 1

        # Track per-run event stacks for burn-mode steps: (block, kind, amount)
        stacks: dict[tuple[str, str], list[tuple[int, str, int]]] = {}
        prev_sup: dict[str, dict[str, int]] = {}
        jb_violated_runs: set[str] = set()
        with steps_p.open(newline="") as f:
            for st in csv.DictReader(f):
                rid = st["run_id"]
                rm = runs_meta[rid]
                if rid not in prev_sup:
                    prev_sup[rid] = {"A": 3200, "B": 800}
                sup_now = {"A": int(st["sup_A"]), "B": int(st["sup_B"])}
                if rm["mode"] != "burn" or rm["in_model"] != "True":
                    prev_sup[rid] = sup_now
                    continue
                ch = st["chain"]
                act = st["action"]
                status = st["status"]

                if status == "ok":
                    if act in ("Debit", "DebitWithNonce"):
                        blk = int(st["block"])
                        amt = prev_sup[rid][ch] - sup_now[ch]
                        stacks.setdefault((rid, ch), []).append((blk, "D", amt))
                    elif act == "Credit":
                        blk = int(st["block"])
                        amt = sup_now[ch] - prev_sup[rid][ch]
                        stacks.setdefault((rid, ch), []).append((blk, "C", amt))
                    elif act in ("Refund", "RefundTimeout"):
                        blk = int(st["block"])
                        amt = sup_now[ch] - prev_sup[rid][ch]
                        stacks.setdefault((rid, ch), []).append((blk, "Rf", amt))
                    elif act == "reorg":
                        d = int(st["fault"].split("=")[1])
                        new_h = int(st[f"h_{ch}"])
                        cutoff = new_h - d
                        stk = stacks.get((rid, ch), [])
                        stacks[(rid, ch)] = [item for item in stk if item[0] <= cutoff]
                prev_sup[rid] = sup_now

                all_ev = stacks.get((rid, "A"), []) + stacks.get((rid, "B"), [])
                b_deb = sum(amt for _, k, amt in all_ev if k == "D")
                b_cred = sum(amt for _, k, amt in all_ev if k == "C")
                b_ref = sum(amt for _, k, amt in all_ev if k == "Rf")
                ok_jb = burn_bridge_monitor(
                    bridge_debits=b_deb,
                    bridge_credits=b_cred,
                    bridge_refunds=b_ref,
                    in_flight=int(st["in_flight"]),
                    escrow_a=int(st["escrow_A"]),
                    bridge_b=int(st["bridge_B"]),
                )
                if not ok_jb:
                    jb_violated_runs.add(rid)

        for rid, rm in runs_meta.items():
            if rm["mode"] != "burn" or rm["in_model"] != "True":
                continue
            viols = rm["violated"].split("|") if rm["violated"] else []
            if "I1" not in viols:
                continue
            key = ("burn", exp)
            by_exp.setdefault(key, [0, 0])
            by_exp[key][0] += 1
            if rid not in jb_violated_runs:
                by_exp[key][1] += 1

    rows = []
    for mode in ("lock", "burn"):
        tot_i1, tot_sil = 0, 0
        for (m, exp), (n_i1, n_sil) in sorted(by_exp.items()):
            if m != mode:
                continue
            tot_i1 += n_i1
            tot_sil += n_sil
            rows.append({
                "mode": mode,
                "exp": exp,
                "I1_violating_runs": n_i1,
                "bridge_monitor_silent": n_sil,
                "share_undetected_pct_[95%CI]": fmt_ci(n_sil, n_i1),
            })
        rows.append({
            "mode": mode,
            "exp": "ALL",
            "I1_violating_runs": tot_i1,
            "bridge_monitor_silent": tot_sil,
            "share_undetected_pct_[95%CI]": fmt_ci(tot_sil, tot_i1),
        })
        results[mode] = {"I1_violating_runs": tot_i1, "bridge_monitor_silent": tot_sil,
                         "share_undetected_pct_95CI": fmt_ci(tot_sil, tot_i1)}

    OUT_TAB.mkdir(parents=True, exist_ok=True)
    csv_p = OUT_TAB / "T14b_RQ1_undetected_by_J_bridge.csv"
    with csv_p.open("w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=["mode", "exp", "I1_violating_runs", "bridge_monitor_silent",
                                          "share_undetected_pct_[95%CI]"])
        w.writeheader()
        w.writerows(rows)

    md_p = OUT_TAB / "T14b_RQ1_undetected_by_J_bridge.md"
    lines = [
        "<!-- Both modes, in-model runs violating I1 undetected by the bridge-balance monitor (J / J_burn) -->",
        "| mode | exp | I1_violating_runs | bridge_monitor_silent | share_undetected_pct_[95%CI] |",
        "|:-----|:----|------------------:|----------------------:|:-----------------------------|",
    ]
    for r in rows:
        lines.append(
            f"| {r['mode']} | {r['exp']} | {r['I1_violating_runs']} | {r['bridge_monitor_silent']} | "
            f"{r['share_undetected_pct_[95%CI]']} |"
        )
    md_p.write_text("\n".join(lines) + "\n")
    return results


if __name__ == "__main__":
    res = evaluate_dataset()
    for mode, d in res.items():
        print(mode, d)
