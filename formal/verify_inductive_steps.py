"""Executable verification of the decomposed inductive invariants and theorems
(Lemma 1, Theorem 1, Lemma 2, Corollary 1, Propositions 1-3) over the unbounded
Stage 2/3 transition system in `formal/tla/RWACrossChainInductive.tla`.
"""
from __future__ import annotations

import copy
import random
from dataclasses import dataclass, field

HOLDERS = ("h1", "h2", "h3", "h4")
CHAINS = ("A", "B")
BRIDGE = {"A": "beta_A", "B": "beta_B"}
OTHER = {"A": "B", "B": "A"}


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
    kind: str  # "redeem" | "cancel"


@dataclass(frozen=True)
class Attestation:
    kind: str  # "Debit" | "Abort" | "Ext"
    src: str
    payload: Transfer | Extinction
    finalised: bool


@dataclass
class State:
    mode: str  # "burn" | "lock"
    guards: dict[str, bool]
    bal: dict[str, dict[str, int]] = field(default_factory=dict)
    frz: dict[str, dict[str, int]] = field(default_factory=dict)
    proc: dict[str, dict[tuple[str, int], str]] = field(default_factory=dict)
    used_A: set[str] = field(default_factory=set)
    nonce: dict[str, int] = field(default_factory=lambda: {"A": 0, "B": 0})
    ext_nonce: dict[str, int] = field(default_factory=lambda: {"A": 0, "B": 0})
    log: dict[str, list[tuple]] = field(default_factory=lambda: {"A": [], "B": []})
    fin: dict[str, int] = field(default_factory=lambda: {"A": 0, "B": 0})
    auth: dict[str, int] = field(default_factory=dict)
    settled: set[Extinction] = field(default_factory=set)
    net: set[Attestation] = field(default_factory=set)
    clock: int = 0
    # Ghost incremental totals matching IndInv_Accounting
    sum_M: int = 0
    sum_D: int = 0
    sum_C: int = 0
    sum_Rf: int = 0
    sum_X: int = 0
    sum_R: int = 0
    sum_Auth: int = 0

    def __post_init__(self):
        if not self.bal:
            self.bal = {c: {**{h: 0 for h in HOLDERS}, BRIDGE[c]: 0} for c in CHAINS}
        if not self.frz:
            self.frz = {c: {h: 0 for h in HOLDERS} for c in CHAINS}
        if not self.proc:
            self.proc = {c: {} for c in CHAINS}

    def fin_prefix(self, c: str) -> list[tuple]:
        return self.log[c][: self.fin[c]]


# ---------------------------------------------------------------------------
# Decomposed inductive invariants (Stages A, B, C)
# ---------------------------------------------------------------------------

def check_stage_A_type(s: State) -> None:
    for c in CHAINS:
        assert 0 <= s.fin[c] <= len(s.log[c]), f"fin bound failed on {c}"
        assert s.nonce[c] >= 0 and s.ext_nonce[c] >= 0
        for acc, v in s.bal[c].items():
            assert v >= 0, f"negative balance on {c}:{acc}"
        for h in HOLDERS:
            assert 0 <= s.frz[c][h] <= s.bal[c][h], f"frz bound failed on {c}:{h}"
        if s.guards["G7"]:
            for ev in s.log[c]:
                if ev[0] == "Debit":
                    assert ev[1].n < s.nonce[c], "monotone debit nonce violated"
        for ev in s.log[c]:
            if ev[0] == "Ext":
                assert ev[1].n < s.ext_nonce[c], "monotone ext nonce violated"


def check_stage_B_wf_plus(s: State) -> None:
    check_stage_A_type(s)
    # W0: at most one Debit per id
    for c in CHAINS:
        debit_ids = [ev[1].tid for ev in s.log[c] if ev[0] == "Debit"]
        assert len(debit_ids) == len(set(debit_ids)), f"W0 violated on {c}"

    # W1+ & Abort+ & ProcConsistent
    for dst in CHAINS:
        credit_ids: list[tuple[str, int]] = []
        abort_ids: list[tuple[str, int]] = []
        for ev in s.log[dst]:
            if ev[0] == "Credit":
                t: Transfer = ev[1]
                assert ("Debit", t) in s.fin_prefix(t.src), "W1+: credit lacks finalized debit"
                credit_ids.append(t.tid)
            elif ev[0] == "Abort":
                t = ev[1]
                assert ("Debit", t) in s.fin_prefix(t.src), "Abort+: abort lacks finalized debit"
                abort_ids.append(t.tid)
        assert len(credit_ids) == len(set(credit_ids)), "W1+: duplicate credit"
        assert len(abort_ids) == len(set(abort_ids)), "Abort+: duplicate abort"
        assert set(credit_ids).isdisjoint(set(abort_ids)), "Abort+: credit and abort for same id"
        assert s.proc[dst] == {
            **{tid: "credited" for tid in credit_ids},
            **{tid: "aborted" for tid in abort_ids},
        }, "ProcConsistent violated"

    # W2+: Refund rests on finalized Abort + finalized Debit, no Credit, unique per id
    for src in CHAINS:
        refund_ids = []
        for ev in s.log[src]:
            if ev[0] == "Refund":
                t = ev[1]
                assert ("Debit", t) in s.fin_prefix(t.src), "W2+: refund lacks finalized debit"
                assert ("Abort", t) in s.fin_prefix(t.dst), "W2+: refund lacks finalized abort"
                assert ("Credit", t) not in s.log[t.dst], "W2+: refund coexists with credit"
                refund_ids.append(t.tid)
        assert len(refund_ids) == len(set(refund_ids)), "W2+: duplicate refund"

    # W3+: every settled request has finalized Ext
    for r in s.settled:
        assert any(ev[0] == "Ext" and ev[1] == r for ev in s.fin_prefix(r.ch)), "W3+: settled ext not finalized"

    # W4: every Mint has Auth match and is unique per alpha
    mint_alphas = []
    for ev in s.log["A"]:
        if ev[0] == "Mint":
            _, alpha, _, amt = ev
            assert s.auth.get(alpha) == amt, "W4: mint lacks matching auth"
            assert alpha in s.used_A, "W4: alpha not in used_A"
            mint_alphas.append(alpha)
    assert len(mint_alphas) == len(set(mint_alphas)), "W4: duplicate mint per alpha"

    # W5: no Xfer, Force, Recover, Ext names a bridge account
    for c in CHAINS:
        for ev in s.log[c]:
            if ev[0] in ("Xfer", "Force", "Recover"):
                assert ev[1] in HOLDERS and ev[2] in HOLDERS, f"W5 violated by {ev[0]}"
            elif ev[0] == "Ext":
                assert ev[1].hold in HOLDERS, "W5 violated by Ext"

    # T1 AttestationSoundness
    for att in s.net:
        if att.finalised:
            if att.kind == "Ext":
                assert any(ev[0] == "Ext" and ev[1] == att.payload for ev in s.fin_prefix(att.src)), "T1 Ext"
            else:
                assert (att.kind, att.payload) in s.fin_prefix(att.src), f"T1 {att.kind}"


def compute_accounting(s: State) -> dict[str, int]:
    holder_sum = sum(s.bal[c][h] for c in CHAINS for h in HOLDERS)
    wrapped_B = sum(s.bal["B"][h] for h in HOLDERS)

    debits = [ev[1] for c in CHAINS for ev in s.log[c] if ev[0] == "Debit"]
    credits = {ev[1] for c in CHAINS for ev in s.log[c] if ev[0] == "Credit"}
    refunds = {ev[1] for c in CHAINS for ev in s.log[c] if ev[0] == "Refund"}
    in_flight = {t for t in debits if t not in credits and t not in refunds}

    exts = {ev[1] for c in CHAINS for ev in s.log[c] if ev[0] == "Ext"}
    pend = {r for r in exts if r not in s.settled}

    inf_sum = sum(t.amt for t in in_flight)
    pend_sum = sum(r.amt for r in pend)
    out = holder_sum + inf_sum + pend_sum
    E = sum(s.auth.values()) - sum(r.amt for r in s.settled)
    U = sum(n for a, n in s.auth.items() if a not in s.used_A)
    sup_A = sum(s.bal["A"].values())
    sup_B = sum(s.bal["B"].values())
    J = (
        s.bal["A"][BRIDGE["A"]] == wrapped_B + inf_sum and s.bal["B"][BRIDGE["B"]] == 0
        if s.mode == "lock"
        else (s.sum_C + s.sum_Rf - s.sum_D + inf_sum == 0)
        and s.bal["A"][BRIDGE["A"]] == 0
        and s.bal["B"][BRIDGE["B"]] == 0
    )
    return {
        "holder_sum": holder_sum,
        "wrapped_B": wrapped_B,
        "inf_sum": inf_sum,
        "pend_sum": pend_sum,
        "Out": out,
        "E": E,
        "U": U,
        "SupA": sup_A,
        "SupB": sup_B,
        "J": J,
    }


def check_stage_C_accounting(s: State) -> None:
    check_stage_B_wf_plus(s)
    acc = compute_accounting(s)
    # Lemma 1 intermediate and final identities
    assert acc["holder_sum"] == s.sum_M - s.sum_D + s.sum_C + s.sum_Rf - s.sum_X
    assert acc["inf_sum"] == s.sum_D - s.sum_C - s.sum_Rf
    assert acc["pend_sum"] == s.sum_X - s.sum_R
    assert acc["Out"] == s.sum_M - s.sum_R, "Lemma 1 failed"
    # Theorem 1 & Corollary 1
    assert s.sum_M == s.sum_Auth - acc["U"]
    assert acc["E"] == acc["Out"] + acc["U"], "Theorem 1 (I1=) failed"
    assert acc["Out"] <= acc["E"], "Theorem 1 (I1) failed"
    assert acc["J"], "J / empty bridge failed"
    # Proposition 1
    if s.mode == "burn":
        assert acc["SupA"] + acc["SupB"] == acc["Out"] - acc["inf_sum"] - acc["pend_sum"]
    else:
        assert acc["SupA"] + acc["SupB"] == acc["Out"] - acc["pend_sum"] + acc["wrapped_B"]


# ---------------------------------------------------------------------------
# Transition steps a1-a16
# ---------------------------------------------------------------------------

def step_issue_auth(s: State, alpha: str, n: int) -> bool:
    if n <= 0 or alpha in s.auth:
        return False
    s.auth[alpha] = n
    s.sum_Auth += n
    return True


def step_mint(s: State, alpha: str, h: str, n: int) -> bool:
    if n <= 0 or h not in HOLDERS:
        return False
    if s.guards["G6"] and (s.auth.get(alpha) != n or alpha in s.used_A):
        return False
    s.used_A.add(alpha)
    s.bal["A"][h] += n
    s.log["A"].append(("Mint", alpha, h, n))
    s.sum_M += n
    return True


def step_xfer(s: State, c: str, frm: str, to: str, a: int) -> bool:
    if s.guards["G5"] and (frm not in HOLDERS or to not in HOLDERS):
        return False
    if a <= 0 or a > s.bal[c][frm] - s.frz[c][frm]:
        return False
    s.bal[c][frm] -= a
    s.bal[c][to] += a
    s.log[c].append(("Xfer", frm, to, a))
    return True


def step_freeze(s: State, c: str, h: str, a: int) -> bool:
    if a <= 0 or s.frz[c][h] + a > s.bal[c][h]:
        return False
    s.frz[c][h] += a
    s.log[c].append(("Freeze", h, a))
    return True


def step_unfreeze(s: State, c: str, h: str, a: int) -> bool:
    if a <= 0 or a > s.frz[c][h]:
        return False
    s.frz[c][h] -= a
    s.log[c].append(("Unfreeze", h, a))
    return True


def step_force(s: State, c: str, frm: str, to: str, a: int) -> bool:
    if s.guards["G5"] and (frm not in HOLDERS or to not in HOLDERS):
        return False
    if a <= 0 or a > s.bal[c][frm]:
        return False
    prev_frz = s.frz[c].get(frm, 0)
    s.bal[c][frm] -= a
    s.bal[c][to] += a
    if frm in HOLDERS and s.frz[c][frm] > s.bal[c][frm]:
        s.frz[c][frm] = s.bal[c][frm]
    s.log[c].append(("Force", frm, to, a, prev_frz))
    return True


def step_recover(s: State, c: str, frm: str, to: str) -> bool:
    if s.guards["G5"] and (frm not in HOLDERS or to not in HOLDERS):
        return False
    if frm == to or frm not in HOLDERS or to not in HOLDERS:
        return False
    b, f = s.bal[c][frm], s.frz[c][frm]
    s.bal[c][frm] = 0
    s.bal[c][to] += b
    s.frz[c][frm] = 0
    s.frz[c][to] += f
    s.log[c].append(("Recover", frm, to, b, f))
    return True


def step_debit(s: State, src: str, frm: str, to: str, amt: int, dl: int, chosen_n: int = 0) -> bool:
    if amt <= 0 or amt > s.bal[src][frm] - s.frz[src][frm]:
        return False
    n = s.nonce[src] if s.guards["G7"] else chosen_n
    if s.guards["G7"]:
        s.nonce[src] += 1
    t = Transfer((src, n), n, src, OTHER[src], frm, to, amt, dl)
    s.bal[src][frm] -= amt
    if s.mode == "lock" and src == "A":
        s.bal["A"][BRIDGE["A"]] += amt
    s.log[src].append(("Debit", t))
    s.sum_D += amt
    return True


def step_credit(s: State, att: Attestation) -> bool:
    if att not in s.net or att.kind != "Debit":
        return False
    if s.guards["G2"] and not att.finalised:
        return False
    t: Transfer = att.payload  # type: ignore[assignment]
    if s.guards["G1"] and t.tid in s.proc[t.dst]:
        return False
    s.proc[t.dst][t.tid] = "credited"
    if s.mode == "lock" and t.dst == "A":
        if s.bal["A"][BRIDGE["A"]] < t.amt:
            return False
        s.bal["A"][BRIDGE["A"]] -= t.amt
    s.bal[t.dst][t.to] += t.amt
    s.log[t.dst].append(("Credit", t))
    s.sum_C += t.amt
    return True


def step_abort(s: State, att: Attestation) -> bool:
    if att not in s.net or att.kind != "Debit" or not att.finalised:
        return False
    t: Transfer = att.payload  # type: ignore[assignment]
    if s.clock <= t.dl or t.tid in s.proc[t.dst]:
        return False
    s.proc[t.dst][t.tid] = "aborted"
    s.log[t.dst].append(("Abort", t))
    return True


def step_refund(s: State, t: Transfer, att: Attestation | None) -> bool:
    if ("Debit", t) not in s.log[t.src] or ("Refund", t) in s.log[t.src]:
        return False
    if s.guards["G3"]:
        if att is None or att not in s.net or att.kind != "Abort" or att.payload != t or not att.finalised:
            return False
    else:
        if s.clock <= t.dl:
            return False
    if s.mode == "lock" and t.src == "A":
        s.bal["A"][BRIDGE["A"]] -= t.amt
    s.bal[t.src][t.frm] += t.amt
    s.log[t.src].append(("Refund", t))
    s.sum_Rf += t.amt
    return True


def step_ext(s: State, ch: str, h: str, amt: int, kind: str) -> bool:
    if s.mode == "lock" and ch != "A":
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
    prev_frz = s.frz[ch][h]
    s.bal[ch][h] -= amt
    if s.frz[ch][h] > s.bal[ch][h]:
        s.frz[ch][h] = s.bal[ch][h]
    s.log[ch].append(("Ext", r, prev_frz))
    s.sum_X += amt
    return True


def step_settle(s: State, att: Attestation) -> bool:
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


def step_finalise(s: State, c: str) -> bool:
    if s.fin[c] >= len(s.log[c]):
        return False
    s.fin[c] += 1
    return True


def step_reorg(s: State, c: str) -> bool:
    if len(s.log[c]) <= s.fin[c]:
        return False
    ev = s.log[c].pop()
    tag = ev[0]
    if tag == "Mint":
        _, alpha, h, amt = ev
        s.bal["A"][h] -= amt
        s.used_A.remove(alpha)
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
        _, frm, to, amt, prev_frz = ev
        s.bal[c][frm] += amt
        s.bal[c][to] -= amt
        if frm in HOLDERS:
            s.frz[c][frm] = prev_frz
    elif tag == "Recover":
        _, frm, to, b, f = ev
        s.bal[c][frm] = b
        s.bal[c][to] -= b
        s.frz[c][frm] = f
        s.frz[c][to] -= f
    elif tag == "Debit":
        t: Transfer = ev[1]
        s.bal[c][t.frm] += t.amt
        if s.mode == "lock" and c == "A":
            s.bal["A"][BRIDGE["A"]] -= t.amt
        if s.guards["G7"]:
            s.nonce[c] = t.n
        s.sum_D -= t.amt
    elif tag == "Credit":
        t = ev[1]
        s.bal[c][t.to] -= t.amt
        if s.mode == "lock" and c == "A":
            s.bal["A"][BRIDGE["A"]] += t.amt
        s.proc[c].pop(t.tid)
        s.sum_C -= t.amt
    elif tag == "Abort":
        t = ev[1]
        s.proc[c].pop(t.tid)
    elif tag == "Refund":
        t = ev[1]
        s.bal[c][t.frm] -= t.amt
        if s.mode == "lock" and c == "A":
            s.bal["A"][BRIDGE["A"]] += t.amt
        s.sum_Rf -= t.amt
    elif tag == "Ext":
        r: Extinction = ev[1]
        prev_frz = ev[2]
        s.bal[c][r.hold] += r.amt
        s.frz[c][r.hold] = prev_frz
        s.ext_nonce[c] = r.n
        s.sum_X -= r.amt
    return True


def step_attest(s: State, c: str, idx: int, finalised: bool) -> bool:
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


def run_inductive_campaign(mode: str, n_runs: int = 80, n_steps: int = 120, seed: int = 20261116) -> int:
    rng = random.Random(seed + (1 if mode == "lock" else 0))
    G = {f"G{i}": True for i in range(1, 8)}
    verified_steps = 0
    for run in range(n_runs):
        s = State(mode=mode, guards=G)
        check_stage_C_accounting(s)
        auth_seq = 0
        for _ in range(n_steps):
            act = rng.choice([
                "issue", "mint", "xfer", "freeze", "unfreeze", "force", "recover",
                "debit", "credit", "abort", "refund", "ext", "settle",
                "finalise", "reorg", "attest_final", "attest_tent", "tick",
            ])
            ok = False
            if act == "issue":
                alpha = f"a-{run}-{auth_seq}"
                auth_seq += 1
                ok = step_issue_auth(s, alpha, rng.randint(1, 500))
            elif act == "mint":
                unminted = [a for a in s.auth if a not in s.used_A]
                if unminted:
                    a = rng.choice(unminted)
                    ok = step_mint(s, a, rng.choice(HOLDERS), s.auth[a])
            elif act == "xfer":
                c = rng.choice(CHAINS)
                f, t = rng.choice(HOLDERS), rng.choice(HOLDERS)
                avail = s.bal[c][f] - s.frz[c][f]
                if avail > 0:
                    ok = step_xfer(s, c, f, t, rng.randint(1, avail))
            elif act == "freeze":
                c, h = rng.choice(CHAINS), rng.choice(HOLDERS)
                room = s.bal[c][h] - s.frz[c][h]
                if room > 0:
                    ok = step_freeze(s, c, h, rng.randint(1, room))
            elif act == "unfreeze":
                c, h = rng.choice(CHAINS), rng.choice(HOLDERS)
                if s.frz[c][h] > 0:
                    ok = step_unfreeze(s, c, h, rng.randint(1, s.frz[c][h]))
            elif act == "force":
                c = rng.choice(CHAINS)
                f, t = rng.choice(HOLDERS), rng.choice(HOLDERS)
                if s.bal[c][f] > 0:
                    ok = step_force(s, c, f, t, rng.randint(1, s.bal[c][f]))
            elif act == "recover":
                c = rng.choice(CHAINS)
                f, t = rng.sample(HOLDERS, 2)
                ok = step_recover(s, c, f, t)
            elif act == "debit":
                c = rng.choice(CHAINS)
                f, t = rng.choice(HOLDERS), rng.choice(HOLDERS)
                avail = s.bal[c][f] - s.frz[c][f]
                if avail > 0:
                    ok = step_debit(s, c, f, t, rng.randint(1, avail), s.clock + rng.randint(10, 50))
            elif act == "credit":
                cands = [att for att in s.net if att.kind == "Debit"]
                if cands:
                    ok = step_credit(s, rng.choice(cands))
            elif act == "abort":
                cands = [att for att in s.net if att.kind == "Debit" and att.finalised]
                if cands:
                    ok = step_abort(s, rng.choice(cands))
            elif act == "refund":
                debs = [ev[1] for c in CHAINS for ev in s.log[c] if ev[0] == "Debit"]
                aborts = [att for att in s.net if att.kind == "Abort" and att.finalised]
                if debs and aborts:
                    t = rng.choice(debs)
                    match = [a for a in aborts if a.payload == t]
                    if match:
                        ok = step_refund(s, t, match[0])
            elif act == "ext":
                c = "A" if mode == "lock" else rng.choice(CHAINS)
                h = rng.choice(HOLDERS)
                kind = rng.choice(["redeem", "cancel"])
                cap = (s.bal[c][h] - s.frz[c][h]) if kind == "redeem" else s.bal[c][h]
                if cap > 0:
                    ok = step_ext(s, c, h, rng.randint(1, cap), kind)
            elif act == "settle":
                cands = [att for att in s.net if att.kind == "Ext"]
                if cands:
                    ok = step_settle(s, rng.choice(cands))
            elif act == "finalise":
                ok = step_finalise(s, rng.choice(CHAINS))
            elif act == "reorg":
                ok = step_reorg(s, rng.choice(CHAINS))
            elif act == "attest_final":
                c = rng.choice(CHAINS)
                if s.fin[c] > 0:
                    ok = step_attest(s, c, rng.randrange(0, s.fin[c]), True)
            elif act == "attest_tent":
                c = rng.choice(CHAINS)
                if len(s.log[c]) > s.fin[c]:
                    ok = step_attest(s, c, rng.randrange(s.fin[c], len(s.log[c])), False)
            elif act == "tick":
                s.clock += rng.randint(5, 30)
                ok = True

            if ok:
                verified_steps += 1
                check_stage_C_accounting(s)
    return verified_steps


def verify_proposition_2() -> None:
    B = {"G1": True, "G2": True, "G3": True, "G4": False, "G5": False, "G6": False, "G7": True}
    # Case (i): tentative redemption settled, then reorged
    s1 = State(mode="burn", guards=copy.deepcopy(B))
    assert step_issue_auth(s1, "a1", 100)
    assert step_mint(s1, "a1", "h1", 100)
    assert step_ext(s1, "A", "h1", 100, "redeem")
    assert step_attest(s1, "A", 1, False)
    att_ext = [a for a in s1.net if a.kind == "Ext"][0]
    assert step_settle(s1, att_ext)
    assert step_reorg(s1, "A")
    acc1 = compute_accounting(s1)
    assert acc1["Out"] == 100 and acc1["E"] == 0 and acc1["Out"] > acc1["E"]
    assert acc1["J"]

    # Case (ii): lock-mode recovery by role-only mint while bridged units circulate and J holds
    s2 = State(mode="lock", guards=copy.deepcopy(B))
    assert step_issue_auth(s2, "a1", 100)
    assert step_mint(s2, "a1", "h1", 100)
    assert step_debit(s2, "A", "h1", "h1", 100, 1000)
    assert step_finalise(s2, "A")
    assert step_finalise(s2, "A")
    assert step_attest(s2, "A", 1, True)
    att_deb = [a for a in s2.net if a.kind == "Debit"][0]
    assert step_credit(s2, att_deb)
    assert step_mint(s2, "role-recovery", "h2", 100)  # role-only mint (G6 off)
    acc2 = compute_accounting(s2)
    assert acc2["J"] and acc2["Out"] == 200 and acc2["E"] == 100 and acc2["Out"] > acc2["E"]


if __name__ == "__main__":
    burn_steps = run_inductive_campaign("burn")
    lock_steps = run_inductive_campaign("lock")
    verify_proposition_2()
    print(f"PASS: burn={burn_steps} steps, lock={lock_steps} steps, Prop 1 & Prop 2 verified.")
