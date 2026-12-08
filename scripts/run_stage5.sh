#!/usr/bin/env bash
# Stage 5: run the full experimental campaign, then the analysis.
# Takes about 60-80 minutes on 2 cores. Requires `forge build` (ClaimLens included) and the
# Python requirements (harness/requirements.txt and harness/requirements-analysis.txt).
#   ./scripts/run_stage5.sh            full campaign
#   ./scripts/run_stage5.sh --smoke    one repetition, first grid point of each experiment (~6 min)
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.foundry/bin:$PATH"
forge build > /dev/null
pkill -f "anvil --port 854" 2>/dev/null || true
rm -rf dataset results/stage5
python3 -m experiments.run "$@" 2>&1 | tee results_stage5_campaign.log
python3 -m experiments.export_schema
python3 -m experiments.analyse
mkdir -p results/stage5 && mv results_stage5_campaign.log results/stage5/campaign.log
