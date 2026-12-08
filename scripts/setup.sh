#!/usr/bin/env bash
# Installs the pinned Solidity dependencies and the Python harness requirements.
# Requires: Foundry (forge/anvil/cast), git, Python >= 3.10.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.foundry/bin:$PATH"
command -v forge >/dev/null || { echo "Foundry not found: see README, section Installation"; exit 1; }
[ -d .git ] || git init -q
if [ ! -f lib/forge-std/src/Test.sol ]; then
  rm -rf lib/forge-std; forge install foundry-rs/forge-std@v1.11.0
fi
if [ ! -f lib/openzeppelin-contracts/contracts/token/ERC20/ERC20.sol ]; then
  rm -rf lib/openzeppelin-contracts; forge install OpenZeppelin/openzeppelin-contracts@v5.1.0
fi
python3 -m pip install -r harness/requirements.txt ${PIP_FLAGS:-}
forge build
