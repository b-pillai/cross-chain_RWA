"""Compare two executions of the campaign (raw directories) field by field.

    python3 -m experiments.compare_executions <raw_dir_1> <raw_dir_2> [E1 E2 ...]

Volatile fields (wall-clock times, transaction hashes, simulated timestamps and values derived
from them) are excluded. Every other column is compared exactly; gas differences are summarised.
"""
import os
import sys

import pandas as pd

VOLATILE = {"runs": ["wall_s"], "steps": ["wall_ms", "tx_hash", "sim_time"],
            "transfers": ["credit_wall_ms", "debit_time", "credit_time", "refund_time", "deadline", "transfer_key", "id"],
            "ownership": [], "extinctions": [], "messages": ["payload"]}


def main(d1, d2, exps):
    for e in exps:
        res = []
        for t, drop in VOLATILE.items():
            pa, pb = f"{d1}/{e}/{t}.csv", f"{d2}/{e}/{t}.csv"
            if not (os.path.exists(pa) or os.path.exists(pb)):
                continue
            a, b = pd.read_csv(pa, low_memory=False), pd.read_csv(pb, low_memory=False)
            if a.shape != b.shape:
                res.append(f"{t}:SHAPE{a.shape}!={b.shape}")
                continue
            diff = [c for c in a.columns if c not in drop and
                    not a[c].fillna("").astype(str).equals(b[c].fillna("").astype(str))]
            res.append(f"{t}:{'identical' if not diff else 'differs' + str(diff)}")
            if t == "steps" and "gas_used" in diff:
                g = (a.gas_used - b.gas_used).dropna()
                nz = g[g != 0]
                rel = (nz.abs() / a.gas_used[nz.index]).max() * 100 if len(nz) else 0
                res.append(f"[gas: {len(nz)}/{len(g)} txs differ, max |diff| {int(nz.abs().max()) if len(nz) else 0}"
                           f" gas = {rel:.3f}% ; actions {sorted(a.action[nz.index].unique())}]")
        print(e, " ".join(res))


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2], sys.argv[3:] or sorted(os.listdir(sys.argv[1])))
