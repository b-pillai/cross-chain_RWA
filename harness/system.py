"""Deployment, model actions, honest attester and integrity monitor for the three-node setup."""
from __future__ import annotations

import json
from dataclasses import dataclass, field

from eth_abi import encode
from eth_account import Account
from eth_utils import keccak
from web3 import Web3
from web3.logs import DISCARD

from .env import (ADDRS, ADMIN, CHAIN_TAG, COMMITTEE, HOLDERS, KEYS, ROOT, Nodes,
                  Reverted, deploy, send, send_as)
from .monitor import evaluate_bridge_monitor, lock_bridge_monitor

ATT_DEBIT, ATT_ABORT, ATT_EXT, ATT_AUTH = 1, 2, 3, 4
GUARDS = {
    "U": 0x00,
    "G": 0x7F,
    "B": 0x01 | 0x02 | 0x04 | 0x40,
    **{f"G-minus-G{i}": 0x7F & ~(1 << (i - 1)) for i in range(1, 8)},
}


def ext_hash(r: tuple) -> bytes:
    return keccak(encode(["uint64", "uint64", "address", "uint256", "uint8"], list(r)))


def ext_rid(chain: int, nonce: int) -> bytes:
    return keccak(encode(["uint64", "uint64"], [chain, nonce]))


def auth_hash(alpha: bytes, amount: int) -> bytes:
    return keccak(encode(["bytes32", "uint256"], [alpha, amount]))


@dataclass
class System:
    nodes: Nodes
    mode: str  # "lock" | "burn"
    config: str
    k_final: int = 3  # finality rule: k confirmations (T2 is assumed for depth >= k)
    c: dict = field(default_factory=dict)
    gas: list = field(default_factory=list)

    # ------------------------------------------------------------------ deployment
    def deploy(self) -> "System":
        g = GUARDS[self.config]
        lock = self.mode == "lock"
        committee = [ADDRS[i] for i in COMMITTEE]
        A, B, R = self.nodes["A"].w3, self.nodes["B"].w3, self.nodes["R"].w3
        self.c["vR"], _ = deploy(R, "AttestationVerifier", committee, 2, ADDRS[ADMIN])
        self.c["reg"], _ = deploy(R, "AuthoritativeRegistry", ADDRS[ADMIN], g, self.c["vR"].address)
        for ch, w3, home in (("A", A, True), ("B", B, False)):
            tag = CHAIN_TAG[ch]
            self.c[f"v{ch}"], _ = deploy(w3, "AttestationVerifier", committee, 2, ADDRS[ADMIN])
            ext_enabled = home or not lock
            self.c[f"t{ch}"], _ = deploy(w3, "BondToken", f"Gov Bond 2031 ({ch})", "GB31", ADDRS[ADMIN], g, tag,
                                         home, ext_enabled, self.c[f"v{ch}"].address)
            lock_here = lock and home
            self.c[f"b{ch}"], _ = deploy(w3, "CrossChainBridge", ADDRS[ADMIN], g, tag, self.c[f"t{ch}"].address,
                                         self.c[f"v{ch}"].address, lock_here, lock_here)
        reg = self.c["reg"]
        send(reg.functions.grantRole(reg.functions.ISSUER_ROLE().call(), ADDRS[ADMIN]))
        send(reg.functions.grantRole(reg.functions.SETTLER_ROLE().call(), ADDRS[ADMIN]))
        for ch, other in (("A", "B"), ("B", "A")):
            t, b = self.c[f"t{ch}"], self.c[f"b{ch}"]
            send(t.functions.setBridge(b.address))
            send(t.functions.setRegistry(CHAIN_TAG["R"], reg.address))
            send(b.functions.setRemoteBridge(CHAIN_TAG[other], self.c[f"b{other}"].address))
            send(reg.functions.registerToken(CHAIN_TAG[ch], t.address))
            send(t.functions.grantRole(t.functions.AGENT_ROLE().call(), ADDRS[ADMIN]))
            for h in HOLDERS:
                send(t.functions.setEligible(ADDRS[h], True))
        # Everything above is final before the experiment starts.
        for n in ("A", "B", "R"):
            self.nodes[n].mine(self.k_final)
        return self

    def addresses(self) -> dict:
        return {k: v.address for k, v in self.c.items()}

    def save(self, path) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps({"mode": self.mode, "config": self.config, "guards": GUARDS[self.config],
                                    "chainTags": CHAIN_TAG, "addresses": self.addresses()}, indent=2))

    def _tx(self, label: str, fn, sender: int = ADMIN):
        rcpt = send(fn, sender)
        self.gas.append({"step": label, "gasUsed": rcpt.gasUsed, "block": rcpt.blockNumber})
        return rcpt

    # ------------------------------------------------------------------ model actions
    def issue(self, alpha: bytes, holder: int, n: int):
        """a1 on R, then a2 on A with an AttestationVerifier attestation of IssuanceAuthorised."""
        rcpt = self._tx("IssueAuth", self.c["reg"].functions.issueAuth(alpha, n))
        self.nodes["R"].mine(self.k_final)
        att, sigs = self.attest("R", "reg", ATT_AUTH, auth_hash(alpha, n), rcpt.transactionHash, "vA",
                                allow_tentative=False)
        return self._tx("Mint", self.c["tA"].functions.mintAuthorised(alpha, ADDRS[holder], n, att, sigs))

    def debit(self, src: str, frm: int, to: int, amt: int, dl_offset: int = 3600):
        dst = "B" if src == "A" else "A"
        dl = self.nodes[src].w3.eth.get_block("latest").timestamp + dl_offset
        rcpt = self._tx(f"Debit {src}->{dst}", self.c[f"b{src}"].functions.debit(CHAIN_TAG[dst], ADDRS[to], amt, dl), frm)
        ev = self.c[f"b{src}"].events.Debit().process_receipt(rcpt, errors=DISCARD)[0]
        t = ev.args.t
        desc = (t.srcChain, t.nonce, t.dstChain, t["from"], t.to, t.amount, t.deadline)
        return desc, ev.args.descHash, rcpt.transactionHash

    def debit_with_nonce(self, src: str, nonce: int, frm: int, to: int, amt: int, dl: int):
        dst = "B" if src == "A" else "A"
        rcpt = self._tx(
            f"DebitWithNonce({nonce}) {src}->{dst}",
            self.c[f"b{src}"].functions.debitWithNonce(nonce, CHAIN_TAG[dst], ADDRS[to], amt, dl),
            frm,
        )
        ev = self.c[f"b{src}"].events.Debit().process_receipt(rcpt, errors=DISCARD)[0]
        t = ev.args.t
        return (t.srcChain, t.nonce, t.dstChain, t["from"], t.to, t.amount, t.deadline), ev.args.descHash, rcpt.transactionHash

    def forced_transfer(self, ch: str, frm_addr: str, to_addr: str, amt: int):
        return self._tx(f"ForcedTransfer on {ch}", self.c[f"t{ch}"].functions.forcedTransfer(frm_addr, to_addr, amt))

    def refund_timeout(self, src: str, desc):
        empty_att = (0, "0x0000000000000000000000000000000000000000", 0, b"\0" * 32, False)
        return self._tx(f"RefundTimeout on {src}", self.c[f"b{src}"].functions.refund(desc, empty_att, []))

    def redeem(self, ch: str, holder: int, amt: int):
        rcpt = self._tx(f"Redeem on {ch}", self.c[f"t{ch}"].functions.redeem(amt), holder)
        ev = self.c[f"t{ch}"].events.Extinction().process_receipt(rcpt, errors=DISCARD)[0].args
        r = (ev.chain, ev.nonce, ev.holder, ev.amount, ev.kind)
        return r, rcpt.transactionHash

    # ------------------------------------------------------------------ attester (T1)
    def attest(self, fact_chain: str, emitter: str, kind: int, payload: bytes, tx_hash: bytes,
               consumer_verifier: str, allow_tentative: bool = True, signers=None):
        """Honest committee: attests only facts in the current canonical chain; marks them
        finalised iff they are at least k_final blocks deep. Returns (attestation, sigs)."""
        node = self.nodes[fact_chain]
        if signers is None:
            try:
                rc = node.w3.eth.get_transaction_receipt(tx_hash)
            except Exception:
                raise Reverted("AttesterRefused:not-canonical") from None
            depth = node.height - rc.blockNumber
            finalised = depth >= self.k_final
            if not finalised and not allow_tentative:
                raise Reverted("AttesterRefused:not-final")
        else:
            finalised = True  # compromised committee (outside T1) claims finality
        att = (CHAIN_TAG[fact_chain], self.c[emitter].address, kind, payload, finalised)
        digest = self.c[consumer_verifier].functions.digest(att).call()
        keys = sorted((KEYS[i] for i in (signers or COMMITTEE)), key=lambda k: int(Account.from_key(k).address, 16))[:2]
        return att, [Account.unsafe_sign_hash(digest, k).signature for k in keys]

    def credit(self, desc, desc_hash, tx_hash, allow_tentative=True, signers=None):
        src = "A" if desc[0] == CHAIN_TAG["A"] else "B"
        dst = "B" if src == "A" else "A"
        att, sigs = self.attest(src, f"b{src}", ATT_DEBIT, desc_hash, tx_hash, f"v{dst}", allow_tentative, signers)
        return self._tx(f"Credit on {dst} (finalised={att[4]})", self.c[f"b{dst}"].functions.credit(desc, att, sigs))

    def settle(self, r, tx_hash, allow_tentative=True):
        ch = "A" if r[0] == CHAIN_TAG["A"] else "B"
        att, sigs = self.attest(ch, f"t{ch}", ATT_EXT, ext_hash(r), tx_hash, "vR", allow_tentative)
        return self._tx(f"Settle (finalised={att[4]})", self.c["reg"].functions.settle(r, att, sigs))

    # ------------------------------------------------------------------ monitor
    def _bridge_flows(self) -> tuple[int, int, int, int]:
        bA, bB = self.c["bA"], self.c["bB"]
        inflight, seen = 0, set()
        for src, dst in ((bA, bB), (bB, bA)):
            for ev in src.events.Debit().get_logs(from_block=0):
                h = ev.args.descHash
                if h in seen:
                    continue
                seen.add(h)
                if not dst.functions.creditedDesc(h).call() and not src.functions.refunded(h).call():
                    inflight += ev.args.t.amount
        b_debits = sum(ev.args.t.amount for s_b in (bA, bB) for ev in s_b.events.Debit().get_logs(from_block=0))
        b_credits = sum(ev.args.t.amount for d_b in (bA, bB) for ev in d_b.events.Credit().get_logs(from_block=0))
        b_refunds = sum(ev.args.t.amount for s_b in (bA, bB) for ev in s_b.events.Refund().get_logs(from_block=0))
        return inflight, b_debits, b_credits, b_refunds

    def accounting(self) -> dict:
        tA, tB, bA, bB, reg = (self.c[k] for k in ("tA", "tB", "bA", "bB", "reg"))
        holders = [ADDRS[h] for h in HOLDERS]
        bal = sum(tA.functions.balanceOf(h).call() + tB.functions.balanceOf(h).call() for h in holders)
        wrapped = sum(tB.functions.balanceOf(h).call() for h in holders)
        inflight, b_debits, b_credits, b_refunds = self._bridge_flows()
        pending = 0
        for tk in (tA, tB):
            for ev in tk.events.Extinction().get_logs(from_block=0):
                req_hash = ext_hash((ev.args.chain, ev.args.nonce, ev.args.holder, ev.args.amount, ev.args.kind))
                if not reg.functions.settled(req_hash).call():
                    pending += ev.args.amount
        E = reg.functions.entitlement().call()
        U = 0
        for i in range(reg.functions.authCount().call()):
            a = reg.functions.authIds(i).call()
            if not tA.functions.usedAuth(a).call():
                U += reg.functions.authAmount(a).call()
        out = bal + inflight + pending
        escrow = tA.functions.balanceOf(bA.address).call()
        escrow_b = tB.functions.balanceOf(bB.address).call()
        J = lock_bridge_monitor(escrow, escrow_b, wrapped, inflight)
        j_bridge = evaluate_bridge_monitor(
            self.mode,
            escrow_a=escrow,
            bridge_b=escrow_b,
            wrapped_b=wrapped,
            in_flight=inflight,
            bridge_debits=b_debits,
            bridge_credits=b_credits,
            bridge_refunds=b_refunds,
        )
        return {"Out": out, "E": E, "U": U, "holders": bal, "inFlight": inflight, "pending": pending,
                "wrappedB": wrapped, "escrowA": escrow, "bridgeB": escrow_b,
                "supA": tA.functions.totalSupply().call(),
                "supB": tB.functions.totalSupply().call(), "I1": out <= E, "I1eq": out + U == E,
                "J": J if self.mode == "lock" else None,
                "J_bridge": j_bridge}


@dataclass
class TREXSystem(System):
    """Multi-node harness for ERC-3643 (TREXBondToken) + CCIPBridgeAdapter / LayerZeroBridgeAdapter."""
    adapter: str = "ccip"  # "ccip" | "lz"
    _transfers: list = field(default_factory=list)

    def deploy(self) -> "TREXSystem":
        g = GUARDS[self.config]
        lock = self.mode == "lock"
        committee = [ADDRS[i] for i in COMMITTEE]
        A, B, R = self.nodes["A"].w3, self.nodes["B"].w3, self.nodes["R"].w3
        self.c["vR"], _ = deploy(R, "AttestationVerifier", committee, 2, ADDRS[ADMIN])
        self.c["reg"], _ = deploy(R, "AuthoritativeRegistry", ADDRS[ADMIN], g, self.c["vR"].address)
        reg = self.c["reg"]
        send(reg.functions.grantRole(reg.functions.ISSUER_ROLE().call(), ADDRS[ADMIN]))
        send(reg.functions.grantRole(reg.functions.SETTLER_ROLE().call(), ADDRS[ADMIN]))

        for ch, w3, home in (("A", A, True), ("B", B, False)):
            tag = CHAIN_TAG[ch]
            self.c[f"v{ch}"], _ = deploy(w3, "AttestationVerifier", committee, 2, ADDRS[ADMIN])
            self.c[f"id{ch}"], _ = deploy(w3, "TREXIdentityRegistry", ADDRS[ADMIN])
            self.c[f"comp{ch}"], _ = deploy(w3, "TREXBridgeIsolationCompliance", ADDRS[ADMIN], g)
            ext_enabled = home or not lock
            self.c[f"t{ch}"], _ = deploy(
                w3, "TREXBondToken", f"T-REX Bond ({ch})", "TRXB", ADDRS[ADMIN], g, tag,
                home, ext_enabled, self.c[f"v{ch}"].address, self.c[f"id{ch}"].address, self.c[f"comp{ch}"].address,
            )
            lock_here = lock and home
            if self.adapter == "ccip":
                self.c[f"ep{ch}"], _ = deploy(w3, "MockCCIPRouter", tag)
                self.c[f"b{ch}"], _ = deploy(
                    w3, "CCIPBridgeAdapter", ADDRS[ADMIN], g, tag,
                    self.c[f"t{ch}"].address, self.c[f"ep{ch}"].address, lock_here, lock_here,
                )
            else:
                self.c[f"ep{ch}"], _ = deploy(w3, "MockLZEndpointV2", tag)
                self.c[f"b{ch}"], _ = deploy(
                    w3, "LayerZeroBridgeAdapter", ADDRS[ADMIN], g, tag,
                    self.c[f"t{ch}"].address, self.c[f"ep{ch}"].address, lock_here, lock_here,
                )
            t, b, comp, idr = self.c[f"t{ch}"], self.c[f"b{ch}"], self.c[f"comp{ch}"], self.c[f"id{ch}"]
            send(t.functions.setBridge(b.address))
            send(t.functions.setRegistry(CHAIN_TAG["R"], reg.address))
            send(comp.functions.bindBridge(b.address))
            send(reg.functions.registerToken(tag, t.address))
            for h in HOLDERS:
                onchain_id = Web3.to_checksum_address(keccak(text=f"onchain-{h}")[-20:])
                send(idr.functions.registerIdentity(ADDRS[h], onchain_id))

        for ch, other in (("A", "B"), ("B", "A")):
            if self.adapter == "ccip":
                send(self.c[f"b{ch}"].functions.setRemote(CHAIN_TAG[other], self.c[f"b{other}"].address,
                                                          self.c[f"ep{ch}"].address))
            else:
                send(self.c[f"b{ch}"].functions.setPeer(CHAIN_TAG[other], self.c[f"b{other}"].address,
                                                        self.c[f"ep{ch}"].address))

        for n in ("A", "B", "R"):
            self.nodes[n].mine(self.k_final)
        return self

    def mint_by_role(self, holder: int, n: int):
        return self._tx("MintByRole", self.c["tA"].functions.mintByRole(ADDRS[holder], n))

    def debit(self, src: str, frm: int, to: int, amt: int, dl_offset: int = 3600):
        dst = "B" if src == "A" else "A"
        b, ep = self.c[f"b{src}"], self.c[f"ep{src}"]
        dl = self.nodes[src].w3.eth.get_block("latest").timestamp + dl_offset
        bridge_nonce = b.functions.nextNonce().call()
        ep_nonce = (ep.functions.nonce().call() + 1) if self.adapter == "lz" else None
        rcpt = self._tx(f"Debit {src}->{dst}", b.functions.debit(CHAIN_TAG[dst], ADDRS[to], amt, dl), frm)
        desc = (CHAIN_TAG[src], bridge_nonce, CHAIN_TAG[dst], ADDRS[frm], ADDRS[to], amt, dl)
        desc_hash = keccak(encode(["uint64", "uint64", "uint64", "address", "address", "uint256", "uint64"], list(desc)))
        if self.adapter == "ccip":
            ev = b.events.DebitSent().process_receipt(rcpt, errors=DISCARD)[0].args
            assert ev.descHash == desc_hash
            q = ep.functions.queued(ev.ccipMessageId).call()
            relay = {"kind": "ccip", "msgId": ev.ccipMessageId, "data": q[4], "tx_hash": rcpt.transactionHash}
        else:
            msg_bytes = encode(["uint8", "(uint64,uint64,uint64,address,address,uint256,uint64)"], [1, desc])
            sender_b32 = b"\x00" * 12 + bytes.fromhex(b.address[2:])
            origin = (CHAIN_TAG[src], sender_b32, ep_nonce)
            guid = keccak(encode(["(uint32,bytes32,uint64)", "uint32", "bytes"], [origin, CHAIN_TAG[dst], msg_bytes]))
            pkt = ep.functions.packets(guid).call()
            assert pkt[3], "packet missing on endpoint"
            relay = {"kind": "lz", "origin": origin, "guid": guid, "message": pkt[2],
                     "tx_hash": rcpt.transactionHash}
        self._transfers.append((src, dst, desc, desc_hash))
        return desc, relay

    def credit(self, src: str, dst: str, relay: dict, allow_tentative: bool = False):
        node_src, node_dst = self.nodes[src], self.nodes[dst]
        try:
            rc = node_src.w3.eth.get_transaction_receipt(relay["tx_hash"])
        except Exception:
            raise Reverted("RelayerRefused:not-canonical") from None
        finalised = (node_src.height - rc.blockNumber) >= self.k_final
        if not finalised and not allow_tentative:
            raise Reverted("RelayerRefused:not-final")

        b_src, b_dst, ep_dst = self.c[f"b{src}"], self.c[f"b{dst}"], self.c[f"ep{dst}"]
        if relay["kind"] == "ccip":
            send(ep_dst.functions.markFinalised(relay["msgId"], finalised))
            msg_in = (relay["msgId"], CHAIN_TAG[src], encode(["address"], [b_src.address]), relay["data"])
            rcpt = send_as(node_dst.w3, b_dst.functions.ccipReceive(msg_in), ep_dst.address)
            label = f"CCIP credit on {dst} (final={finalised})"
        else:
            if finalised:
                slot = keccak(encode(["bytes32", "uint256"], [relay["guid"], 2]))
                node_dst.w3.provider.make_request(
                    "anvil_setStorageAt", [ep_dst.address, "0x" + slot.hex(), "0x" + "00" * 31 + "01"]
                )
            rcpt = send_as(
                node_dst.w3,
                b_dst.functions.lzReceive(relay["origin"], relay["guid"], relay["message"], ADDRS[ADMIN], b""),
                ep_dst.address,
            )
            label = f"LZ credit on {dst} (final={finalised})"
        self.gas.append({"step": label, "gasUsed": rcpt.gasUsed, "block": rcpt.blockNumber})
        return rcpt

    def _bridge_flows(self) -> tuple[int, int, int, int]:
        inflight = b_debits = b_credits = b_refunds = 0
        seen: set[bytes] = set()
        for src, dst, desc, dh in self._transfers:
            if dh in seen:
                continue
            seen.add(dh)
            d_cnt = self.c[f"b{src}"].functions.debitCount(dh).call()
            c_cnt = self.c[f"b{dst}"].functions.creditCount(dh).call()
            ref = self.c[f"b{src}"].functions.refunded(dh).call()
            amt = desc[5]
            b_debits += d_cnt * amt
            b_credits += c_cnt * amt
            if ref:
                b_refunds += amt
            if d_cnt > 0 and c_cnt == 0 and not ref:
                inflight += amt
        return inflight, b_debits, b_credits, b_refunds
