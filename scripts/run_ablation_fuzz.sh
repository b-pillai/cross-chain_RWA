#!/usr/bin/env bash
# Runs the stateful invariant suite against the guarded model G, each single-guard ablation
# G\g and the baseline B, in both bridge modes. For G every invariant must pass; for the
# ablations, failures are the expected outcome and show that the invariants are not vacuous.
# Output: results/ablation_fuzz.tsv (one row per mode x configuration x invariant).
set -uo pipefail
cd "$(dirname "$0")/.."
LOGDIR=results/logs/ablation_fuzz
mkdir -p "$LOGDIR"
declare -A CFG=(
  [G]=127 [G-minus-G1]=126 [G-minus-G2]=125 [G-minus-G3]=123 [G-minus-G4]=119
  [G-minus-G5]=111 [G-minus-G6]=95 [G-minus-G7]=63 [B]=71
)
ORDER="G G-minus-G1 G-minus-G2 G-minus-G3 G-minus-G4 G-minus-G5 G-minus-G6 G-minus-G7 B"
for mode in Burn Lock; do
  for name in $ORDER; do
    g=${CFG[$name]}
    log="$LOGDIR/${mode}_${name}.log"
    FUZZ_GUARDS=$g forge test --match-contract "ClaimIntegrity${mode}Invariant" > "$log" 2>&1
    echo "$mode $name ($g): done"
  done
done
python3 scripts/parse_ablation_logs.py
