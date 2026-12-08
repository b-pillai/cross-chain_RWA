#!/usr/bin/env python3
"""Parse forge logs written by run_ablation_fuzz.sh into results/ablation_fuzz.tsv.

For each (mode, configuration, invariant) it records PASS/FAIL, the failure message, the run
in which the first violation was found, and the length of the shrunk call sequence.
"""
import glob, os, re, sys

GUARDS = {"G": 127, "G-minus-G1": 126, "G-minus-G2": 125, "G-minus-G3": 123, "G-minus-G4": 119,
          "G-minus-G5": 111, "G-minus-G6": 95, "G-minus-G7": 63, "B": 71}
ORDER = list(GUARDS)
INV = ["invariant_I1_claimConservation", "invariant_I1eq_noLoss", "invariant_I2_uniqueness",
       "invariant_I3_ownershipConsistency", "invariant_W3_settledCanonical",
       "invariant_bridgeAccounting", "invariant_frozenWithinBalance"]

def parse(path):
    text = open(path).read().split("Failing tests:")[0].splitlines()
    res, status, msg, seq = {}, None, "", 0
    for line in text:
        m = re.match(r"^\[(PASS|FAIL)(?::\s*(.*?))?\]\s*(invariant_\w+)?", line)
        if m:
            status, msg, seq = m.group(1), (m.group(2) or ""), 0
            if m.group(3):  # PASS lines carry the name on the same line
                runs = re.search(r"runs: (\d+)", line)
                res[m.group(3)] = (status, msg, runs.group(1) if runs else "", 0)
                status = None
            continue
        if status and re.match(r"^\s+sender=", line):
            seq += 1
        m2 = re.match(r"^\s*(invariant_\w+)\(\) \(runs: (\d+)", line)
        if m2 and status:
            res[m2.group(1)] = (status, msg, m2.group(2), seq)
            status = None
    return res

rows = ["mode\tconfig\tguards\tinvariant\tresult\tmessage\truns_executed\tshrunk_calls"]
for mode in ["Burn", "Lock"]:
    for cfg in ORDER:
        p = f"results/logs/ablation_fuzz/{mode}_{cfg}.log"
        if not os.path.exists(p):
            continue
        r = parse(p)
        for inv in INV:
            st, msg, runs, seq = r.get(inv, ("MISSING", "", "", 0))
            rows.append(f"{mode}\t{cfg}\t{GUARDS[cfg]}\t{inv}\t{st}\t{msg}\t{runs}\t{seq}")
open("results/ablation_fuzz.tsv", "w").write("\n".join(rows) + "\n")

# compact matrix
short = {i: i.split("_")[1] for i in INV}
print("mode  config        " + " ".join(f"{short[i]:>7}" for i in INV))
for mode in ["Burn", "Lock"]:
    for cfg in ORDER:
        cells = [l.split("\t") for l in rows[1:] if l.startswith(f"{mode}\t{cfg}\t")]
        if cells:
            print(f"{mode:<5} {cfg:<13} " + " ".join(f"{c[4]:>7}" for c in cells))
