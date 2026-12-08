"""Executable verification of RWACrossChainMulti.tla:
- D8: Recipient eligibility (`elig[c]`, `SetEligible`, Credit/Mint/Xfer/Force/Recover vs Refund)
- D9: Non-unit amounts ({1, 2} and arbitrary partial amounts)
- Section VIII-D: N > 2 chains (A, B, C) and multi-chain native issuance with guard G8
- Counterexample CE8: cross-chain double-minting when G8 is disabled
"""
from __future__ import annotations

import copy
import random
from dataclasses import dataclass, field

CHAINS = ("A", "B", "C")
HOME_CHAIN = "A"
HOLDERS = ("h1", "h2", "h3")
AMOUNTS_D9 = (1, 2)


def bridge_acc(c: str) -> str:
    return f"beta_{c}"


@dataclass(frozen=True)
class Transfer:
    tid: tuple[str, int]
    n: int
    src: str
    dst: str
    frm: str
    to: str
    amt: int
    dl: int


@dataclass(frozen=True)
class Extinction:
    rid: tuple[str, int]
    ch: str
    n: int
    hold: str
    amt: int
    kind: str


@dataclass(frozen=True)
class Attestation:
    kind: str
    src: str
    payload: Transfer | Extinction
    finalised: bool


@dataclass
class MultiState:
    mode: str  # "burn" | "lock"
    issuance_chains: tuple[str, ...]
    guards: dict[str, bool]
    bal: dict[str, dict[str, int]] = field(default_factory=dict)
    frz: dict[str, dict[str, int]] = field(default_factory=dict)
    elig: dict[str, set[str]] = field(default_factory=dict)
    proc: dict[str, dict[tuple[str, int], str]] = field(default_factory=dict)
    used: dict[str, set[str]] = field(default_factory=dict)
    nonce: dict[str, int] = field(default_factory=lambda: {c: 0 for c in CHAINS})
    ext_nonce: dict[str, int] = field(default_factory=lambda: {c: 0 for c in CHAINS})
    log: dict[str, list[tuple]] = field(default_factory=lambda: {c: [] for c in CHAINS})
    fin: dict[str, int] = field(default_factory=lambda: {c: 0 for c in CHAINS})
    auth: dict[str, tuple[str, int]] = field(default_factory=dict)  # alpha -> (target_chain, amt)
    settled: set[Extinction] = field(default_factory=set)
    net: set[Attestation] = field(default_factory=set)
    clock: int = 0
    sum_M: int = 0
    sum_D: int = 0
    sum_C: int = 0
    sum_Rf: int = 0
    sum_X: int = 0
    sum_R: int = 0
    sum_Auth: int = 0

    def __post_init__(self):
        if not self.bal:
            self.bal = {c: {**{h: 0 for h in HOLDERS}, bridge_acc(c): 0} for c in CHAINS}
        if not self.frz:
            self.frz = {c: {h: 0 for h in HOLDERS} for c in CHAINS}
        if not self.elig:
            self.elig = {c: set(HOLDERS) for c in CHAINS}
        if not self.proc:
            self.proc = {c: {} for c in CHAINS}
        if not self.used:
            self.used = {c: set() for c in CHAINS}

    def fin_prefix(self, c: str) -> list[tuple]:
        return self.log[c][: self.fin[c]]


def compute_accounting(s: MultiState) -> dict[str, int]:
    holder_sum = sum(s.bal[c][h] for c in CHAINS for h in HOLDERS)
    wrapped_non_home = sum(s.bal[c][h] for c in CHAINS if c != HOME_CHAIN for h in HOLDERS)
    debits = [ev[1] for c in CHAINS for ev in s.log[c] if ev[0] == "Debit"]
    credits = {ev[1] for c in CHAINS for ev in s.log[c] if ev[0] == "Credit"}
    refunds = {ev[1] for c in CHAINS for ev in s.log[c] if ev[0] == "Refund"}
    in_flight = {t for t in debits if t not in credits and t not in refunds}
    exts = {ev[1] for c in CHAINS for ev in s.log[c] if ev[0] == "Ext"}
    pend = {r for r in exts if r not in s.settled}
    inf_sum = sum(t.amt for t in in_flight)
    pend_sum = sum(r.amt for r in pend)
    out = holder_sum + inf_sum + pend_sum
    E = sum(amt for _, amt in s.auth.values()) - sum(r.amt for r in s.settled)
    all_used = set().union(*s.used.values())
    U = sum(amt for a, (_, amt) in s.auth.items() if a not in all_used)
    if s.mode == "burn":
        J = all(s.bal[c][bridge_acc(c)] == 0 for c in CHAINS)
    else:
        J = (
            s.bal[HOME_CHAIN][bridge_acc(HOME_CHAIN)] == wrapped_non_home + inf_sum
            and all(s.bal[c][bridge_acc(c)] == 0 for c in CHAINS if c != HOME_CHAIN)
        )
    return {
        "holder_sum": holder_sum,
        "wrapped_non_home": wrapped_non_home,
        "inf_sum": inf_sum,
        "pend_sum": pend_sum,
        "Out": out,
        "E": E,
        "U": U,
        "J": J,
    }


def check_multi_invariants(s: MultiState) -> None:
    for c in CHAINS:
        assert 0 <= s.fin[c] <= len(s.log[c])
        assert s.elig[c].issubset(HOLDERS)
        for h in HOLDERS:
            assert 0 <= s.frz[c][h] <= s.bal[c][h]
        if s.guards["G7"]:
            for ev in s.log[c]:
                if ev[0] == "Debit":
                    assert ev[1].n < s.nonce[c]
        for ev in s.log[c]:
            if ev[0] == "Ext":
                assert ev[1].n < s.ext_nonce[c]

    # W0..W5 & W4_Multi
    seen_mint_alphas: set[str] = set()
    for c in CHAINS:
        d_ids = [ev[1].tid for ev in s.log[c] if ev[0] == "Debit"]
        assert len(d_ids) == len(set(d_ids))
        c_ids = [ev[1].tid for ev in s.log[c] if ev[0] == "Credit"]
        a_ids = [ev[1].tid for ev in s.log[c] if ev[0] == "Abort"]
        r_ids = [ev[1].tid for ev in s.log[c] if ev[0] == "Refund"]
        assert len(c_ids) == len(set(c_ids)) and len(a_ids) == len(set(a_ids)) and len(r_ids) == len(set(r_ids))
        assert set(c_ids).isdisjoint(set(a_ids))
        for ev in s.log[c]:
            if ev[0] == "Mint":
                _, alpha, _, amt = ev
                assert s.auth.get(alpha) == (c, amt), "W4_Multi: chain/amount mismatch"
                assert alpha in s.used[c] and alpha not in seen_mint_alphas, "W4_Multi: global uniqueness failed"
                seen_mint_alphas.add(alpha)
            elif ev[0] == "Credit":
                assert ("Debit", ev[1]) in s.fin_prefix(ev[1].src)
            elif ev[0] == "Abort":
                assert ("Debit", ev[1]) in s.fin_prefix(ev[1].src)
            elif ev[0] == "Refund":
                assert ("Debit", ev[1]) in s.fin_prefix(ev[1].src) and ("Abort", ev[1]) in s.fin_prefix(ev[1].dst)
            elif ev[0] in ("Xfer", "Force", "Recover"):
                assert ev[1] in HOLDERS and ev[2] in HOLDERS
            elif ev[0] == "Ext":
                assert ev[1].hold in HOLDERS
    for r in s.settled:
        assert any(ev[0] == "Ext" and ev[1] == r for ev in s.fin_prefix(r.ch))

    acc = compute_accounting(s)
    assert acc["holder_sum"] == s.sum_M - s.sum_D + s.sum_C + s.sum_Rf - s.sum_X
    assert acc["inf_sum"] == s.sum_D - s.sum_C - s.sum_Rf
    assert acc["pend_sum"] == s.sum_X - s.sum_R
    assert acc["Out"] == s.sum_M - s.sum_R
    assert acc["E"] == acc["Out"] + acc["U"]
    assert acc["Out"] <= acc["E"]
    assert acc["J"]


# ---------------------------------------------------------------------------
# Multi-chain transitions
# ---------------------------------------------------------------------------

def set_eligible(s: MultiState, c: str, h: str, ok: bool) -> bool:
    if ok:
        s.elig[c].add(h)
    else:
        s.elig[c].discard(h)
    return True


def issue_auth(s: MultiState, alpha: str, dst: str, n: int) -> bool:
    if dst not in s.issuance_chains or n <= 0 or alpha in s.auth:
        return False
    s.auth[alpha] = (dst, n)
    s.sum_Auth += n
    return True


def mint(s: MultiState, alpha: str, c: str, h: str, n: int) -> bool:
    if c not in s.issuance_chains or h not in s.elig[c] or n <= 0:
        return False
    if s.guards["G6"] and (alpha not in s.auth or s.auth[alpha][1] != n or alpha in s.used[c]):
        return False
    if s.guards["G8"] and (alpha not in s.auth or s.auth[alpha][0] != c):
        return False
    s.used[c].add(alpha)
    s.bal[c][h] += n
    s.log[c].append(("Mint", alpha, h, n))
    s.sum_M += n
    return True


def xfer(s: MultiState, c: str, frm: str, to: str, a: int) -> bool:
    if s.guards["G5"] and (frm not in HOLDERS or to not in HOLDERS):
        return False
    if to not in s.elig[c] or a <= 0 or a > s.bal[c][frm] - s.frz[c][frm]:
        return False
    s.bal[c][frm] -= a
    s.bal[c][to] += a
    s.log[c].append(("Xfer", frm, to, a))
    return True


def freeze(s: MultiState, c: str, h: str, a: int) -> bool:
    if a <= 0 or s.frz[c][h] + a > s.bal[c][h]:
        return False
    s.frz[c][h] += a
    s.log[c].append(("Freeze", h, a))
    return True


def unfreeze(s: MultiState, c: str, h: str, a: int) -> bool:
    if a <= 0 or a > s.frz[c][h]:
        return False
    s.frz[c][h] -= a
    s.log[c].append(("Unfreeze", h, a))
    return True


def force(s: MultiState, c: str, frm: str, to: str, a: int) -> bool:
    if s.guards["G5"] and (frm not in HOLDERS or to not in HOLDERS):
        return False
    if (to in HOLDERS and to not in s.elig[c]) or a <= 0 or a > s.bal[c][frm]:
        return False
    pf = s.frz[c].get(frm, 0)
    s.bal[c][frm] -= a
    s.bal[c][to] += a
    if frm in HOLDERS and s.frz[c][frm] > s.bal[c][frm]:
        s.frz[c][frm] = s.bal[c][frm]
    s.log[c].append(("Force", frm, to, a, pf))
    return True


def recover(s: MultiState, c: str, frm: str, to: str) -> bool:
    if s.guards["G5"] and (frm not in HOLDERS or to not in HOLDERS):
        return False
    if frm == to or to not in s.elig[c]:
        return False
    b, f = s.bal[c][frm], s.frz[c][frm]
    s.bal[c][frm] = 0
    s.bal[c][to] += b
    s.frz[c][frm] = 0
    s.frz[c][to] += f
    s.log[c].append(("Recover", frm, to, b, f))
    return True


def debit(s: MultiState, src: str, dst: str, frm: str, to: str, amt: int, dl: int) -> bool:
    if src == dst or amt <= 0 or amt > s.bal[src][frm] - s.frz[src][frm]:
        return False
    n = s.nonce[src]
    s.nonce[src] += 1
    t = Transfer((src, n), n, src, dst, frm, to, amt, dl)
    s.bal[src][frm] -= amt
    if s.mode == "lock" and src == HOME_CHAIN:
        s.bal[HOME_CHAIN][bridge_acc(HOME_CHAIN)] += amt
    s.log[src].append(("Debit", t))
    s.sum_D += amt
    return True


def credit(s: MultiState, att: Attestation) -> bool:
    if att not in s.net or att.kind != "Debit":
        return False
    if s.guards["G2"] and not att.finalised:
        return False
    t: Transfer = att.payload  # type: ignore[assignment]
    if t.to not in s.elig[t.dst]:
        return False
    if s.guards["G1"] and t.tid in s.proc[t.dst]:
        return False
    s.proc[t.dst][t.tid] = "credited"
    if s.mode == "lock" and t.dst == HOME_CHAIN:
        s.bal[HOME_CHAIN][bridge_acc(HOME_CHAIN)] -= t.amt
    s.bal[t.dst][t.to] += t.amt
    s.log[t.dst].append(("Credit", t))
    s.sum_C += t.amt
    return True


def abort(s: MultiState, att: Attestation) -> bool:
    if att not in s.net or att.kind != "Debit" or not att.finalised:
        return False
    t: Transfer = att.payload  # type: ignore[assignment]
    if s.clock <= t.dl or t.tid in s.proc[t.dst]:
        return False
    s.proc[t.dst][t.tid] = "aborted"
    s.log[t.dst].append(("Abort", t))
    return True


def refund(s: MultiState, t: Transfer, att: Attestation | None) -> bool:
    if ("Debit", t) not in s.log[t.src] or ("Refund", t) in s.log[t.src]:
        return False
    if s.guards["G3"]:
        if att is None or att not in s.net or att.kind != "Abort" or att.payload != t or not att.finalised:
            return False
    elif s.clock <= t.dl:
        return False
    if s.mode == "lock" and t.src == HOME_CHAIN:
        s.bal[HOME_CHAIN][bridge_acc(HOME_CHAIN)] -= t.amt
    s.bal[t.src][t.frm] += t.amt
    s.log[t.src].append(("Refund", t))
    s.sum_Rf += t.amt
    return True


def ext(s: MultiState, ch: str, h: str, amt: int, kind: str) -> bool:
    if s.mode == "lock" and ch != HOME_CHAIN:
        return False
    if amt <= 0:
        return False
    if kind == "redeem" and amt > s.bal[ch][h] - s.frz[ch][h]:
        return False
    if kind == "cancel" and amt > s.bal[ch][h]:
        return False
    n = s.ext_nonce[ch]
    s.ext_nonce[ch] += 1
    r = Extinction((ch, n), ch, n, h, amt, kind)
    pf = s.frz[ch][h]
    s.bal[ch][h] -= amt
    if s.frz[ch][h] > s.bal[ch][h]:
        s.frz[ch][h] = s.bal[ch][h]
    s.log[ch].append(("Ext", r, pf))
    s.sum_X += amt
    return True


def settle(s: MultiState, att: Attestation) -> bool:
    if att not in s.net or att.kind != "Ext":
        return False
    if s.guards["G4"] and not att.finalised:
        return False
    r: Extinction = att.payload  # type: ignore[assignment]
    if r in s.settled:
        return False
    s.settled.add(r)
    s.sum_R += r.amt
    return True


def finalise(s: MultiState, c: str) -> bool:
    if s.fin[c] >= len(s.log[c]):
        return False
    s.fin[c] += 1
    return True


def reorg_step(s: MultiState, c: str) -> bool:
    if len(s.log[c]) <= s.fin[c]:
        return False
    ev = s.log[c].pop()
    tag = ev[0]
    if tag == "Mint":
        _, alpha, h, amt = ev
        s.bal[c][h] -= amt
        s.used[c].remove(alpha)
        s.sum_M -= amt
    elif tag == "Xfer":
        _, frm, to, amt = ev
        s.bal[c][frm] += amt
        s.bal[c][to] -= amt
    elif tag == "Freeze":
        _, h, amt = ev
        s.frz[c][h] -= amt
    elif tag == "Unfreeze":
        _, h, amt = ev
        s.frz[c][h] += amt
    elif tag == "Force":
        _, frm, to, amt, pf = ev
        s.bal[c][frm] += amt
        s.bal[c][to] -= amt
        if frm in HOLDERS:
            s.frz[c][frm] = pf
    elif tag == "Recover":
        _, frm, to, b, f = ev
        s.bal[c][frm] = b
        s.bal[c][to] -= b
        s.frz[c][frm] = f
        s.frz[c][to] -= f
    elif tag == "Debit":
        t: Transfer = ev[1]
        s.bal[c][t.frm] += t.amt
        if s.mode == "lock" and c == HOME_CHAIN:
            s.bal[HOME_CHAIN][bridge_acc(HOME_CHAIN)] -= t.amt
        s.nonce[c] = t.n
        s.sum_D -= t.amt
    elif tag == "Credit":
        t = ev[1]
        s.bal[c][t.to] -= t.amt
        if s.mode == "lock" and c == HOME_CHAIN:
            s.bal[HOME_CHAIN][bridge_acc(HOME_CHAIN)] += t.amt
        s.proc[c].pop(t.tid)
        s.sum_C -= t.amt
    elif tag == "Abort":
        s.proc[c].pop(ev[1].tid)
    elif tag == "Refund":
        t = ev[1]
        s.bal[c][t.frm] -= t.amt
        if s.mode == "lock" and c == HOME_CHAIN:
            s.bal[HOME_CHAIN][bridge_acc(HOME_CHAIN)] += t.amt
        s.sum_Rf -= t.amt
    elif tag == "Ext":
        r: Extinction = ev[1]
        s.bal[c][r.hold] += r.amt
        s.frz[c][r.hold] = ev[2]
        s.ext_nonce[c] = r.n
        s.sum_X -= r.amt
    return True


def attest(s: MultiState, c: str, idx: int, finalised: bool) -> bool:
    if finalised and idx >= s.fin[c]:
        return False
    if not finalised and idx < s.fin[c]:
        return False
    if idx >= len(s.log[c]):
        return False
    ev = s.log[c][idx]
    if ev[0] not in ("Debit", "Abort", "Ext"):
        return False
    s.net.add(Attestation(ev[0], c, ev[1], finalised))
    return True


def run_multi_campaign(mode: str, amounts: tuple[int, ...], n_runs: int = 60, n_steps: int = 120, seed: int = 42) -> int:
    rng = random.Random(seed + (10 if mode == "lock" else 0))
    G8_all = {f"G{i}": True for i in range(1, 9)}
    iss_chains = CHAINS if mode == "burn" else (HOME_CHAIN,)
    total_ok = 0
    for run in range(n_runs):
        s = MultiState(mode=mode, issuance_chains=iss_chains, guards=G8_all)
        check_multi_invariants(s)
        aseq = 0
        for _ in range(n_steps):
            act = rng.choice([
                "elig", "issue", "mint", "xfer", "freeze", "unfreeze", "force", "recover",
                "debit", "credit", "abort", "refund", "ext", "settle",
                "finalise", "reorg", "attest_final", "attest_tent", "tick",
            ])
            ok = False
            if act == "elig":
                ok = set_eligible(s, rng.choice(CHAINS), rng.choice(HOLDERS), rng.choice([True, False]))
            elif act == "issue":
                alpha = f"m-{run}-{aseq}"
                aseq += 1
                ok = issue_auth(s, alpha, rng.choice(iss_chains), rng.choice(amounts))
            elif act == "mint":
                all_used = set().union(*s.used.values())
                unminted = [a for a in s.auth if a not in all_used]
                if unminted:
                    a = rng.choice(unminted)
                    ch, amt = s.auth[a]
                    ok = mint(s, a, ch, rng.choice(HOLDERS), amt)
            elif act == "xfer":
                c = rng.choice(CHAINS)
                f, t = rng.choice(HOLDERS), rng.choice(HOLDERS)
                avail = s.bal[c][f] - s.frz[c][f]
                cands = [x for x in amounts if x <= avail]
                if cands:
                    ok = xfer(s, c, f, t, rng.choice(cands))
            elif act == "freeze":
                c, h = rng.choice(CHAINS), rng.choice(HOLDERS)
                room = s.bal[c][h] - s.frz[c][h]
                cands = [x for x in amounts if x <= room]
                if cands:
                    ok = freeze(s, c, h, rng.choice(cands))
            elif act == "unfreeze":
                c, h = rng.choice(CHAINS), rng.choice(HOLDERS)
                cands = [x for x in amounts if x <= s.frz[c][h]]
                if cands:
                    ok = unfreeze(s, c, h, rng.choice(cands))
            elif act == "force":
                c = rng.choice(CHAINS)
                f, t = rng.choice(HOLDERS), rng.choice(HOLDERS)
                cands = [x for x in amounts if x <= s.bal[c][f]]
                if cands:
                    ok = force(s, c, f, t, rng.choice(cands))
            elif act == "recover":
                c = rng.choice(CHAINS)
                f, t = rng.sample(HOLDERS, 2)
                ok = recover(s, c, f, t)
            elif act == "debit":
                src, dst = rng.sample(CHAINS, 2)
                f, t = rng.choice(HOLDERS), rng.choice(HOLDERS)
                avail = s.bal[src][f] - s.frz[src][f]
                cands = [x for x in amounts if x <= avail]
                if cands:
                    ok = debit(s, src, dst, f, t, rng.choice(cands), s.clock + rng.randint(5, 30))
            elif act == "credit":
                cands = [att for att in s.net if att.kind == "Debit"]
                if cands:
                    ok = credit(s, rng.choice(cands))
            elif act == "abort":
                cands = [att for att in s.net if att.kind == "Debit" and att.finalised]
                if cands:
                    ok = abort(s, rng.choice(cands))
            elif act == "refund":
                debs = [ev[1] for c in CHAINS for ev in s.log[c] if ev[0] == "Debit"]
                aborts = [att for att in s.net if att.kind == "Abort" and att.finalised]
                if debs and aborts:
                    t = rng.choice(debs)
                    match = [a for a in aborts if a.payload == t]
                    if match:
                        ok = refund(s, t, match[0])
            elif act == "ext":
                c = HOME_CHAIN if mode == "lock" else rng.choice(CHAINS)
                h = rng.choice(HOLDERS)
                kind = rng.choice(["redeem", "cancel"])
                cap = (s.bal[c][h] - s.frz[c][h]) if kind == "redeem" else s.bal[c][h]
                cands = [x for x in amounts if x <= cap]
                if cands:
                    ok = ext(s, c, h, rng.choice(cands), kind)
            elif act == "settle":
                cands = [att for att in s.net if att.kind == "Ext"]
                if cands:
                    ok = settle(s, rng.choice(cands))
            elif act == "finalise":
                ok = finalise(s, rng.choice(CHAINS))
            elif act == "reorg":
                ok = reorg_step(s, rng.choice(CHAINS))
            elif act == "attest_final":
                c = rng.choice(CHAINS)
                if s.fin[c] > 0:
                    ok = attest(s, c, rng.randrange(0, s.fin[c]), True)
            elif act == "attest_tent":
                c = rng.choice(CHAINS)
                if len(s.log[c]) > s.fin[c]:
                    ok = attest(s, c, rng.randrange(s.fin[c], len(s.log[c])), False)
            elif act == "tick":
                s.clock += rng.randint(5, 30)
                ok = True

            if ok:
                total_ok += 1
                check_multi_invariants(s)
    return total_ok


def verify_CE8_and_D8_paths() -> None:
    # 1. CE8: without G8, multi-chain native issuance allows cross-chain double-minting of alpha
    no_G8 = {**{f"G{i}": True for i in range(1, 8)}, "G8": False}
    s_ce8 = MultiState(mode="burn", issuance_chains=CHAINS, guards=copy.deepcopy(no_G8))
    assert issue_auth(s_ce8, "alpha-1", "A", 2)
    assert mint(s_ce8, "alpha-1", "A", "h1", 2)
    assert mint(s_ce8, "alpha-1", "C", "h2", 2)  # local used["C"] empty -> double-mint!
    acc = compute_accounting(s_ce8)
    assert acc["Out"] == 4 and acc["E"] == 2 and acc["Out"] > acc["E"]

    # With G8 enabled, the second mint on C is rejected
    G8_all = {f"G{i}": True for i in range(1, 9)}
    s_safe = MultiState(mode="burn", issuance_chains=CHAINS, guards=copy.deepcopy(G8_all))
    assert issue_auth(s_safe, "alpha-1", "A", 2)
    assert mint(s_safe, "alpha-1", "A", "h1", 2)
    assert not mint(s_safe, "alpha-1", "C", "h2", 2)
    check_multi_invariants(s_safe)

    # 2. D8: ineligible recipient on C blocks Credit; transfer recovers via Abort + Refund
    #    even after sender h1 also becomes ineligible on B (Refund omits eligibility).
    s_d8 = MultiState(mode="lock", issuance_chains=(HOME_CHAIN,), guards=copy.deepcopy(G8_all))
    assert issue_auth(s_d8, "a1", "A", 2)
    assert mint(s_d8, "a1", "A", "h1", 2)
    assert debit(s_d8, "A", "B", "h1", "h2", 2, 100)
    assert finalise(s_d8, "A") and finalise(s_d8, "A")
    assert attest(s_d8, "A", 1, True)
    att_ab = [a for a in s_d8.net if a.kind == "Debit"][0]
    assert credit(s_d8, att_ab)
    # Hub-and-spoke / direct B -> C transfer with non-unit amount 2
    assert debit(s_d8, "B", "C", "h2", "h3", 2, 200)
    assert finalise(s_d8, "B") and finalise(s_d8, "B")
    assert attest(s_d8, "B", 1, True)
    att_bc = [a for a in s_d8.net if a.kind == "Debit" and a.src == "B"][0]
    # h3 becomes ineligible on C, h2 becomes ineligible on B
    assert set_eligible(s_d8, "C", "h3", False)
    assert set_eligible(s_d8, "B", "h2", False)
    assert not credit(s_d8, att_bc)  # blocked by D8 eligibility
    s_d8.clock = 201
    assert abort(s_d8, att_bc)
    assert finalise(s_d8, "C")
    assert attest(s_d8, "C", 0, True)
    att_abort = [a for a in s_d8.net if a.kind == "Abort"][0]
    assert refund(s_d8, att_bc.payload, att_abort)  # Refund succeeds despite h2 ineligible on B
    check_multi_invariants(s_d8)


if __name__ == "__main__":
    burn_d9 = run_multi_campaign("burn", AMOUNTS_D9)
    lock_d9 = run_multi_campaign("lock", AMOUNTS_D9)
    burn_gen = run_multi_campaign("burn", (1, 2, 5, 13, 50))
    lock_gen = run_multi_campaign("lock", (1, 2, 5, 13, 50))
    verify_CE8_and_D8_paths()
    print(f"PASS: N=3 chains multi-issuance D8/D9/G8 verified "
          f"(burn_d9={burn_d9}, lock_d9={lock_d9}, burn_gen={burn_gen}, lock_gen={lock_gen} steps, CE8 & D8 paths OK).")
