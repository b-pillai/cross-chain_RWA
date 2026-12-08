#!/usr/bin/env python3
"""Aggregate per-run success counts written by ClaimIntegrity afterInvariant().

Usage: python3 scripts/summarise_invariant_coverage.py results/invariant_coverage_burn.csv [...]
Prints, for each action, the total number of effective (non-reverting, non-no-op) calls and
the number of runs in which the action took effect at least once.
"""
import sys
from collections import defaultdict

for path in sys.argv[1:]:
    total = defaultdict(int)
    runs_with = defaultdict(int)
    runs = 0
    order = []
    with open(path) as fh:
        for line in fh:
            parts = line.strip().split(",")
            if len(parts) < 2:
                continue
            runs += 1
            for kv in parts[1:]:
                k, v = kv.split("=")
                if k not in order:
                    order.append(k)
                total[k] += int(v)
                runs_with[k] += int(v) > 0
    print(f"# {path}: {runs} run-records")
    print(f"{'action':<22}{'effective calls':>16}{'runs with >=1':>15}")
    for k in order:
        print(f"{k:<22}{total[k]:>16}{runs_with[k]:>15}")
    print()
