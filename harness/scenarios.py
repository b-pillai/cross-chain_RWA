"""Multi-node scenarios with real per-chain reorganisations.

Run:  python3 -m harness.scenarios            (all scenarios)
      python3 -m harness.scenarios ce3_reorg  (one scenario)

Each scenario deploys a fresh contract set on three independent anvil nodes, executes a fixed
trace, and records after every step the accounting quantities of Stage 2 (Out, E, U, InF, Pend,
J) together with the outcome of each transaction. Results are written to results/harness/.

S1  happy_<mode>        guarded model G, both bridge modes, both directions, redemption.
S2  ce2_reorg           CE2 in its original Stage 2 order: credit on B *before* the reorg of A.
S3  ce3_reorg           CE3 in its original order: settlement *before* the reorg of A.
S4  deep_reorg          OUT OF MODEL: reorg deeper than the finality rule (violates T2).
S5  compromised_committee  OUT OF MODEL: threshold of verifier keys compromised (violates T1).
"""
from __future__ import annotations

import json
import sys
import time

from eth_abi import encode
from eth_utils import keccak

from .env import ADDRS, CHAIN_TAG, ROOT, Nodes, Reverted
from .system import System, TREXSystem

RESULTS = ROOT / "results" / "harness"
DEPLOY = ROOT / "deployments"


class Log:
    def __init__(self, name: str, sys_: System):
        self.name, self.s, self.steps, self.t0 = name, sys_, [], time.time()

    def step(self, label: str, outcome: str = "ok", **extra):
        acc = self.s.accounting()
        self.steps.append({"step": label, "outcome": outcome, **extra, **acc,
                           "heights": {k: self.s.nodes[k].height for k in ("A", "B", "R")}})
        flag = "" if acc["I1"] else "  <-- I1 VIOLATED"
        print(f"  [{self.s.config:<11}] {label:<58} {outcome:<34} Out={acc['Out']:<4} E={acc['E']:<4} "
              f"U={acc['U']:<3} I1={acc['I1']!s:<5} I1eq={acc['I1eq']!s:<5}{flag}")

    def try_(self, label: str, thunk):
        try:
            thunk()
            self.step(label, "ok")
            return True
        except Reverted as r:
            self.step(label, f"reverted: {r.name}")
            return False

    def dump(self, extra: dict | None = None) -> dict:
        res = {"scenario": self.name, "mode": self.s.mode, "config": self.s.config, "k_final": self.s.k_final,
               "wall_seconds": round(time.time() - self.t0, 3), "steps": self.steps, "gas": self.s.gas,
               "final": self.steps[-1] if self.steps else None, **(extra or {})}
        RESULTS.mkdir(parents=True, exist_ok=True)
        (RESULTS / f"{self.name}__{self.s.mode}__{self.s.config}.json").write_text(json.dumps(res, indent=2, default=str))
        return res


def desc_hash(d) -> bytes:
    return keccak(encode(["uint64", "uint64", "uint64", "address", "address", "uint256", "uint64"], list(d)))


# ---------------------------------------------------------------------------------- S1
def happy(nodes: Nodes, mode: str) -> dict:
    s = System(nodes, mode, "G").deploy()
    s.save(DEPLOY / f"local-{mode}-G.json")
    L = Log(f"happy_{mode}", s)
    A, B, R = nodes["A"], nodes["B"], nodes["R"]
    s.issue(b"auth-1".ljust(32, b"\0"), 1, 100); L.step("IssueAuth+Mint 100 to alice")
    d, h, tx = s.debit("A", 1, 2, 40); L.step("Debit A->B alice->bob 40 (tentative)")
    L.try_("Credit on B with tentative attestation", lambda: s.credit(d, h, tx))
    A.mine(s.k_final); L.step(f"A mines {s.k_final} blocks (debit final)")
    s.credit(d, h, tx, allow_tentative=False); L.step("Credit on B (finalised)")
    d2, h2, tx2 = s.debit("B", 2, 3, 15); B.mine(s.k_final)
    s.credit(d2, h2, tx2, allow_tentative=False); L.step("Debit B->A bob->carol 15, finalise, credit on A")
    r, rtx = s.redeem("A", 1, 10); L.step("Redeem 10 on A (pending)")
    A.mine(s.k_final); s.settle(r, rtx, allow_tentative=False); L.step("Settle redemption (finalised)")
    if mode == "burn":
        r2, rtx2 = s.redeem("B", 2, 5); B.mine(s.k_final)
        s.settle(r2, rtx2, allow_tentative=False); L.step("Redeem 5 on B, finalise, settle")
    return L.dump()


# ---------------------------------------------------------------------------------- S2
def ce2_reorg(nodes: Nodes, config: str) -> dict:
    s = System(nodes, "burn", config).deploy()
    L = Log("ce2_reorg", s)
    A = nodes["A"]
    s.issue(b"auth-1".ljust(32, b"\0"), 1, 100); L.step("IssueAuth+Mint 100 to alice")
    snap = A.snapshot()
    d, h, tx = s.debit("A", 1, 1, 100); L.step("Debit A->B 100 at depth 0 (tentative)")
    L.try_("Relayer delivers tentative attestation to B", lambda: s.credit(d, h, tx))
    A.revert(snap); A.mine(s.k_final + 1)
    gone = True
    try:
        A.w3.eth.get_transaction_receipt(tx); gone = False
    except Exception:
        pass
    L.step(f"Reorg_A: revert to pre-debit snapshot, mine {s.k_final + 1}", f"debit removed={gone}")
    L.try_("Honest relayer retries with finalised attestation",
           lambda: s.credit(d, h, tx, allow_tentative=False))
    if config == "G":
        d2, h2, tx2 = s.debit("A", 1, 1, 100)
        L.step("Alice resubmits debit", f"id nonce reused={d2[1] == d[1]}")
        A.mine(s.k_final); s.credit(d2, h2, tx2, allow_tentative=False)
        L.step("Finalise and credit resubmitted transfer")
    return L.dump({"debit_removed_by_reorg": gone})


# ---------------------------------------------------------------------------------- S3
def ce3_reorg(nodes: Nodes, config: str) -> dict:
    s = System(nodes, "burn", config).deploy()
    L = Log("ce3_reorg", s)
    A = nodes["A"]
    s.issue(b"auth-1".ljust(32, b"\0"), 1, 100); L.step("IssueAuth+Mint 100 to alice")
    snap = A.snapshot()
    r, rtx = s.redeem("A", 1, 100); L.step("Redeem 100 on A at depth 0 (tentative)")
    L.try_("Registry settles on tentative evidence (custodian pays)", lambda: s.settle(r, rtx))
    A.revert(snap); A.mine(s.k_final + 1)
    L.step(f"Reorg_A: revert to pre-redemption snapshot, mine {s.k_final + 1}")
    acc = s.accounting()
    bridge_events = len(s.c["bA"].events.Debit().get_logs(from_block=0)) + len(s.c["bB"].events.Debit().get_logs(from_block=0))
    return L.dump({"supply_A_equals_issued": acc["supA"] == 100, "bridge_events": bridge_events})


# ---------------------------------------------------------------------------------- S4
def deep_reorg(nodes: Nodes) -> dict:
    s = System(nodes, "burn", "G").deploy()
    L = Log("deep_reorg_T2_violated", s)
    A = nodes["A"]
    s.issue(b"auth-1".ljust(32, b"\0"), 1, 100); L.step("IssueAuth+Mint 100 to alice")
    snap = A.snapshot()
    d, h, tx = s.debit("A", 1, 1, 100); A.mine(s.k_final)
    s.credit(d, h, tx, allow_tentative=False); L.step(f"Debit, {s.k_final} confirmations, credit on B (finalised)")
    A.revert(snap); A.mine(s.k_final + 2)
    L.step(f"OUT OF MODEL: reorg of A deeper than k={s.k_final} removes the 'final' debit")
    return L.dump({"assumption_violated": "T2"})


# ---------------------------------------------------------------------------------- S5
def compromised_committee(nodes: Nodes) -> dict:
    s = System(nodes, "burn", "G").deploy()
    L = Log("compromised_committee_T1_violated", s)
    s.issue(b"auth-1".ljust(32, b"\0"), 1, 100); L.step("IssueAuth+Mint 100 to alice")
    dl = nodes["B"].w3.eth.get_block("latest").timestamp + 3600
    fake = (CHAIN_TAG["A"], 999, CHAIN_TAG["B"], ADDRS[1], ADDRS[4], 500, dl)
    L.try_("OUT OF MODEL: 2-of-3 keys sign a 'finalised' debit that never happened",
           lambda: s.credit(fake, desc_hash(fake), b"\0" * 32, signers=[5, 6]))
    return L.dump({"assumption_violated": "T1"})


# ---------------------------------------------------------------------------------- S6/S7 (T-REX + CCIP / LZ H1)
def _trex_ce5(nodes: Nodes, mode: str, adapter: str, config: str) -> dict:
    s = TREXSystem(nodes, mode=mode, config=config, adapter=adapter).deploy()
    L = Log(f"trex_{adapter}_ce5", s)
    A = nodes["A"]
    s.issue(b"trex-ce5".ljust(32, b"\0"), 1, 100); L.step("TREX IssueAuth+Mint 100 to alice")
    _, relay = s.debit("A", 1, 2, 60); L.step(f"{adapter.upper()} debit A->B alice->bob 60")
    A.mine(s.k_final); s.credit("A", "B", relay, allow_tentative=False)
    L.step(f"{adapter.upper()} credit on B (finalised)")
    L.try_("TREX mintByRole(dave, 100)", lambda: s.mint_by_role(4, 100))
    acc = L.steps[-1]
    assert acc["J_bridge"], f"expected J/J_burn to hold, got {acc}"
    if config == "G":
        assert acc["I1"], f"expected I1 to hold under G, got {acc}"
    else:
        assert not acc["I1"] and acc["Out"] == 200 and acc["E"] == 100, f"expected CE5 H1 violation, got {acc}"
    return L.dump({"adapter": adapter})


def _trex_ce3_reorg(nodes: Nodes, mode: str, adapter: str, config: str) -> dict:
    s = TREXSystem(nodes, mode=mode, config=config, adapter=adapter).deploy()
    L = Log(f"trex_{adapter}_ce3_reorg", s)
    A = nodes["A"]
    s.issue(b"trex-ce3".ljust(32, b"\0"), 1, 100); L.step("TREX IssueAuth+Mint 100 to alice")
    _, relay = s.debit("A", 1, 2, 60); L.step(f"{adapter.upper()} debit A->B alice->bob 60")
    A.mine(s.k_final); s.credit("A", "B", relay, allow_tentative=False)
    L.step(f"{adapter.upper()} credit on B (finalised)")
    snap = A.snapshot()
    r, rtx = s.redeem("A", 1, 40); L.step("TREX redeem 40 on A at depth 0 (tentative)")
    L.try_("Registry settles on tentative evidence", lambda: s.settle(r, rtx))
    A.revert(snap); A.mine(s.k_final + 1)
    L.step(f"Reorg_A: revert to pre-redemption snapshot, mine {s.k_final + 1}")
    acc = L.steps[-1]
    assert acc["J_bridge"], f"expected J/J_burn to hold, got {acc}"
    if config == "G":
        assert acc["I1"] and acc["Out"] == 100 and acc["E"] == 100, f"expected G safety, got {acc}"
    else:
        assert not acc["I1"] and acc["Out"] == 100 and acc["E"] == 60, f"expected CE3 H1 violation, got {acc}"
    return L.dump({"adapter": adapter})


# ---------------------------------------------------------------------------------- CE1, CE4, CE6, Prop 4
def ce1_replay(nodes: Nodes, config: str) -> dict:
    s = System(nodes, "burn", config).deploy()
    L = Log("ce1_replay", s)
    s.issue(b"ce1-1".ljust(32, b"\0"), 1, 100); L.step("IssueAuth+Mint 100 to alice")
    d, h, tx = s.debit("A", 1, 1, 100); nodes["A"].mine(s.k_final)
    s.credit(d, h, tx, allow_tentative=False); L.step("Debit A->B 100 finalised & credited")
    L.try_("Replay same finalised Credit attestation on B", lambda: s.credit(d, h, tx, allow_tentative=False))
    return L.dump()


def ce4_escrow(nodes: Nodes, config: str) -> dict:
    s = System(nodes, "lock", config).deploy()
    L = Log("ce4_escrow", s)
    s.issue(b"ce4-1".ljust(32, b"\0"), 1, 100); L.step("IssueAuth+Mint 100 to alice")
    d, h, tx = s.debit("A", 1, 1, 100); nodes["A"].mine(s.k_final)
    s.credit(d, h, tx, allow_tentative=False); L.step("Lock 100 in bridgeA escrow & credit on B")
    L.try_("Admin forcedTransfer from bridgeA escrow to bob", lambda: s.forced_transfer("A", s.c["bA"].address, ADDRS[2], 100))
    return L.dump()


def ce6_timeout_refund(nodes: Nodes, config: str) -> dict:
    s = System(nodes, "burn", config).deploy()
    L = Log("ce6_timeout_refund", s)
    s.issue(b"ce6-1".ljust(32, b"\0"), 1, 100); L.step("IssueAuth+Mint 100 to alice")
    d, h, tx = s.debit("A", 1, 1, 100, dl_offset=10); nodes["A"].mine(s.k_final)
    L.step("Debit A->B 100 (finalised, deadline=+10s)")
    nodes["A"].w3.provider.make_request("evm_increaseTime", [20]); nodes["A"].mine(1)
    L.try_("Source refundOnTimeout without Abort evidence", lambda: s.refund_timeout("A", d))
    L.try_("Relayer delivers Debit attestation on B", lambda: s.credit(d, h, tx, allow_tentative=False))
    return L.dump()


def prop4_nonce_collision(nodes: Nodes, config: str) -> dict:
    s = System(nodes, "burn", config).deploy()
    L = Log("prop4_nonce_collision", s)
    s.issue(b"prop4-1".ljust(32, b"\0"), 1, 100)
    s.issue(b"prop4-2".ljust(32, b"\0"), 1, 100); L.step("IssueAuth+Mint 200 to alice")
    dl = nodes["A"].w3.eth.get_block("latest").timestamp + 3600
    ok1 = L.try_("DebitWithNonce(0) #1 A->B 100", lambda: s.debit_with_nonce("A", 0, 1, 1, 100, dl))
    if ok1:
        L.try_("DebitWithNonce(0) #2 A->B 100 (same desc/id)", lambda: s.debit_with_nonce("A", 0, 1, 1, 100, dl))
    return L.dump()


SCENARIOS = {
    "happy": lambda n: [happy(n, "burn"), happy(n, "lock")],
    "ce1_replay": lambda n: [ce1_replay(n, "U"), ce1_replay(n, "G-minus-G1"), ce1_replay(n, "B"), ce1_replay(n, "G")],
    "ce2_reorg": lambda n: [ce2_reorg(n, "U"), ce2_reorg(n, "G-minus-G2"), ce2_reorg(n, "B"), ce2_reorg(n, "G")],
    "ce3_reorg": lambda n: [ce3_reorg(n, "U"), ce3_reorg(n, "B"), ce3_reorg(n, "G-minus-G4"), ce3_reorg(n, "G")],
    "ce4_escrow": lambda n: [ce4_escrow(n, "U"), ce4_escrow(n, "B"), ce4_escrow(n, "G-minus-G5"), ce4_escrow(n, "G")],
    "ce6_timeout_refund": lambda n: [ce6_timeout_refund(n, "U"), ce6_timeout_refund(n, "G-minus-G3"), ce6_timeout_refund(n, "B"), ce6_timeout_refund(n, "G")],
    "prop4_nonce_collision": lambda n: [prop4_nonce_collision(n, "U"), prop4_nonce_collision(n, "G-minus-G7"), prop4_nonce_collision(n, "B"), prop4_nonce_collision(n, "G")],
    "deep_reorg": lambda n: [deep_reorg(n)],
    "compromised_committee": lambda n: [compromised_committee(n)],
    "trex_ccip_h1": lambda n: [
        _trex_ce5(n, "lock", "ccip", "G-minus-G6"),
        _trex_ce3_reorg(n, "lock", "ccip", "G-minus-G4"),
        _trex_ce5(n, "lock", "ccip", "G"),
        _trex_ce3_reorg(n, "lock", "ccip", "G"),
    ],
    "trex_lz_h1": lambda n: [
        _trex_ce5(n, "burn", "lz", "B"),
        _trex_ce3_reorg(n, "burn", "lz", "B"),
        _trex_ce5(n, "burn", "lz", "G"),
        _trex_ce3_reorg(n, "burn", "lz", "G"),
    ],
}


def main(argv: list[str]) -> int:
    names = argv or list(SCENARIOS)
    summary = []
    with Nodes() as nodes:
        print(f"nodes: A chainId={nodes['A'].chain_id}:{nodes['A'].port}  B chainId={nodes['B'].chain_id}:"
              f"{nodes['B'].port}  R chainId={nodes['R'].chain_id}:{nodes['R'].port}")
        for name in names:
            print(f"\n== {name}")
            for res in SCENARIOS[name](nodes):
                f = res["final"]
                summary.append({"scenario": res["scenario"], "mode": res["mode"], "config": res["config"],
                                "final_Out": f["Out"], "final_E": f["E"], "I1": f["I1"], "I1eq": f["I1eq"],
                                "J": f.get("J"), "J_bridge": f.get("J_bridge")})
    RESULTS.mkdir(parents=True, exist_ok=True)
    (RESULTS / "summary.json").write_text(json.dumps(summary, indent=2))
    print("\nscenario                          mode  config       Out    E   I1     I1eq   J_bridge")
    for r in summary:
        print(f"{r['scenario']:<33} {r['mode']:<5} {r['config']:<11} {r['final_Out']:>4} {r['final_E']:>4}   "
              f"{r['I1']!s:<6} {r['I1eq']!s:<6} {r['J_bridge']!s}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
