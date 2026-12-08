"""Local multi-node environment: three independent anvil nodes and transaction helpers.

Chain A (home chain), chain B (secondary chain) and R (ledger hosting the registry stand-in)
are separate anvil processes, so a reorganisation on one node (evm_snapshot / evm_revert)
does not affect the others. This is how assumption T2 and action a14 Reorg_c are exercised.
"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import time
from dataclasses import dataclass, field
from pathlib import Path

from eth_account import Account
from eth_utils import keccak
from web3 import Web3
from web3.exceptions import ContractCustomError, ContractLogicError, Web3RPCError

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "out"

# anvil's default development mnemonic; keys are public test keys, never use them elsewhere.
MNEMONIC = "test test test test test test test test test test test junk"
Account.enable_unaudited_hdwallet_features()
KEYS = [Account.from_mnemonic(MNEMONIC, account_path=f"m/44'/60'/0'/0/{i}").key for i in range(10)]
ADDRS = [Account.from_key(k).address for k in KEYS]

# Role assignment of the ten development accounts
ADMIN = 0  # deployer, issuer agent, registry issuer/settler, honest relayer
HOLDERS = [1, 2, 3, 4]  # alice, bob, carol, dave
COMMITTEE = [5, 6, 7]  # verifier committee (T1); threshold 2
REGISTRAR = 8  # signs registry issuance authorisations
HOLDER_NAMES = {1: "alice", 2: "bob", 3: "carol", 4: "dave"}

CHAIN_TAG = {"R": 1000, "A": 1001, "B": 1002}
PORT = {"R": 8547, "A": 8545, "B": 8546}


def anvil_bin() -> str:
    p = shutil.which("anvil") or os.path.expanduser("~/.foundry/bin/anvil")
    if not os.path.exists(p) and os.path.exists(p + ".exe"):
        p = p + ".exe"
    if not os.path.exists(p):
        raise RuntimeError("anvil not found; install Foundry (see README)")
    return p


@dataclass
class Node:
    name: str
    port: int
    chain_id: int
    proc: subprocess.Popen | None = None
    w3: Web3 = field(init=False)

    def start(self) -> None:
        self.proc = subprocess.Popen(
            [anvil_bin(), "--port", str(self.port), "--chain-id", str(self.chain_id), "--silent",
             "--accounts", "10", "--mnemonic", MNEMONIC, "--hardfork", "cancun",
             # keep at most 64 historical states in memory and none on disk (snapshots are unaffected)
             "--prune-history", "64"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        self.w3 = Web3(Web3.HTTPProvider(f"http://127.0.0.1:{self.port}", request_kwargs={"timeout": 30}))
        for _ in range(100):
            try:
                if self.w3.is_connected():
                    return
            except Exception:
                pass
            time.sleep(0.1)
        raise RuntimeError(f"anvil {self.name} did not start on port {self.port}")

    def stop(self) -> None:
        if self.proc:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
            self.proc = None

    # --- chain control -------------------------------------------------------------------
    def mine(self, n: int = 1, block_interval_s: int = 0) -> None:
        if block_interval_s > 0:
            self.w3.provider.make_request("anvil_mine", [hex(n), hex(block_interval_s)])
        else:
            self.w3.provider.make_request("anvil_mine", [hex(n)])

    def snapshot(self) -> str:
        return self.w3.provider.make_request("evm_snapshot", [])["result"]

    def revert(self, snap: str) -> None:
        """Reorganisation: drop every block after the snapshot (the tentative suffix T_c)."""
        r = self.w3.provider.make_request("evm_revert", [snap])
        if not r.get("result"):
            raise RuntimeError(f"evm_revert failed on {self.name}: {r}")

    def increase_time(self, seconds: int) -> None:
        self.w3.provider.make_request("evm_increaseTime", [seconds])
        self.mine(1)

    @property
    def height(self) -> int:
        return self.w3.eth.block_number


class Nodes:
    def __init__(self) -> None:
        self.n = {k: Node(k, PORT[k], CHAIN_TAG[k]) for k in ("A", "B", "R")}

    def __enter__(self) -> "Nodes":
        for node in self.n.values():
            node.start()
        return self

    def __exit__(self, *exc) -> None:
        for node in self.n.values():
            node.stop()

    def __getitem__(self, k: str) -> Node:
        return self.n[k]


# --- contracts -------------------------------------------------------------------------------

def artifact(name: str) -> dict:
    p = OUT / f"{name}.sol" / f"{name}.json"
    if not p.exists():
        matches = list(OUT.glob(f"*/{name}.json"))
        if not matches:
            raise RuntimeError(f"missing artifact {p}; run `forge build` first")
        p = matches[0]
    return json.loads(p.read_text())


_ERRORS: dict[str, str] = {}


def _index_errors() -> None:
    for name in (
        "AttestationVerifier",
        "AuthoritativeRegistry",
        "BondToken",
        "CrossChainBridge",
        "TREXBondToken",
        "TREXBridgeIsolationCompliance",
        "CCIPBridgeAdapter",
        "LayerZeroBridgeAdapter",
    ):
        for item in artifact(name)["abi"]:
            if item["type"] == "error":
                sig = f"{item['name']}({','.join(i['type'] for i in item['inputs'])})"
                _ERRORS["0x" + keccak(text=sig)[:4].hex()] = item["name"]


def decode_error(data: str | None) -> str:
    if not _ERRORS:
        _index_errors()
    if not data:
        return "revert"
    sel = data[:10]
    return _ERRORS.get(sel, f"unknown({sel})")


def deploy(w3: Web3, name: str, *args, sender: int = ADMIN):
    a = artifact(name)
    c = w3.eth.contract(abi=a["abi"], bytecode=a["bytecode"]["object"])
    tx = c.constructor(*args).transact({"from": ADDRS[sender]})
    rcpt = w3.eth.wait_for_transaction_receipt(tx)
    return w3.eth.contract(address=rcpt.contractAddress, abi=a["abi"]), rcpt


class Reverted(Exception):
    def __init__(self, name: str):
        super().__init__(name)
        self.name = name


def _transact(fn, from_addr: str):
    try:
        tx = fn.transact({"from": from_addr})
    except (ContractCustomError, ContractLogicError) as e:
        data = getattr(e, "data", None)
        if isinstance(data, dict):
            data = data.get("data")
        raise Reverted(decode_error(data if isinstance(data, str) else None)) from None
    except Web3RPCError as e:
        raise Reverted(str(e)) from None
    rcpt = fn.w3.eth.wait_for_transaction_receipt(tx)
    if rcpt.status != 1:
        raise Reverted("status0")
    return rcpt


def send(fn, sender: int = ADMIN):
    """Submit a transaction; raise Reverted(errorName) if it would revert."""
    return _transact(fn, ADDRS[sender])


def send_as(w3: Web3, fn, sender_addr: str):
    """Submit a transaction impersonating `sender_addr` on Anvil; raises Reverted on failure."""
    w3.provider.make_request("anvil_setBalance", [sender_addr, hex(10**18)])
    w3.provider.make_request("anvil_impersonateAccount", [sender_addr])
    try:
        return _transact(fn, sender_addr)
    finally:
        w3.provider.make_request("anvil_stopImpersonatingAccount", [sender_addr])


def expect_revert(fn, sender: int = ADMIN) -> str:
    try:
        send(fn, sender)
    except Reverted as r:
        return r.name
    raise AssertionError("expected revert, transaction succeeded")
