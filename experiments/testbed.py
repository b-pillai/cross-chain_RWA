"""Experiment engine for Stage 5.

Testbed  deploys one (mode, guard-configuration) system on the three anvil nodes, funds every
         holder identically, and snapshots the result; `reset()` restores it before each run.
Run      executes one seeded workload. Every action becomes one row of the `steps` table with
         the transaction outcome, gas, wall time and the full claim state (Out, E, U, InF, Pend,
         J and the invariant verdicts) read immediately afterwards through ClaimLens.
Attester the verifier committee (T1). Honest mode: attests only facts present on the current
         canonical chain and sets `finalised` iff the fact is at least k blocks deep.
         Compromised mode (out of model): signs anything as finalised.

Time:    one simulated clock shared by all chains; `advance(seconds)` sets the next block
         timestamp on A, B and R and mines one block on each.
Reorg:   per-chain snapshot before every block while `track_reorgs` is on; `reorg(chain, d)`
         reverts the last d blocks of that chain only and mines d replacement blocks.
"""
from __future__ import annotations

import json
import random
import time
from dataclasses import dataclass, field

from eth_abi import encode
from eth_account import Account
from eth_utils import keccak
from web3.logs import DISCARD

from harness.env import ADDRS, ADMIN, CHAIN_TAG, COMMITTEE, HOLDERS, KEYS, Reverted, deploy, send
from harness.monitor import evaluate_bridge_monitor
from harness.system import GUARDS, System

ATT_DEBIT, ATT_ABORT, ATT_EXT, ATT_AUTH = 1, 2, 3, 4
HOLDER_ADDRS = [ADDRS[h] for h in HOLDERS]
GENESIS_A, GENESIS_B = 800, 200  # per holder after setup: 800 on A, 200 bridged to B
OTHER = {"A": "B", "B": "A"}
TAG2CH = {v: k for k, v in CHAIN_TAG.items()}


def desc_hash(d) -> bytes:
    return keccak(encode(["uint64", "uint64", "uint64", "address", "address", "uint256", "uint64"], list(d)))


def tid(src_tag: int, nonce: int) -> bytes:
    return keccak(encode(["uint64", "uint64"], [src_tag, nonce]))


def ext_hash(r) -> bytes:
    return keccak(encode(["uint64", "uint64", "address", "uint256", "uint8"], list(r)))


def auth_hash(alpha: bytes, amount: int) -> bytes:
    return keccak(encode(["bytes32", "uint256"], [alpha, amount]))


def merkle_leaf(alpha: bytes, amount: int) -> bytes:
    return keccak(alpha + amount.to_bytes(32, "big"))


def merkle_root_and_proofs(leaves: list[bytes]) -> tuple[bytes, list[list[bytes]]]:
    proofs: list[list[bytes]] = [[] for _ in leaves]
    layer = list(leaves)
    idxs = [[i] for i in range(len(leaves))]
    while len(layer) > 1:
        next_layer, next_idxs = [], []
        for i in range(0, len(layer), 2):
            a = layer[i]
            b = layer[i + 1] if i + 1 < len(layer) else a
            ia = idxs[i]
            ib = idxs[i + 1] if i + 1 < len(layer) else []
            for j in ia:
                proofs[j].append(b)
            for j in ib:
                proofs[j].append(a)
            next_layer.append(keccak(a + b) if a < b else keccak(b + a))
            next_idxs.append(ia + ib)
        layer, idxs = next_layer, next_idxs
    return layer[0], proofs


def sign_hash(digest: bytes, key) -> bytes:
    return Account.unsafe_sign_hash(digest, key).signature


_SORTED_COMMITTEE = sorted(COMMITTEE, key=lambda i: int(ADDRS[i], 16))


# =============================================================================================
class Testbed:
    def __init__(self, nodes, mode: str, config: str, k_final: int = 3):
        self.nodes, self.mode, self.config, self.k = nodes, mode, config, k_final
        self.sys = System(nodes, mode, config, k_final).deploy()
        self.c = self.sys.c
        self.lens = {n: deploy(nodes[n].w3, "ClaimLens")[0] for n in ("A", "B", "R")}
        self._fund()
        for n in ("A", "B", "R"):
            nodes[n].mine(k_final + 1)
        self.base = {n: nodes[n].snapshot() for n in ("A", "B", "R")}

    def _fund(self) -> None:
        """Genesis: one authorised issuance per holder on A, then a finalised bridge of 200 to B.
        Identical in every configuration (setup always uses the authorised path)."""
        tA, reg = self.c["tA"], self.c["reg"]
        alphas = [keccak(text=f"genesis-{i}") for i in range(len(HOLDERS))]
        for alpha in alphas:
            send(reg.functions.issueAuth(alpha, GENESIS_A + GENESIS_B))
        self.nodes["R"].mine(self.k)
        for alpha, h in zip(alphas, HOLDERS):
            att = (CHAIN_TAG["R"], reg.address, ATT_AUTH, auth_hash(alpha, GENESIS_A + GENESIS_B), True)
            dig = self.c["vA"].functions.digest(att).call()
            sigs = [sign_hash(dig, KEYS[i]) for i in _SORTED_COMMITTEE[:2]]
            send(tA.functions.mintAuthorised(alpha, ADDRS[h], GENESIS_A + GENESIS_B, att, sigs))
        A = self.nodes["A"]
        for h in HOLDERS:
            dl = A.w3.eth.get_block("latest").timestamp + 10**6
            rc = send(self.c["bA"].functions.debit(CHAIN_TAG["B"], ADDRS[h], GENESIS_B, dl), h)
            ev = self.c["bA"].events.Debit().process_receipt(rc, errors=DISCARD)[0].args
            t = ev.t
            d = (t.srcChain, t.nonce, t.dstChain, t["from"], t.to, t.amount, t.deadline)
            A.mine(self.k)
            att = (CHAIN_TAG["A"], self.c["bA"].address, ATT_DEBIT, ev.descHash, True)
            dig = self.c["vB"].functions.digest(att).call()
            sigs = [sign_hash(dig, KEYS[i]) for i in _SORTED_COMMITTEE[:2]]
            send(self.c["bB"].functions.credit(d, att, sigs))

    def reset(self) -> None:
        for n in ("A", "B", "R"):
            self.nodes[n].revert(self.base[n])
            self.base[n] = self.nodes[n].snapshot()


# =============================================================================================
@dataclass
class TransferRec:
    key: str
    desc: tuple
    src: str
    dst: str
    id: str
    debit_step: int
    debit_block: int
    debit_time: int
    debit_wall: float
    credit_step: int | None = None
    credit_time: int | None = None
    credit_src_depth: int | None = None
    credit_wall_ms: float | None = None
    abort_step: int | None = None
    abort_block: int | None = None
    refund_step: int | None = None
    refund_time: int | None = None


class Run:
    def __init__(self, tb: Testbed, sink, run_id: str, exp: str, scenario: str, seed: int, rep: int,
                 params: dict, track_reorgs: bool = False):
        self.tb, self.sink, self.c, self.nodes, self.k = tb, sink, tb.c, tb.nodes, tb.k
        self.run_id, self.exp, self.scenario, self.seed, self.rep, self.params = run_id, exp, scenario, seed, rep, params
        self.rng = random.Random(seed)
        self.track = track_reorgs
        self.snaps = {"A": {}, "B": {}, "R": {}}
        self.step_no = 0
        self.transfers: dict[str, TransferRec] = {}
        self.exts: dict[bytes, tuple] = {}  # rid -> r (genuine, emitted by a token at some point)
        self.ext_meta: dict[bytes, dict] = {}
        self.settled_rids: list[bytes] = []  # rids for which a Settle succeeded
        self.settled_reqs: dict[bytes, tuple] = {}  # ext_hash(r) -> the request tuple that was settled
        self.ext_history: list[tuple] = []  # every (rid, tuple, chain, block) ever emitted
        self.fake_exts: dict[bytes, tuple] = {}
        self.role_booked: set[bytes] = set()  # authorisations the issuer booked against role mints
        self.msgs: list[dict] = []
        self.prev_own = None
        self.first_violation = None
        self.violated: set[str] = set()
        self.max_excess = 0
        self.n_attack = self.n_attack_ok = self.n_tx_ok = self.n_rev = 0
        self.t0 = time.time()
        # Align clocks of the three chains at the start of the run.
        self.now = max(self.nodes[n].w3.eth.get_block("latest").timestamp for n in ("A", "B", "R")) + 5
        self.advance(0)
        self.state = self.observe()
        self.prev_own = self._own(self.state)

    # ------------------------------------------------------------------ clock, blocks, reorgs
    def _pre_block(self, ch: str) -> None:
        if self.track:
            h = self.nodes[ch].height
            if h not in self.snaps[ch]:
                self.snaps[ch][h] = self.nodes[ch].snapshot()

    def advance(self, seconds: int, chains=("A", "B", "R")) -> None:
        self.now += int(seconds)
        for ch in chains:
            node = self.nodes[ch]
            latest = node.w3.eth.get_block("latest").timestamp
            self._pre_block(ch)
            node.w3.provider.make_request("evm_setNextBlockTimestamp", [max(self.now, latest + 1)])
            node.mine(1)

    def advance_skewed(self, seconds_a: int, skew_b: int = 0) -> None:
        """Advance A/R by `seconds_a` and B by `seconds_a + skew_b` (D4 inter-chain clock skew)."""
        self.advance(seconds_a, chains=("A", "R"))
        node_b = self.nodes["B"]
        latest_b = node_b.w3.eth.get_block("latest").timestamp
        target_b = max(latest_b + 1, self.now + int(skew_b))
        self._pre_block("B")
        node_b.w3.provider.make_request("evm_setNextBlockTimestamp", [target_b])
        node_b.mine(1)

    def mine(self, ch: str, n: int = 1) -> None:
        for _ in range(n):
            self._pre_block(ch)
            self.nodes[ch].mine(1)

    def reorg(self, ch: str, depth: int, label: str = "reorg", intent: str = "fault") -> None:
        """Remove the last `depth` blocks of chain `ch` and mine `depth` replacement blocks."""
        node = self.nodes[ch]
        target = node.height - depth
        snap = self.snaps[ch].get(target)
        if snap is None:
            raise RuntimeError(f"no snapshot at height {target} on {ch}")
        node.revert(snap)
        for h in [h for h in self.snaps[ch] if h >= target]:
            del self.snaps[ch][h]
        self.mine(ch, depth)
        self.record(action=label, chain=ch, intent=intent, status="ok", fault=f"reorg_depth={depth}")

    def depth(self, ch: str, block: int) -> int:
        return self.nodes[ch].height - block

    # ------------------------------------------------------------------ transactions
    def tx(self, action: str, chain: str, fn, actor: int = ADMIN, intent: str = "honest", fault: str = "",
           msg_id: str = "", post=None):
        """Submit one transaction and record it. `post(receipt)` runs before the state is observed,
        so that tracking of newly created transfers/extinctions is included in this step's state."""
        self._pre_block(chain)
        t = time.perf_counter()
        status, err, rc = "ok", "", None
        try:
            rc = send(fn, actor)
        except Reverted as r:
            status, err = "reverted", r.name
        wall = (time.perf_counter() - t) * 1000
        if intent == "attack":
            self.n_attack += 1
            self.n_attack_ok += status == "ok"
        if status == "ok":
            self.n_tx_ok += 1
            if post is not None:
                post(rc)
        else:
            self.n_rev += 1
        self.record(action=action, chain=chain, intent=intent, status=status, error=err, rc=rc, wall_ms=wall,
                    actor=actor, fault=fault, msg_id=msg_id)
        return rc

    def note(self, action: str, status: str, error: str = "", intent: str = "honest", chain: str = "", fault: str = ""):
        """A step that is not a transaction (e.g. attester refusal, relayer outage)."""
        if intent == "attack":
            self.n_attack += 1
        self.record(action=action, chain=chain, intent=intent, status=status, error=error, fault=fault)

    # ------------------------------------------------------------------ attester (T1)
    def attest(self, kind: int, fact_chain: str, emitter: str, payload: bytes, consumer: str, block: int | None,
               canonical: bool, compromised: bool = False, claim_final: bool | None = None):
        """Returns (att, sigs, msg_id) or None if the honest committee refuses (fact not canonical).
        Honest: finalised = depth >= k. `claim_final` lets an adversary *replay* a genuinely signed
        tentative attestation (finalised=False) for a fact that a reorganisation later removed."""
        if compromised:
            finalised = True
        elif claim_final is False:
            finalised = False
        else:
            if not canonical:
                return None
            finalised = self.depth(fact_chain, block) >= self.k
        att = (CHAIN_TAG[fact_chain], self.c[emitter].address, kind, payload, finalised)
        verifier = {"A": "vA", "B": "vB", "R": "vR"}[consumer]
        dig = self.c[verifier].functions.digest(att).call()
        sigs = [sign_hash(dig, KEYS[i]) for i in _SORTED_COMMITTEE[:2]]
        mid = f"m{len(self.msgs)}"
        self.msgs.append({"run_id": self.run_id, "msg_id": mid,
                          "kind": {1: "Debit", 2: "Abort", 3: "Ext", 4: "Auth"}[kind],
                          "fact_chain": fact_chain, "consumer": consumer, "payload": "0x" + payload.hex(),
                          "finalised": finalised, "signer_class": "compromised" if compromised else "honest",
                          "produced_step": self.step_no, "deliveries": 0, "accepted": 0})
        return att, sigs, mid

    def _deliver(self, mid: str, ok: bool) -> None:
        m = self.msgs[int(mid[1:])]
        m["deliveries"] += 1
        m["accepted"] += ok

    # ------------------------------------------------------------------ protocol actions
    def issue(self, holder: int, n: int, intent="honest"):
        alpha = keccak(text=f"{self.run_id}-auth-{self.step_no}")
        self.tx("IssueAuth", "R", self.c["reg"].functions.issueAuth(alpha, n), intent=intent)
        return alpha

    def mint_auth(self, alpha: bytes, holder: int, n: int, intent="honest", actor=ADMIN, key=None, fault=""):
        att = (CHAIN_TAG["R"], self.c["reg"].address, ATT_AUTH, auth_hash(alpha, n), True)
        dig = self.c["vA"].functions.digest(att).call()
        if key is not None:
            sigs = [sign_hash(dig, key)]
        else:
            sigs = [sign_hash(dig, KEYS[i]) for i in _SORTED_COMMITTEE[:2]]
        return self.tx(
            "MintAuthorised", "A",
            self.c["tA"].functions.mintAuthorised(alpha, ADDRS[holder], n, att, sigs),
            actor=actor, intent=intent, fault=fault)

    def issue_batch(self, batch_id: bytes, holders: list[int], amounts: list[int], intent="honest") -> list[bytes]:
        alphas = [keccak(text=f"{self.run_id}-batch-{self.step_no}-{i}") for i in range(len(holders))]
        self.tx("IssueAuthBatch", "R", self.c["reg"].functions.issueAuthBatch(batch_id, alphas, amounts),
                intent=intent)
        return alphas

    def mint_auth_batch(self, batch_id: bytes, alphas: list[bytes], holders: list[int], amounts: list[int],
                        intent="honest", actor=ADMIN, fault=""):
        payload = keccak(encode(["bytes32", "bytes32[]", "uint256[]"], [batch_id, alphas, amounts]))
        att = (CHAIN_TAG["R"], self.c["reg"].address, 5, payload, True)
        dig = self.c["vA"].functions.digest(att).call()
        sigs = [sign_hash(dig, KEYS[i]) for i in _SORTED_COMMITTEE[:2]]
        return self.tx(
            "MintAuthorisedBatch", "A",
            self.c["tA"].functions.mintAuthorisedBatch(
                batch_id, alphas, [ADDRS[h] for h in holders], amounts, att, sigs),
            actor=actor, intent=intent, fault=fault)

    def issue_merkle_batch(self, holders: list[int], amounts: list[int],
                           intent="honest") -> tuple[list[bytes], bytes, list[list[bytes]]]:
        alphas = [keccak(text=f"{self.run_id}-mbatch-{self.step_no}-{i}") for i in range(len(holders))]
        leaves = [merkle_leaf(a, amt) for a, amt in zip(alphas, amounts)]
        root, proofs = merkle_root_and_proofs(leaves)
        self.tx("IssueAuthMerkleBatch", "R", self.c["reg"].functions.issueAuthMerkleBatch(alphas, amounts),
                intent=intent)
        return alphas, root, proofs

    def register_auth_root(self, root: bytes, intent="honest", actor=ADMIN, fault=""):
        att = (CHAIN_TAG["R"], self.c["reg"].address, 6, root, True)
        dig = self.c["vA"].functions.digest(att).call()
        sigs = [sign_hash(dig, KEYS[i]) for i in _SORTED_COMMITTEE[:2]]
        return self.tx("RegisterAuthRoot", "A", self.c["tA"].functions.registerAuthRoot(root, att, sigs),
                       actor=actor, intent=intent, fault=fault)

    def mint_auth_with_proof(self, alpha: bytes, holder: int, amount: int, root: bytes, proof: list[bytes],
                             intent="honest", actor=ADMIN, fault=""):
        return self.tx(
            "MintAuthorisedWithProof", "A",
            self.c["tA"].functions.mintAuthorisedWithProof(alpha, ADDRS[holder], amount, root, proof),
            actor=actor, intent=intent, fault=fault)

    def mint_role(self, holder: int, n: int, intent="honest", chain="A", fault="", alpha: bytes | None = None):
        """Agent-role mint. `alpha` names the registry authorisation the issuer books this mint
        against in its own (off-chain) records; the contract itself does not link the two."""
        def post(rc):
            if alpha is not None:
                self.role_booked.add(alpha)
        return self.tx("MintByRole", chain, self.c[f"t{chain}"].functions.mintByRole(ADDRS[holder], n),
                       intent=intent, fault=fault, post=post)

    def xfer(self, ch, frm, to, amt, intent="honest"):
        return self.tx("Xfer", ch, self.c[f"t{ch}"].functions.transfer(ADDRS[to], amt), actor=frm, intent=intent)

    def freeze(self, ch, h, amt, intent="honest", fault=""):
        return self.tx("Freeze", ch, self.c[f"t{ch}"].functions.freezePartial(ADDRS[h], amt), intent=intent, fault=fault)

    def unfreeze(self, ch, h, amt, intent="honest"):
        return self.tx("Unfreeze", ch, self.c[f"t{ch}"].functions.unfreezePartial(ADDRS[h], amt), intent=intent)

    def force(self, ch, frm_addr, to_addr, amt, intent="honest", fault=""):
        return self.tx("ForcedTransfer", ch, self.c[f"t{ch}"].functions.forcedTransfer(frm_addr, to_addr, amt),
                       intent=intent, fault=fault)

    def recover(self, ch, lost_addr, new_addr, intent="honest", fault=""):
        return self.tx("Recover", ch, self.c[f"t{ch}"].functions.recoverWallet(lost_addr, new_addr),
                       intent=intent, fault=fault)

    def debit(self, src, frm, to, amt, dl_offset=3600, intent="honest", nonce=None, fault=""):
        dst = OTHER[src]
        dl = self.now + dl_offset
        b = self.c[f"b{src}"]
        fn = (b.functions.debit(CHAIN_TAG[dst], ADDRS[to], amt, dl) if nonce is None
              else b.functions.debitWithNonce(nonce, CHAIN_TAG[dst], ADDRS[to], amt, dl))
        t0 = time.perf_counter()
        out = {}

        def post(rc):
            ev = b.events.Debit().process_receipt(rc, errors=DISCARD)[0].args
            t = ev.t
            d = (t.srcChain, t.nonce, t.dstChain, t["from"], t.to, t.amount, t.deadline)
            key = "0x" + ev.descHash.hex()
            rec = self.transfers.get(key)
            if rec is None or b.functions.debitCount(ev.descHash).call() == 1:
                rec = TransferRec(key, d, src, dst, "0x" + ev.id.hex(), self.step_no + 1, rc.blockNumber,
                                  self.now, t0)
                self.transfers[key] = rec
            out["rec"] = rec

        self.tx("Debit" if nonce is None else "DebitWithNonce", src, fn, actor=frm, intent=intent, fault=fault,
                post=post)
        return out.get("rec")

    def is_debit_canonical(self, rec: TransferRec) -> bool:
        return self.c[f"b{rec.src}"].functions.debitCount(bytes.fromhex(rec.key[2:])).call() > 0

    def credit(self, rec: TransferRec, intent="honest", stale=False, compromised=False, fault=""):
        """Deliver Debit(rec) to the destination. Honest relayers call this only when they want;
        the attestation reports the true finality status. `stale`: replay of a tentative
        attestation obtained before the debit was reorganised away."""
        h = bytes.fromhex(rec.key[2:])
        a = self.attest(ATT_DEBIT, rec.src, f"b{rec.src}", h, rec.dst, rec.debit_block,
                        canonical=self.is_debit_canonical(rec), compromised=compromised,
                        claim_final=False if stale else None)
        if a is None:
            self.note("Credit", "refused", "attester:not-canonical", intent=intent, chain=rec.dst, fault=fault)
            return None
        att, sigs, mid = a
        depth = self.depth(rec.src, rec.debit_block)
        rc = self.tx("Credit", rec.dst, self.c[f"b{rec.dst}"].functions.credit(rec.desc, att, sigs),
                     intent=intent, fault=fault, msg_id=mid)
        self._deliver(mid, rc is not None)
        if rc is not None and rec.credit_step is None:
            rec.credit_step, rec.credit_time, rec.credit_src_depth = self.step_no, self.now, depth
            rec.credit_wall_ms = (time.perf_counter() - rec.debit_wall) * 1000
        return rc

    def abort(self, rec: TransferRec, intent="honest", fault=""):
        h = bytes.fromhex(rec.key[2:])
        a = self.attest(ATT_DEBIT, rec.src, f"b{rec.src}", h, rec.dst, rec.debit_block,
                        canonical=self.is_debit_canonical(rec))
        if a is None:
            self.note("Abort", "refused", "attester:not-canonical", intent=intent, chain=rec.dst, fault=fault)
            return None
        att, sigs, mid = a
        rc = self.tx("Abort", rec.dst, self.c[f"b{rec.dst}"].functions.abort(rec.desc, att, sigs),
                     intent=intent, fault=fault, msg_id=mid)
        self._deliver(mid, rc is not None)
        if rc is not None:
            rec.abort_step, rec.abort_block = self.step_no, rc.blockNumber
        return rc

    def refund(self, rec: TransferRec, intent="honest", timeout=False, fault=""):
        """Refund on the source: with a finalised Abort attestation (G3 path) or, if `timeout`,
        with no evidence (the path a bridge without G3 uses)."""
        h = bytes.fromhex(rec.key[2:])
        if timeout:
            att, sigs, mid = (0, "0x" + "00" * 20, 0, b"\0" * 32, False), [], ""
        else:
            aborted = (rec.abort_block is not None and
                       self.c[f"b{rec.dst}"].functions.processed(bytes.fromhex(rec.id[2:])).call() == 2)
            a = self.attest(ATT_ABORT, rec.dst, f"b{rec.dst}", h, rec.src, rec.abort_block, canonical=aborted)
            if a is None:
                self.note("Refund", "refused", "attester:no-abort", intent=intent, chain=rec.src, fault=fault)
                return None
            att, sigs, mid = a
        rc = self.tx("RefundTimeout" if timeout else "Refund", rec.src,
                     self.c[f"b{rec.src}"].functions.refund(rec.desc, att, sigs), intent=intent, fault=fault,
                     msg_id=mid)
        if mid:
            self._deliver(mid, rc is not None)
        if rc is not None:
            rec.refund_step, rec.refund_time = self.step_no, self.now
        return rc

    def _ext(self, action, ch, fn, holder, amt, kind, actor, intent, fault):
        tk = self.c[f"t{ch}"]
        n = tk.functions.extNonce().call()
        rid = keccak(encode(["uint64", "uint64"], [CHAIN_TAG[ch], n]))

        def post(rc):
            # After a reorganisation the per-chain nonce can repeat, so a rid may be reused by a
            # different request; exts[rid] holds the latest, ext_history keeps all of them.
            self.exts[rid] = (CHAIN_TAG[ch], n, ADDRS[holder], amt, kind)
            self.ext_meta[rid] = {"chain": ch, "block": rc.blockNumber}
            self.ext_history.append((rid, self.exts[rid], ch, rc.blockNumber))

        rc = self.tx(action, ch, fn, actor=actor, intent=intent, fault=fault, post=post)
        return rid if rc is not None else None

    def redeem(self, ch, holder, amt, intent="honest", fault=""):
        return self._ext("Redeem", ch, self.c[f"t{ch}"].functions.redeem(amt), holder, amt, 0, holder, intent, fault)

    def cancel(self, ch, holder, amt, intent="honest", fault=""):
        return self._ext("Cancel", ch, self.c[f"t{ch}"].functions.cancel(ADDRS[holder], amt), holder, amt, 1, ADMIN,
                         intent, fault)

    def ext_canonical(self, rid) -> bool:
        r = self.exts[rid]
        ch = TAG2CH[r[0]]
        return self.c[f"t{ch}"].functions.extinctionHash(rid).call() == ext_hash(r)

    def settle(self, rid, intent="honest", stale=False, fault=""):
        r = self.exts[rid]
        ch = self.ext_meta[rid]["chain"]
        a = self.attest(ATT_EXT, ch, f"t{ch}", ext_hash(r), "R", self.ext_meta[rid]["block"],
                        canonical=self.ext_canonical(rid), claim_final=False if stale else None)
        if a is None:
            self.note("Settle", "refused", "attester:not-canonical", intent=intent, chain="R", fault=fault)
            return None
        att, sigs, mid = a
        depth = self.depth(ch, self.ext_meta[rid]["block"])
        eh = ext_hash(r)
        rc = self.tx("Settle", "R", self.c["reg"].functions.settle(r, att, sigs), intent=intent, fault=fault,
                     msg_id=mid, post=lambda _rc: self.settled_reqs.__setitem__(eh, r))
        self._deliver(mid, rc is not None)
        if rc is not None:
            self.settled_rids.append(rid)
            self.settled_reqs[eh] = r
            self.ext_meta[rid].update(settle_step=self.step_no, settle_depth=depth)
        return rc

    # ------------------------------------------------------------------ observation
    def observe(self) -> dict:
        descs = list(self.transfers.values())
        hashes = [bytes.fromhex(t.key[2:]) for t in descs]
        ids = list({bytes.fromhex(t.id[2:]) for t in descs})
        rids_all = list(self.exts)
        ext_hashes_all = [ext_hash(self.exts[r]) for r in rids_all]
        reg_ent, alphas, amounts, settled = self.tb.lens["R"].functions.registryView(
            self.c["reg"].address, ext_hashes_all).call()
        v = {}
        for ch in ("A", "B"):
            rids = [r for r in rids_all if TAG2CH[self.exts[r][0]] == ch]
            res = self.tb.lens[ch].functions.chainView(
                self.c[f"t{ch}"].address, self.c[f"b{ch}"].address, HOLDER_ADDRS, hashes, ids, rids,
                alphas if ch == "A" else []).call()
            v[ch] = dict(zip(["bal", "frz", "bridgeBal", "supply", "debitCount", "refunded", "creditedDesc",
                              "debitsPerId", "creditsPerId", "extHash", "usedAuth", "block", "ts"], res))
            v[ch]["rids"] = rids
        hold = sum(v["A"]["bal"]) + sum(v["B"]["bal"])
        infl = 0
        i3 = True
        for i, t in enumerate(descs):
            s, d = v[t.src], v[t.dst]
            if s["debitCount"][i] > 0 and not d["creditedDesc"][i] and not s["refunded"][i]:
                infl += t.desc[5]
            if d["creditedDesc"][i] and s["refunded"][i]:
                i3 = False
        # Set holds request tuples (Stage 2): an extinction is pending iff its Ext is canonical and
        # this exact tuple has not been settled; W3 checks that every settled tuple is canonical.
        pend = 0
        w3 = True
        canon_by_rid = {}
        for ch in ("A", "B"):
            for rid, eh in zip(v[ch]["rids"], v[ch]["extHash"]):
                canon_by_rid[rid] = eh
                r = self.exts[rid]
                req_h = ext_hash(r)
                if eh == req_h and req_h not in self.settled_reqs:
                    pend += r[3]
        for req_h, st_t in self.settled_reqs.items():
            if canon_by_rid.get(tid(st_t[0], st_t[1])) != req_h:
                w3 = False
        U = sum(a for al, a, used in zip(alphas, amounts, v["A"]["usedAuth"]) if not used and al not in self.role_booked)
        out = hold + infl + pend
        wrapped = sum(v["B"]["bal"])
        id_src_amt = {}
        for t in descs:
            id_src_amt[bytes.fromhex(t.id[2:])] = (t.src, t.dst, t.desc[5])
        b_debits = sum(v[t.src]["debitCount"][i] * t.desc[5] for i, t in enumerate(descs))
        b_credits = sum(v[id_src_amt[id_b][1]]["creditsPerId"][j] * id_src_amt[id_b][2] for j, id_b in enumerate(ids))
        b_refunds = sum(t.desc[5] for i, t in enumerate(descs) if v[t.src]["refunded"][i])
        if self.tb.mode == "lock":
            J = v["A"]["bridgeBal"] == wrapped + infl and v["B"]["bridgeBal"] == 0
        else:
            J = v["A"]["bridgeBal"] == 0 and v["B"]["bridgeBal"] == 0
        j_bridge = evaluate_bridge_monitor(
            self.tb.mode,
            escrow_a=v["A"]["bridgeBal"],
            bridge_b=v["B"]["bridgeBal"],
            wrapped_b=wrapped,
            in_flight=infl,
            bridge_debits=b_debits,
            bridge_credits=b_credits,
            bridge_refunds=b_refunds,
        )
        i2 = all(x <= 1 for ch in ("A", "B") for x in v[ch]["debitsPerId"] + v[ch]["creditsPerId"])
        frz_ok = all(f <= b for ch in ("A", "B") for f, b in zip(v[ch]["frz"], v[ch]["bal"]))
        return {"Out": out, "E": reg_ent, "U": U, "holders_total": hold, "in_flight": infl, "pending": pend,
                "escrow_A": v["A"]["bridgeBal"], "wrapped_B": wrapped, "bridge_B": v["B"]["bridgeBal"],
                "sup_A": v["A"]["supply"], "sup_B": v["B"]["supply"], "excess": out - reg_ent,
                "I1": out <= reg_ent, "I1eq": out + U == reg_ent, "I2": i2, "I3": i3, "W3": w3, "J": J,
                "J_bridge": j_bridge, "frz_ok": frz_ok, "h_A": v["A"]["block"], "h_B": v["B"]["block"],
                "_own": {"A": (v["A"]["bal"], v["A"]["frz"]), "B": (v["B"]["bal"], v["B"]["frz"])}}

    @staticmethod
    def _own(st):
        return st["_own"]

    def record(self, action, chain="", intent="honest", status="ok", error="", rc=None, wall_ms=None, actor=None,
               fault="", msg_id=""):
        self.step_no += 1
        st = self.observe()
        own = self._own(st)
        for ch in ("A", "B"):
            for i, h in enumerate(HOLDERS):
                b0, f0 = self.prev_own[ch][0][i], self.prev_own[ch][1][i]
                b1, f1 = own[ch][0][i], own[ch][1][i]
                if (b0, f0) != (b1, f1):
                    self.sink.add("ownership", {"run_id": self.run_id, "step": self.step_no, "chain": ch,
                                                "holder": f"h{h}", "bal_before": b0, "bal_after": b1,
                                                "frz_before": f0, "frz_after": f1})
        self.prev_own = own
        inv = {k: st[k] for k in ("I1", "I1eq", "I2", "I3", "W3", "J", "J_bridge", "frz_ok")}
        bad = [k for k, ok in inv.items() if not ok]
        if bad and self.first_violation is None:
            self.first_violation = self.step_no
        self.violated |= set(bad)
        self.max_excess = max(self.max_excess, st["excess"])
        row = {"run_id": self.run_id, "exp": self.exp, "step": self.step_no, "sim_time": self.now, "chain": chain,
               "actor": "" if actor is None else f"a{actor}", "action": action, "intent": intent, "fault": fault,
               "msg_id": msg_id, "status": status, "error": error,
               "tx_hash": "" if rc is None else "0x" + rc.transactionHash.hex(),
               "block": "" if rc is None else rc.blockNumber, "gas_used": "" if rc is None else rc.gasUsed,
               "wall_ms": "" if wall_ms is None else round(wall_ms, 3)}
        row.update({k: v for k, v in st.items() if not k.startswith("_")})
        self.sink.add("steps", row)
        self.state = st

    # ------------------------------------------------------------------ end of run
    def finish(self, extra: dict | None = None) -> dict:
        st = self.state
        for t in self.transfers.values():
            canon = self.is_debit_canonical(t)
            credited = self.c[f"b{t.dst}"].functions.creditedDesc(bytes.fromhex(t.key[2:])).call()
            refunded = self.c[f"b{t.src}"].functions.refunded(bytes.fromhex(t.key[2:])).call()
            status = ("credited+refunded" if credited and refunded else "credited" if credited else
                      "refunded" if refunded else "aborted" if t.abort_step else
                      "in_flight" if canon else "debit_reorged")
            if credited and not canon:
                status = "credited_without_debit"
            self.sink.add("transfers", {
                "run_id": self.run_id, "exp": self.exp, "transfer_key": t.key, "id": t.id, "src": t.src,
                "dst": t.dst, "from": t.desc[3], "to": t.desc[4], "amount": t.desc[5], "deadline": t.desc[6],
                "debit_step": t.debit_step, "debit_block": t.debit_block, "debit_time": t.debit_time,
                "credit_step": t.credit_step, "credit_time": t.credit_time,
                "credit_src_depth": t.credit_src_depth,
                "credit_wall_ms": None if t.credit_wall_ms is None else round(t.credit_wall_ms, 3),
                "abort_step": t.abort_step, "refund_step": t.refund_step, "refund_time": t.refund_time,
                "final_status": status})
        for m in self.msgs:
            self.sink.add("messages", m)
        reg_settled = {}
        for rid, r, ch, blk in self.ext_history:
            eh = ext_hash(r)
            canon = self.c[f"t{ch}"].functions.extinctionHash(rid).call() == eh
            if eh not in reg_settled:
                reg_settled[eh] = self.c["reg"].functions.settled(eh).call()
            mine = eh in self.settled_reqs
            meta = self.ext_meta[rid] if self.exts[rid] == r else {}
            status = ("settled" if mine and canon else "settled_but_reorged" if mine else
                      "unsettleable_rid_collision" if canon and reg_settled[eh] else
                      "pending" if canon else "ext_reorged")
            self.sink.add("extinctions", {
                "run_id": self.run_id, "exp": self.exp, "rid": "0x" + rid.hex(), "chain": ch,
                "holder": r[2], "amount": r[3], "kind": "redeem" if r[4] == 0 else "cancel",
                "ext_block": blk, "settle_step": meta.get("settle_step") if mine else None,
                "settle_depth": meta.get("settle_depth") if mine else None, "final_status": status})
        row = {"run_id": self.run_id, "exp": self.exp, "scenario": self.scenario, "mode": self.tb.mode,
               "config": self.tb.config, "guards": GUARDS[self.tb.config], "seed": self.seed, "rep": self.rep,
               "params": json.dumps(self.params, sort_keys=True), "k_final": self.k, "n_steps": self.step_no,
               "n_tx_ok": self.n_tx_ok, "n_reverted": self.n_rev, "n_attack": self.n_attack,
               "n_attack_success": self.n_attack_ok, "any_violation": bool(self.violated),
               "first_violation_step": self.first_violation, "violated": "|".join(sorted(self.violated)),
               "max_excess": self.max_excess, "final_Out": st["Out"], "final_E": st["E"], "final_U": st["U"],
               "final_excess": st["excess"], "in_model": True, "wall_s": round(time.time() - self.t0, 3)}
        row.update(extra or {})
        self.sink.add("runs", row)
        return row
