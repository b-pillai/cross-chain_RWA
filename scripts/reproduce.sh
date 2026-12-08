#!/usr/bin/env bash
# Regenerates every result in results/ from source. Takes about 5-10 minutes on 2 cores.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.foundry/bin:$PATH"
mkdir -p results/logs
{ forge --version; anvil --version | head -1; python3 --version; } > results/logs/toolchain.txt 2>&1
forge clean
forge build 2>&1 | tee results/logs/forge_build.log | tail -1
rm -f results/invariant_coverage_*.csv
RECORD_COVERAGE=true forge test 2>&1 | tee results/logs/forge_test.log | grep -E "^Ran|Suite result"
python3 scripts/summarise_invariant_coverage.py results/invariant_coverage_burn.csv \
  results/invariant_coverage_lock.csv | tee results/invariant_coverage_summary.txt
forge test --gas-report --no-match-path 'test/invariant/*' > results/logs/forge_gas_report.log 2>&1
./scripts/run_ablation_fuzz.sh | tee results/ablation_fuzz_console.txt
forge coverage --report summary --no-match-coverage "(test|script)/" --ir-minimum \
  > results/logs/forge_coverage.log 2>&1 || echo "forge coverage failed (see log)"
pkill -f "anvil --port 854" 2>/dev/null || true
rm -rf results/harness
python3 -m harness.scenarios | tee results/harness_console.txt
