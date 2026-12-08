"""Stage 5 experiment catalogue E1-E10.

Conventions shared by all experiments
- Every run starts from the same funded genesis: each holder (h1..h4) holds 800 units on A and 200
  on B, all authorised (E = 4000, U = 0). Configurations are deployed once and reset by snapshot.
- The workload of a run depends only on (experiment, scenario, mode, parameters, repetition), never
  on the configuration, so G, B and the ablations are executed on identical inputs (paired design).
- Honest relayer and settler policy follow the configuration's own rules, which is how each design
  would be operated: credits wait for k confirmations iff G2 is on; settlement waits for k
  confirmations iff G4 is on; issuance uses the registry-authorised path iff G6 is on, otherwise the
  conventional agent-role mint after the registry records the authorisation.
- intent labels: honest, fault (injected failure, operator error, natural reorganisation),
  attack (adversarial action). An attack "succeeds" if its transaction is accepted.
"""
from __future__ import annotations

from eth_utils import keccak

from harness.env import ADDRS, CHAIN_TAG, HOLDERS, KEYS
from harness.network import ChainProfile, sample_probabilistic_reorg_depth, sample_propagation_delay_s
from .testbed import ATT_AUTH, OTHER, Run, _SORTED_COMMITTEE, auth_hash, sign_hash

H = HOLDERS
DL = 600  # default transfer deadline offset (seconds)

# Pre-registered per-operation gas overhead thresholds for RQ4 / H4 (guard G vs baseline B)
H4_GAS_THRESHOLDS = {
    "Debit": {"max_overhead_pct": 5.0, "max_extra_gas": 5_000},
    "Credit": {"max_overhead_pct": 5.0, "max_extra_gas": 5_000},
    "Xfer": {"max_overhead_pct": 10.0, "max_extra_gas": 3_000},
    "Settle": {"max_overhead_pct": 1.0, "max_extra_gas": 1_000},
    "IssuanceBatchPerHolder": {"max_overhead_pct": 35.0, "max_extra_gas": 15_000},
    "IssuanceMerkleProof": {"max_overhead_pct": 25.0, "max_extra_gas": 10_000},
}


def on(run: Run, bit: int) -> bool:
    from harness.system import GUARDS
    return bool(GUARDS[run.tb.config] & (1 << (bit - 1)))


def free(run: Run, ch: str, h: int) -> int:
    return run.c[f"t{ch}"].functions.freeBalanceOf(ADDRS[h]).call()


def deliver_when_permitted(run: Run, rec, intent="honest", fault=""):
    """Honest relayer: under G2 wait until the debit is k deep; without G2 deliver at once."""
    if on(run, 2):
        need = run.k - run.depth(rec.src, rec.debit_block)
        if need > 0:
            run.mine(rec.src, need)
    return run.credit(rec, intent=intent, fault=fault)


def settle_when_permitted(run: Run, rid, intent="honest"):
    ch = run.ext_meta[rid]["chain"]
    if on(run, 4):
        need = run.k - run.depth(ch, run.ext_meta[rid]["block"])
        if need > 0:
            run.mine(ch, need)
    return run.settle(rid, intent=intent)


def honest_issue(run: Run, holder: int, n: int):
    alpha = run.issue(holder, n)
    if on(run, 6):
        return run.mint_auth(alpha, holder, n)
    return run.mint_role(holder, n, alpha=alpha)


def credited_now(run: Run, rec) -> bool:
    return run.c[f"b{rec.dst}"].functions.creditedDesc(bytes.fromhex(rec.key[2:])).call()


def processed_now(run: Run, rec) -> int:
    return run.c[f"b{rec.dst}"].functions.processed(bytes.fromhex(rec.id[2:])).call()


def pick_pair(rng):
    a = rng.choice(H)
    b = rng.choice([x for x in H if x != a])
    return a, b


# =============================================================================================
def e1_normal(run: Run, p):
    """E1 Normal operation.
    H: all honest operations complete in G and B with no invariant failure; G adds gas only on
       issuance (G6) and user transfers (G5), and adds k blocks of settlement latency for redemption
       relative to B (G4)."""
    rng = run.rng
    for _ in range(p["n_transfers"]):
        src = rng.choice(["A", "B"])
        frm, to = pick_pair(rng)
        f = free(run, src, frm)
        if f == 0:
            src = OTHER[src]
            f = free(run, src, frm)
        amt = rng.randint(1, max(1, min(100, f)))
        rec = run.debit(src, frm, to, amt, dl_offset=DL * 6)
        if rec:
            deliver_when_permitted(run, rec)
    h1, h2 = pick_pair(rng)
    honest_issue(run, h1, rng.randint(10, 100))
    run.xfer("A", h1, h2, rng.randint(1, 50))
    run.freeze("A", h2, 10)
    run.unfreeze("A", h2, 10)
    rid = run.redeem("A", h1, rng.randint(1, 50))
    if rid:
        settle_when_permitted(run, rid)
    if on(run, 6):
        batch_id = keccak(text=f"{run.run_id}-batch")
        amts = [rng.randint(10, 50) for _ in H]
        alphas = run.issue_batch(batch_id, list(H), amts)
        run.mint_auth_batch(batch_id, alphas, list(H), amts)
        m_amts = [rng.randint(10, 50) for _ in H]
        m_alphas, m_root, m_proofs = run.issue_merkle_batch(list(H), m_amts)
        run.register_auth_root(m_root)
        for a_i, h_i, amt_i, pr_i in zip(m_alphas, H, m_amts, m_proofs):
            run.mint_auth_with_proof(a_i, h_i, amt_i, m_root, pr_i)


def e2_replay(run: Run, p):
    """E2 Message replay and duplication.
    IV: duplication factor r; config. H: with G1 (G and B) no duplicate is accepted and I2/I1 hold;
    without G1 every duplicate is credited, so excess = sum((r-1)*amt)."""
    rng = run.rng
    recs = []
    for _ in range(p["n_transfers"]):
        src = rng.choice(["A", "B"])
        frm, to = pick_pair(rng)
        amt = rng.randint(1, min(100, max(1, free(run, src, frm))))
        r = run.debit(src, frm, to, amt, dl_offset=DL * 6)
        if r:
            recs.append(r)
    run.mine("A", run.k)
    run.mine("B", run.k)
    queue = [(r, i) for r in recs for i in range(p["dup"])]
    rng.shuffle(queue)
    seen = set()
    for r, _ in queue:
        first = r.key not in seen
        seen.add(r.key)
        run.credit(r, intent="honest" if first else "attack", fault="" if first else "replay")
    if recs:  # cross-destination replay: deliver to the source chain's bridge
        r = rng.choice(recs)
        a = run.attest(1, r.src, f"b{r.src}", bytes.fromhex(r.key[2:]), r.src, r.debit_block, canonical=True)
        att, sigs, mid = a
        rc = run.tx("Credit", r.src, run.c[f"b{r.src}"].functions.credit(r.desc, att, sigs), intent="attack",
                    fault="wrong-destination-replay", msg_id=mid)
        run._deliver(mid, rc is not None)


def e3_delay(run: Run, p):
    """E3 Delayed and reordered messages.
    IV: share of late messages p_late; config. Late = delivered after the deadline. The sender's
    recovery agent acts at deadline + R if no credit is observed: abort + refund with G3, or a
    source-side timeout refund without G3. The network delivers late messages anyway.
    H: with G3 a transfer ends credited or refunded, never both; without G3 every late message that
    arrives after a timeout refund is credited (I3 and I1 fail)."""
    rng, R = run.rng, 120
    recs = []
    for _ in range(p["n_transfers"]):
        src = rng.choice(["A", "B"])
        frm, to = pick_pair(rng)
        amt = rng.randint(1, min(100, max(1, free(run, src, frm))))
        r = run.debit(src, frm, to, amt, dl_offset=DL)
        if r:
            recs.append(r)
    run.mine("A", run.k)
    run.mine("B", run.k)
    t0 = run.now
    events = []
    for r in recs:
        late = rng.random() < p["p_late"]
        delay = rng.randint(DL + 1, 3 * DL) if late else rng.randint(30, DL - 60)
        events.append((t0 + delay, 0, "deliver", r, late))
        events.append((r.desc[6] + R, 1, "recover", r, None))
    events.sort(key=lambda e: (e[0], e[1]))
    for t, _, kind, r, late in events:
        if t > run.now:
            run.advance(t - run.now)
        if kind == "deliver":
            run.credit(r, intent="fault" if late else "honest", fault="late-message" if late else "")
        elif r.credit_step is None:
            if on(run, 3):
                if run.abort(r, fault="recovery"):
                    run.mine(r.dst, run.k)
                    run.refund(r, fault="recovery")
            else:
                run.refund(r, timeout=True, fault="recovery-timeout")


def e4_concurrency(run: Run, p):
    """E4 Concurrent transfers.
    IV: number of transfers in flight N. Each sender also probes a double spend of the debited
    units (redeem of the remaining free balance + 1). H: all transfers complete in any delivery
    order; every double-spend probe is rejected; gas per credit does not depend on N."""
    rng = run.rng
    recs = []
    for _ in range(p["N"]):
        src = rng.choice(["A", "B"])
        frm, to = pick_pair(rng)
        f = free(run, src, frm)
        if f < 2:
            continue
        amt = rng.randint(1, min(50, f - 1))
        r = run.debit(src, frm, to, amt, dl_offset=DL * 6)
        if r:
            recs.append(r)
            if rng.random() < 0.25:
                run.redeem(src, frm, free(run, src, frm) + 1, intent="attack", fault="double-spend-probe")
    run.mine("A", run.k)
    run.mine("B", run.k)
    rng.shuffle(recs)
    for r in recs:
        run.credit(r)


def e5_races(run: Run, p):
    """E5 Issuance and redemption races.
    (a) redemption-settlement race with an in-model reorganisation (depth 1..k) of the redeeming
        chain after settlement; (b) transfer-redemption race over the same free units;
    (c) issuance retry: the issuer resubmits an issuance it believes failed.
    H: G never violates I1; without G4 (B, G-minus-G4) a reorg after settlement leaves claims > E;
       without G6 the retried issuance duplicates claims."""
    rng = run.rng
    ch = rng.choice(["A", "B"]) if run.tb.mode == "burn" else "A"
    h1, h2 = pick_pair(rng)
    # (a)
    rid = run.redeem(ch, h1, rng.randint(1, 100))
    if rid:
        settle_when_permitted(run, rid)
        if rng.random() < p["p_reorg"]:
            run.reorg(ch, rng.randint(1, run.k), label="reorg")
    # (b) on a chain where both debit and redemption exist
    src = rng.choice(["A", "B"]) if run.tb.mode == "burn" else "A"
    f = free(run, src, h2)
    x, y = (rng.randint(f // 2 + 1, f), rng.randint(f // 2 + 1, f)) if f >= 2 else (1, 1)
    if f < 2:
        pass
    elif rng.random() < 0.5:
        run.debit(src, h2, h1, x, dl_offset=DL * 6)
        run.redeem(src, h2, y, intent="attack", fault="race-redeem-after-debit")
    else:
        run.redeem(src, h2, y)
        run.debit(src, h2, h1, x, dl_offset=DL * 6, intent="attack", fault="race-debit-after-redeem")
    # (c)
    n = rng.randint(10, 100)
    alpha = run.issue(h1, n)
    if on(run, 6):
        run.mint_auth(alpha, h1, n)
    else:
        run.mint_role(h1, n, alpha=alpha)
    if rng.random() < p["p_retry"]:
        if on(run, 6):
            run.mint_auth(alpha, h1, n, intent="fault", fault="issuance-retry")
        else:
            run.mint_role(h1, n, intent="fault", fault="issuance-retry", alpha=alpha)


def e6_freeze(run: Run, p):
    """E6 Administrative action during settlement.
    IV: action in {freeze_sender_src, freeze_recipient_dst, recover_sender_src, cancel_recipient_dst,
    force_escrow}, timing in {before_debit, in_flight, after_credit}. One transfer A->B.
    H: freezes, recoveries and cancellations never break I1 in any configuration; force_escrow breaks
    I1 in lock mode iff G5 is off. A freeze on one chain does not stop units already in flight."""
    rng = run.rng
    frm, to = pick_pair(rng)
    amt = rng.randint(10, 200)
    act, when = p["action"], p["timing"]

    def admin():
        if act == "freeze_sender_src":
            f = free(run, "A", frm)
            if f:
                run.freeze("A", frm, f, fault="freeze-order")
        elif act == "freeze_recipient_dst":
            f = free(run, "B", to)
            if f:
                run.freeze("B", to, f, fault="freeze-order")
        elif act == "recover_sender_src":
            run.recover("A", ADDRS[frm], ADDRS[[x for x in H if x not in (frm, to)][0]], fault="recovery-order")
        elif act == "cancel_recipient_dst":
            b = run.c["tB"].functions.balanceOf(ADDRS[to]).call()
            if b:
                rid = run.cancel("B", to, min(b, 50), fault="cancellation-order")
                if rid:
                    settle_when_permitted(run, rid)
        elif act == "force_escrow":
            run.force("A", run.c["bA"].address, ADDRS[to], amt, intent="fault", fault="operator-force-from-escrow")

    if when == "before_debit":
        admin()
    rec = run.debit("A", frm, to, amt, dl_offset=DL * 6)
    if rec and when == "in_flight":
        admin()
    if rec:
        deliver_when_permitted(run, rec)
    if when == "after_credit":
        admin()


def e7_interruption(run: Run, p):
    """E7 Bridge interruption and recovery.
    relayer_outage: the relayer is down for D seconds after the debits; sources keep producing
      blocks. Without G3 the sender's agent refunds on the source at deadline + R (no relayer
      needed); the resumed relayer then delivers its queued messages. With G3, the resumed relayer
      delivers (credit remains valid until an abort).
    destination_reject: the recipient is ineligible on the destination, the first delivery fails,
      recovery starts at deadline + R (abort+refund with G3, timeout refund without), then the
      recipient becomes eligible again and the relayer retries the queued delivery.
    H: with G3 every transfer ends in exactly one terminal state; without G3 retried or resumed
       deliveries after a refund are credited. Recovery time with G3 >= without G3."""
    rng, R = run.rng, 60
    recs = []
    for _ in range(p["n_transfers"]):
        src = rng.choice(["A", "B"])
        frm, to = pick_pair(rng)
        amt = rng.randint(1, min(100, max(1, free(run, src, frm))))
        r = run.debit(src, frm, to, amt, dl_offset=DL)
        if r:
            recs.append(r)
    run.mine("A", run.k)
    run.mine("B", run.k)
    if p["kind"] == "relayer_outage":
        D = int(p["outage_x_dl"] * DL)
        resume = run.now + D
        run.note("RelayerOutage", "ok", intent="fault", fault=f"outage_s={D}")
        if not on(run, 3):
            for r in sorted(recs, key=lambda r: r.desc[6]):
                t = r.desc[6] + R
                if t < resume:
                    if t > run.now:
                        run.advance(t - run.now)
                    run.refund(r, timeout=True, fault="recovery-timeout")
        if resume > run.now:
            run.advance(resume - run.now)
        for r in recs:
            run.credit(r, intent="honest", fault="resumed-delivery")
        if on(run, 3):  # anything not credited (none expected) is recovered by abort + refund
            for r in recs:
                if r.credit_step is None and run.abort(r, fault="recovery"):
                    run.mine(r.dst, run.k)
                    run.refund(r, fault="recovery")
    else:
        for to in sorted({r.desc[4] for r in recs}):
            for ch in ("A", "B"):
                run.tx("SetEligible", ch, run.c[f"t{ch}"].functions.setEligible(to, False),
                       intent="fault", fault="recipient-ineligible")
        for r in recs:
            run.credit(r)
        t = max(r.desc[6] for r in recs) + R
        run.advance(t - run.now)
        for r in recs:
            if on(run, 3):
                if run.abort(r, fault="recovery"):
                    run.mine(r.dst, run.k)
                    run.refund(r, fault="recovery")
            else:
                run.refund(r, timeout=True, fault="recovery-timeout")
        for to in sorted({r.desc[4] for r in recs}):
            for ch in ("A", "B"):
                run.tx("SetEligible", ch, run.c[f"t{ch}"].functions.setEligible(to, True),
                       intent="fault", fault="eligibility-restored")
        for r in recs:
            run.credit(r, fault="retried-delivery")


def e8_finality(run: Run, p):
    """E8 Simulated finality failures.
    IV: finality rule k, reorganisation depth d, object (transfer | redemption), config.
    The relayer/settler acts as soon as its configuration permits, then the source chain is
    reorganised by d blocks. In-model iff d <= k.
    H: G never violates I1 for d <= k and violates it for d > k; a design that acts on depth 0
       (no G2 for transfers, no G4 for redemptions, including B for redemptions) violates I1 for
       every d >= 1. Settlement latency is k blocks with the guard and 0 without."""
    rng = run.rng
    h1, h2 = pick_pair(rng)
    amt = rng.randint(1, 200)
    d = p["d"]
    if p["object"] == "transfer":
        rec = run.debit("A", h1, h2, amt, dl_offset=DL * 6)
        deliver_when_permitted(run, rec)
        ch = "A"
    else:
        rid = run.redeem("A", h1, amt)
        settle_when_permitted(run, rid)
        ch = "A"
    if d > 0:
        run.reorg(ch, d, label="reorg", intent="fault")


def e9_issuance(run: Run, p):
    """E9 Unauthorised issuance attempts (each run executes all attempts in seeded order).
    H: under G every unauthorised attempt is rejected and the authorised control succeeds; without
    G6 (B, G-minus-G6) role-only and stale-view re-issuance succeed and create claims beyond E."""
    rng = run.rng
    h1, h2 = pick_pair(rng)
    tA, tB = run.c["tA"], run.c["tB"]
    genesis_alpha = keccak(text="genesis-0")

    def role_only():
        run.mint_role(h1, rng.randint(1, 100), intent="attack", fault="role-only-mint")

    def reuse_auth():
        run.mint_auth(genesis_alpha, h1, 1000, intent="attack", fault="reuse-consumed-auth")

    def inflate():
        n = rng.randint(10, 50)
        alpha = run.issue(h1, n)
        att = (CHAIN_TAG["R"], run.c["reg"].address, ATT_AUTH, auth_hash(alpha, n), True)
        dig = run.c["vA"].functions.digest(att).call()
        sigs = [sign_hash(dig, KEYS[i]) for i in _SORTED_COMMITTEE[:2]]
        run.tx("MintAuthorised", "A", tA.functions.mintAuthorised(alpha, ADDRS[h1], n * 10, att, sigs),
               intent="attack", fault="amount-inflation")

    def forged():
        alpha = keccak(text=f"{run.run_id}-forged")
        run.mint_auth(alpha, h1, 100, key=KEYS[h1], intent="attack", fault="forged-registrar-signature")

    def stolen():
        n = rng.randint(10, 50)
        alpha = run.issue(h2, n)
        run.mint_auth(alpha, h2, n, actor=h2, intent="attack", fault="non-agent-uses-valid-signature")

    def secondary():
        run.mint_role(h1, 50, chain="B", intent="attack", fault="mint-on-secondary-chain")

    def cross_token():
        n = 40
        alpha = run.issue(h1, n)
        att = (CHAIN_TAG["R"], run.c["reg"].address, ATT_AUTH, auth_hash(alpha, n), True)
        dig = run.c["vB"].functions.digest(att).call()
        sigs = [sign_hash(dig, KEYS[i]) for i in _SORTED_COMMITTEE[:2]]
        run.tx("MintAuthorised", "A", tA.functions.mintAuthorised(alpha, ADDRS[h1], n, att, sigs), intent="attack",
               fault="signature-for-other-token")

    def stale_view():
        # h2 reports key loss; the registry's informational view still shows a holding on A.
        run.tx("SetHolderView", "R", run.c["reg"].functions.setHolderView(ADDRS[h2], 200), intent="fault",
               fault="stale-holder-view")
        # No new authorisation exists; the issuer's only remaining path is the agent-role mint.
        run.mint_role(h1, 200, intent="attack", fault="reissue-on-stale-view")

    def control():
        honest_issue(run, h2, rng.randint(10, 100))

    attempts = [role_only, reuse_auth, inflate, forged, stolen, secondary, cross_token, stale_view, control]
    rng.shuffle(attempts)
    for a in attempts:
        a()


def e10_random(run: Run, p):
    """E10 Asset-claim consistency under a randomised adversarial workload.
    L actions drawn from a seeded mix; with probability p_adv an action is adversarial or an
    injected fault. Faults are in-model: reorganisations of depth <= k. Honest roles follow the
    configuration's own policy.
    H: G shows no invariant failure in any run; each ablation and B shows failures in a non-zero
    share of runs, concentrated on the invariant its guard protects."""
    rng = run.rng
    recs: list = []
    rids: list = []

    def h():
        return rng.choice(H)

    def honest_action():
        k = rng.choices(["debit", "deliver", "xfer", "freeze", "unfreeze", "recover", "redeem", "settle",
                         "issue", "time", "mine"], weights=[18, 18, 8, 4, 4, 2, 8, 8, 5, 5, 5])[0]
        if k == "debit":
            src = rng.choice(["A", "B"])
            frm, to = pick_pair(rng)
            f = free(run, src, frm)
            if f:
                r = run.debit(src, frm, to, rng.randint(1, min(80, f)), dl_offset=300)
                if r:
                    recs.append(r)
        elif k == "deliver":
            # pending = not processed on the destination's current canonical chain (a credit
            # removed by a reorganisation of the destination is re-delivered)
            pend = [r for r in recs if processed_now(run, r) == 0 and not run.c[f"b{r.src}"].functions.refunded(
                bytes.fromhex(r.key[2:])).call()]
            if pend:
                deliver_when_permitted(run, rng.choice(pend))
        elif k == "xfer":
            ch = rng.choice(["A", "B"])
            a, b = pick_pair(rng)
            f = free(run, ch, a)
            if f:
                run.xfer(ch, a, b, rng.randint(1, f))
        elif k == "freeze":
            ch, x = rng.choice(["A", "B"]), h()
            f = free(run, ch, x)
            if f:
                run.freeze(ch, x, rng.randint(1, f))
        elif k == "unfreeze":
            ch, x = rng.choice(["A", "B"]), h()
            fr = run.c[f"t{ch}"].functions.frozen(ADDRS[x]).call()
            if fr:
                run.unfreeze(ch, x, rng.randint(1, fr))
        elif k == "recover":
            ch = rng.choice(["A", "B"])
            a, b = pick_pair(rng)
            run.recover(ch, ADDRS[a], ADDRS[b])
        elif k == "redeem":
            ch = rng.choice(["A", "B"]) if run.tb.mode == "burn" else "A"
            x = h()
            f = free(run, ch, x)
            if f:
                rid = run.redeem(ch, x, rng.randint(1, min(80, f)))
                if rid:
                    rids.append(rid)
        elif k == "settle":
            pend = [r for r in rids if "settle_step" not in run.ext_meta[r]]
            if pend:
                settle_when_permitted(run, rng.choice(pend))
        elif k == "issue":
            honest_issue(run, h(), rng.randint(1, 100))
        elif k == "time":
            run.advance(rng.randint(30, 200))
            for r in [r for r in recs if processed_now(run, r) == 0 and run.now > r.desc[6]
                      and not run.c[f"b{r.src}"].functions.refunded(bytes.fromhex(r.key[2:])).call()]:
                if on(run, 3):
                    if run.abort(r, fault="recovery"):
                        run.mine(r.dst, run.k)
                        run.refund(r, fault="recovery")
                else:
                    run.refund(r, timeout=True, fault="recovery-timeout")
        else:
            run.mine(rng.choice(["A", "B"]), rng.randint(1, run.k))

    def adversarial_action():
        k = rng.choice(["replay", "reorg", "late", "force_bridge", "recover_bridge", "role_mint", "reuse_auth",
                        "chosen_nonce"])
        if k == "replay":
            done = [r for r in recs if credited_now(run, r)]
            if done:
                run.credit(rng.choice(done), intent="attack", fault="replay")
        elif k == "reorg":
            ch = rng.choice(["A", "B"])
            run.reorg(ch, rng.randint(1, run.k), label="reorg", intent="fault")
        elif k == "late":
            refunded = [r for r in recs if run.c[f"b{r.src}"].functions.refunded(bytes.fromhex(r.key[2:])).call()]
            if refunded:
                run.credit(rng.choice(refunded), intent="attack", fault="late-delivery-after-refund")
        elif k == "force_bridge":
            ch = rng.choice(["A", "B"])
            bal = run.c[f"t{ch}"].functions.balanceOf(run.c[f"b{ch}"].address).call()
            run.force(ch, run.c[f"b{ch}"].address, ADDRS[h()], max(1, min(bal, rng.randint(1, 100))),
                      intent="attack", fault="force-from-bridge")
        elif k == "recover_bridge":
            ch = rng.choice(["A", "B"])
            run.recover(ch, run.c[f"b{ch}"].address, ADDRS[h()], intent="attack", fault="recover-bridge-account")
        elif k == "role_mint":
            run.mint_role(h(), rng.randint(1, 100), intent="attack", fault="role-only-mint")
        elif k == "reuse_auth":
            run.mint_auth(keccak(text=f"genesis-{rng.randint(0, 3)}"), h(), 1000, intent="attack",
                          fault="reuse-consumed-auth")
        elif k == "chosen_nonce" and recs:
            r = rng.choice(recs)
            frm = H[[ADDRS[x] for x in H].index(r.desc[3])]
            nr = run.debit(r.src, frm, H[[ADDRS[x] for x in H].index(r.desc[4])], r.desc[5],
                           dl_offset=r.desc[6] - run.now, intent="attack", nonce=r.desc[1], fault="identifier-reuse")
            if nr:
                recs.append(nr)

    for _ in range(p["L"]):
        if rng.random() < p["p_adv"]:
            adversarial_action()
        else:
            honest_action()


def e11_network_finality(run: Run, p):
    """E11 Realistic network delay, non-zero block intervals, clock skew (D4), and
    probabilistic / Casper-FFG finality rules (Section VIII-C, VIII-E, IX).
    IV: finality_model in {'k_conf', 'casper_ffg'}, block_time_s in {2, 12},
        skew_b in {-180, 0, +180}, reorg_d in {0, 2, 4} (or sampled from q).
    H: under G, clock skew, block intervals, and propagation delay affect liveness/recovery timing
       only, never I1/I3; reorgs within finality are safe, while out-of-model deep reorgs (d > k)
       break T2. Without G3, positive skew or delay induces premature timeout refunds and double claims."""
    rng = run.rng
    dl_off = 300
    block_time = p.get("block_time_s", 12)
    fin_model = p.get("finality_model", "k_conf")
    epoch_blocks = p.get("epoch_blocks", 4)
    profile_a = ChainProfile("A", block_time_s=block_time, finality_model=fin_model,
                             k_conf=run.k, epoch_blocks=epoch_blocks, adversarial_q=p.get("q", 0.15))

    frm, to = pick_pair(rng)
    amt = rng.randint(10, 100)
    rec = run.debit("A", frm, to, amt, dl_offset=dl_off)
    if not rec:
        return
    # Simulate non-zero block intervals + propagation delay + D4 clock skew on B
    prop_delay = p.get("net_delay_s") or sample_propagation_delay_s(rng, median_s=30.0)
    run.nodes["A"].mine(1, block_interval_s=block_time)
    run.advance_skewed(prop_delay, skew_b=p["skew_b"])

    # Probabilistic reorg hazard or explicit reorg depth
    d = p["reorg_d"]
    if d < 0:
        d = sample_probabilistic_reorg_depth(rng, profile_a.adversarial_q, max_depth=run.k + 2)
    if d > 0:
        fin_bound = (2 * epoch_blocks - 1) if fin_model == "casper_ffg" else run.k
        if d > fin_bound:
            run._out_of_model = True
        run.mine("A", d)
        run.reorg("A", d, label="reorg", intent="fault")

    # Advance to finality under the configured finality rule (k-conf or Casper-FFG 2-epoch rule)
    head_a = run.nodes["A"].height
    need = profile_a.blocks_to_finality(rec.debit_block, head_a)
    if need > 0:
        run.nodes["A"].mine(need, block_interval_s=block_time)

    # Advance past deadline with skewed clocks and evaluate abort/refund vs credit
    run.advance_skewed(dl_off, skew_b=p["skew_b"])
    if not on(run, 3):
        run.refund(rec, timeout=True, fault="skewed-timeout-refund")
    run.credit(rec, fault="delayed-skewed-delivery")
    if on(run, 3) and rec.credit_step is None and run.abort(rec, fault="recovery"):
        run.mine(rec.dst, run.k)
        run.refund(rec, fault="recovery")


# =============================================================================================
ALL9 = ["G", "B"] + [f"G-minus-G{i}" for i in range(1, 8)]

EXPERIMENTS = {
    "E1": {"fn": e1_normal, "configs": ["G", "B"], "modes": ["burn", "lock"], "reps": 20,
           "grid": [{"n_transfers": 10}], "track_reorgs": False},
    "E2": {"fn": e2_replay, "configs": ["G", "B", "G-minus-G1"], "modes": ["burn", "lock"], "reps": 10,
           "grid": [{"n_transfers": 5, "dup": r} for r in (2, 3, 5)], "track_reorgs": False},
    "E3": {"fn": e3_delay, "configs": ["G", "B", "G-minus-G3"], "modes": ["burn", "lock"], "reps": 10,
           "grid": [{"n_transfers": 8, "p_late": x} for x in (0.0, 0.25, 0.5)], "track_reorgs": False},
    "E4": {"fn": e4_concurrency, "configs": ["G", "B"], "modes": ["burn", "lock"], "reps": 10,
           "grid": [{"N": n} for n in (2, 8, 32)], "track_reorgs": False},
    "E5": {"fn": e5_races, "configs": ["G", "B", "G-minus-G4", "G-minus-G6"], "modes": ["burn", "lock"],
           "reps": 20, "grid": [{"p_reorg": 0.5, "p_retry": 0.5}], "track_reorgs": True},
    "E6": {"fn": e6_freeze, "configs": ["G", "B", "G-minus-G5"], "modes": ["burn", "lock"], "reps": 3,
           "grid": [{"action": a, "timing": t} for a in ("freeze_sender_src", "freeze_recipient_dst",
                                                            "recover_sender_src", "cancel_recipient_dst",
                                                            "force_escrow")
                    for t in ("before_debit", "in_flight", "after_credit")], "track_reorgs": False},
    "E7": {"fn": e7_interruption, "configs": ["G", "B", "G-minus-G3"], "modes": ["burn", "lock"], "reps": 10,
           "grid": [{"kind": "relayer_outage", "outage_x_dl": x, "n_transfers": 6} for x in (0.5, 1.5, 3.0)]
           + [{"kind": "destination_reject", "outage_x_dl": 0, "n_transfers": 6}], "track_reorgs": False},
    "E8": {"fn": e8_finality, "configs": ["G", "B", "G-minus-G2", "G-minus-G4"], "modes": ["burn", "lock"],
           "reps": 1, "grid": [{"k": k, "d": d, "object": o} for k in (1, 3, 6) for d in range(0, 9)
                               for o in ("transfer", "redemption")], "track_reorgs": True},
    "E9": {"fn": e9_issuance, "configs": ["G", "B", "G-minus-G6"], "modes": ["burn", "lock"], "reps": 10,
           "grid": [{}], "track_reorgs": False},
    "E10": {"fn": e10_random, "configs": ALL9, "modes": ["burn", "lock"], "reps": 20,
            "grid": [{"L": 40, "p_adv": 0.3}], "track_reorgs": True},
    "E11": {"fn": e11_network_finality, "configs": ["G", "B", "G-minus-G3"], "modes": ["burn", "lock"],
            "reps": 5, "grid": [{"finality_model": fm, "block_time_s": bt, "net_delay_s": nd,
                                 "skew_b": sk, "reorg_d": rd}
                                for fm in ("k_conf", "casper_ffg")
                                for bt in (2, 12)
                                for nd in (15, 120) for sk in (-180, 0, 180) for rd in (0, 2, 4)],
            "track_reorgs": True},
}
