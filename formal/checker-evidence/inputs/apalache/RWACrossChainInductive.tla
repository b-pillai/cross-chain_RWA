-------------------- MODULE RWACrossChainInductive --------------------
(*
  Apalache-verifiable decomposed inductive specification of the Stage 2/3
  Cross-Chain RWA Claim-Integrity model (Section VII-E / Section IX).

  Refactored for Apalache Type System 1.2 & Z3 SMT checking:
    1. Algebraic `Variants` unify `Event` (`log`) and `AttPayload` (`net`) records.
    2. Eliminates all `RECURSIVE` operators via `Apalache!ApaFoldSet` / `ApaFoldSeqLeft`.
    3. Replaces dynamic map extension `@@` with fixed `AuthIds` (`authAmt[a] = 0` for
       unissued) and explicit `procCredited` / `procAborted` identifier sets per chain.
    4. Provides three staged invariants + inductive pre-state initializers:
         - Stage A (`IndInv_Type`): types, non-negativity, freeze/finality/nonce bounds.
         - Stage B (`IndInv_WFPlus`): log well-formedness WF+ (Lemma 2) & log coupling.
         - Stage C (`IndInv_Accounting`): Lemma 1, Theorem 1 (E = Out + U, Out <= E),
           bridge invariants (J / J_burn), and Proposition 1.
*)

EXTENDS Integers, Sequences, FiniteSets, Apalache, Variants

CONSTANTS
  \* @type: Set(Str);
  Holders,
  \* @type: Set(Str);
  AuthIds,
  \* @type: Str;
  Mode,
  \* @type: Bool;
  G1,
  \* @type: Bool;
  G2,
  \* @type: Bool;
  G3,
  \* @type: Bool;
  G4,
  \* @type: Bool;
  G5,
  \* @type: Bool;
  G6,
  \* @type: Bool;
  G7

Chains == {"A", "B"}
BridgeAcc(c) == IF c = "A" THEN "beta_A" ELSE "beta_B"
Accounts(c) == Holders \cup {BridgeAcc(c)}
OtherChain(c) == IF c = "A" THEN "B" ELSE "A"
ValidAuthIds == {"a1", "a2"}
ValidHolders == {"h1", "h2"}

VARIABLES
  \* @typeAlias: trId = {src: Str, n: Int};
  \* @typeAlias: transfer = {id: $trId, n: Int, src: Str, dst: Str, from: Str, to: Str, amt: Int, dl: Int};
  \* @typeAlias: extReq = {ch: Str, n: Int, hold: Str, amt: Int, kappa: Str};
  \* @typeAlias: ev = Mint({alpha: Str, h: Str, amt: Int}) | Xfer({from: Str, to: Str, amt: Int}) | Freeze({h: Str, amt: Int}) | Unfreeze({h: Str, amt: Int}) | Force({from: Str, to: Str, amt: Int, prevFrz: Int}) | Recover({from: Str, to: Str, amt: Int, prevFrz: Int}) | Debit({tau: $transfer}) | Credit({tau: $transfer}) | Abort({tau: $transfer}) | Refund({tau: $transfer}) | Ext({r: $extReq, prevFrz: Int});
  \* @typeAlias: attPayload = PTransfer($transfer) | PExt($extReq);
  \* @typeAlias: att = {kind: Str, src: Str, payload: $attPayload, finalised: Bool};
  \* @typeAlias: hst = {b: Int, f: Int, ok: Bool};
  \* @typeAlias: bst = {b: Int, ok: Bool};
  \* @typeAlias: nst = {n: Int, xn: Int, ok: Bool};
  \* @type: Str -> (Str -> Int);
  bal,
  \* @type: Str -> (Str -> Int);
  frz,
  \* @type: Str -> Set($trId);
  procCredited,
  \* @type: Str -> Set($trId);
  procAborted,
  \* @type: Set(Str);
  usedA,
  \* @type: Str -> Int;
  nonce,
  \* @type: Str -> Int;
  extNonce,
  \* @type: Str -> Seq($ev);
  log,
  \* @type: Str -> Int;
  fin,
  \* @type: Str -> Int;
  authAmt,
  \* @type: Set($extReq);
  settledSet,
  \* @type: Set($att);
  net,
  \* @type: Int;
  clock,
  \* @type: Int;
  sumM,
  \* @type: Int;
  sumD,
  \* @type: Int;
  sumC,
  \* @type: Int;
  sumRf,
  \* @type: Int;
  sumX,
  \* @type: Int;
  sumR,
  \* @type: Int;
  sumAuth

vars == <<bal, frz, procCredited, procAborted, usedA, nonce, extNonce, log, fin,
          authAmt, settledSet, net, clock,
          sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

-----------------------------------------------------------------------------
(* Helpers for Variants and folds *)

IsEv(e, tag) == VariantTag(e) = tag
EvMint(alpha, h, amt) == Variant("Mint", [alpha |-> alpha, h |-> h, amt |-> amt])
EvXfer(from, to, amt) == Variant("Xfer", [from |-> from, to |-> to, amt |-> amt])
EvFreeze(h, amt) == Variant("Freeze", [h |-> h, amt |-> amt])
EvUnfreeze(h, amt) == Variant("Unfreeze", [h |-> h, amt |-> amt])
EvForce(from, to, amt, pf) == Variant("Force", [from |-> from, to |-> to, amt |-> amt, prevFrz |-> pf])
EvRecover(from, to, amt, pf) == Variant("Recover", [from |-> from, to |-> to, amt |-> amt, prevFrz |-> pf])
EvDebit(tau) == Variant("Debit", [tau |-> tau])
EvCredit(tau) == Variant("Credit", [tau |-> tau])
EvAbort(tau) == Variant("Abort", [tau |-> tau])
EvRefund(tau) == Variant("Refund", [tau |-> tau])
EvExt(r, pf) == Variant("Ext", [r |-> r, prevFrz |-> pf])

\* @type: (Seq($ev), $ev) => Bool;
HasEv(seq, ev) == \E i \in DOMAIN seq : seq[i] = ev
\* @type: (Str, $ev) => Bool;
HasFinalEv(c, ev) == \E i \in DOMAIN log[c] : i <= fin[c] /\ log[c][i] = ev

(* Balance delta induced by one event on (c, a) *)
\* @type: (Str, Str, $ev) => Int;
EvBalDelta(c, a, e) ==
  IF IsEv(e, "Mint") THEN
    LET d == VariantGetUnsafe("Mint", e) IN
    IF c = "A" /\ a = d.h THEN d.amt ELSE 0
  ELSE IF IsEv(e, "Xfer") THEN
    LET d == VariantGetUnsafe("Xfer", e) IN
    (IF a = d.from THEN -d.amt ELSE 0) + (IF a = d.to THEN d.amt ELSE 0)
  ELSE IF IsEv(e, "Force") THEN
    LET d == VariantGetUnsafe("Force", e) IN
    (IF a = d.from THEN -d.amt ELSE 0) + (IF a = d.to THEN d.amt ELSE 0)
  ELSE IF IsEv(e, "Recover") THEN
    LET d == VariantGetUnsafe("Recover", e) IN
    (IF a = d.from THEN -d.amt ELSE 0) + (IF a = d.to THEN d.amt ELSE 0)
  ELSE IF IsEv(e, "Debit") THEN
    LET d == VariantGetUnsafe("Debit", e) IN
    (IF a = d.tau.from THEN -d.tau.amt ELSE 0)
    + (IF Mode = "lock" /\ c = "A" /\ a = BridgeAcc(c) THEN d.tau.amt ELSE 0)
  ELSE IF IsEv(e, "Credit") THEN
    LET d == VariantGetUnsafe("Credit", e) IN
    (IF a = d.tau.to THEN d.tau.amt ELSE 0)
    + (IF Mode = "lock" /\ c = "A" /\ a = BridgeAcc(c) THEN -d.tau.amt ELSE 0)
  ELSE IF IsEv(e, "Refund") THEN
    LET d == VariantGetUnsafe("Refund", e) IN
    (IF a = d.tau.from THEN d.tau.amt ELSE 0)
    + (IF Mode = "lock" /\ c = "A" /\ a = BridgeAcc(c) THEN -d.tau.amt ELSE 0)
  ELSE IF IsEv(e, "Ext") THEN
    LET d == VariantGetUnsafe("Ext", e) IN
    IF a = d.r.hold THEN -d.r.amt ELSE 0
  ELSE 0

\* @type: (Str, Str, Seq($ev)) => Int;
ReplayBalSeq(c, a, seq) ==
  LET \* @type: (Int, $ev) => Int;
      StepBal(acc, e) == acc + EvBalDelta(c, a, e)
  IN ApaFoldSeqLeft(StepBal, 0, seq)

\* @type: (Str, $ev) => Int;
EvFrzDelta(h, e) ==
  IF IsEv(e, "Freeze") THEN
    LET d == VariantGetUnsafe("Freeze", e) IN IF h = d.h THEN d.amt ELSE 0
  ELSE IF IsEv(e, "Unfreeze") THEN
    LET d == VariantGetUnsafe("Unfreeze", e) IN IF h = d.h THEN -d.amt ELSE 0
  ELSE 0

\* @type: (Seq($ev), Str) => Int;
LogEvAmt(seq, tag) ==
  LET \* @type: (Int, $ev) => Int;
      AddAmt(acc, e) ==
        IF VariantTag(e) = tag THEN
          IF tag = "Mint" THEN acc + VariantGetUnsafe("Mint", e).amt
          ELSE IF tag = "Debit" THEN acc + VariantGetUnsafe("Debit", e).tau.amt
          ELSE IF tag = "Credit" THEN acc + VariantGetUnsafe("Credit", e).tau.amt
          ELSE IF tag = "Refund" THEN acc + VariantGetUnsafe("Refund", e).tau.amt
          ELSE IF tag = "Ext" THEN acc + VariantGetUnsafe("Ext", e).r.amt
          ELSE acc
        ELSE acc
  IN ApaFoldSeqLeft(AddAmt, 0, seq)

-----------------------------------------------------------------------------
(* Stage A: TypeOK and Nonce Monotonicity *)

DomainOK ==
  /\ DOMAIN bal = Chains
  /\ DOMAIN frz = Chains
  /\ DOMAIN procCredited = Chains
  /\ DOMAIN procAborted = Chains
  /\ DOMAIN nonce = Chains
  /\ DOMAIN extNonce = Chains
  /\ DOMAIN log = Chains
  /\ DOMAIN fin = Chains
  /\ DOMAIN authAmt = AuthIds
  /\ \A c \in Chains :
       /\ DOMAIN bal[c] = Accounts(c)
       /\ DOMAIN frz[c] = Holders

TypeOK ==
  /\ DomainOK
  /\ clock >= 0
  /\ sumM >= 0 /\ sumD >= 0 /\ sumC >= 0 /\ sumRf >= 0 /\ sumX >= 0 /\ sumR >= 0 /\ sumAuth >= 0
  /\ \A c \in Chains :
       /\ fin[c] >= 0 /\ fin[c] <= Len(log[c])
       /\ nonce[c] >= 0 /\ extNonce[c] >= 0
       /\ \A a \in Accounts(c) : bal[c][a] >= 0
       /\ \A h \in Holders : frz[c][h] >= 0 /\ frz[c][h] <= bal[c][h]
  /\ \A a \in AuthIds : authAmt[a] >= 0
  /\ usedA \subseteq AuthIds

SettledTypeOK ==
  \A r \in settledSet :
    /\ r.ch \in Chains /\ r.hold \in Holders /\ r.amt > 0 /\ r.n >= 0
    /\ r.kappa \in {"redeem", "cancel"}

NetTypeOK ==
  \A att \in net :
    /\ att.src \in Chains
    /\ att.kind \in {"Debit", "Abort", "Ext"}
    /\ ((att.kind \in {"Debit", "Abort"}) =>
          /\ VariantTag(att.payload) = "PTransfer"
          /\ LET tau == VariantGetUnsafe("PTransfer", att.payload) IN
             /\ tau.src \in Chains /\ tau.dst \in Chains /\ tau.src # tau.dst
             /\ tau.from \in Holders /\ tau.to \in Holders /\ tau.amt > 0
             /\ tau.n >= 0 /\ tau.dl >= 0
             /\ tau.id.src = tau.src /\ tau.id.n = tau.n)
    /\ (att.kind = "Ext" =>
          /\ VariantTag(att.payload) = "PExt"
          /\ LET r == VariantGetUnsafe("PExt", att.payload) IN
             /\ r.ch \in Chains /\ r.hold \in Holders /\ r.amt > 0 /\ r.n >= 0
             /\ r.kappa \in {"redeem", "cancel"})

LogTypeOK ==
  \A c \in Chains : \A i \in DOMAIN log[c] :
    LET ev == log[c][i] IN
    /\ (IsEv(ev, "Mint") =>
          LET d == VariantGetUnsafe("Mint", ev) IN
          c = "A" /\ d.alpha \in AuthIds /\ d.h \in Holders /\ d.amt > 0)
    /\ (IsEv(ev, "Xfer") =>
          LET d == VariantGetUnsafe("Xfer", ev) IN
          d.from \in Holders /\ d.to \in Holders /\ d.amt >= 0)
    /\ (IsEv(ev, "Freeze") =>
          LET d == VariantGetUnsafe("Freeze", ev) IN
          d.h \in Holders /\ d.amt >= 0)
    /\ (IsEv(ev, "Unfreeze") =>
          LET d == VariantGetUnsafe("Unfreeze", ev) IN
          d.h \in Holders /\ d.amt >= 0)
    /\ (IsEv(ev, "Force") =>
          LET d == VariantGetUnsafe("Force", ev) IN
          d.from \in Holders /\ d.to \in Holders /\ d.amt >= 0 /\ d.prevFrz >= 0)
    /\ (IsEv(ev, "Recover") =>
          LET d == VariantGetUnsafe("Recover", ev) IN
          d.from \in Holders /\ d.to \in Holders /\ d.from # d.to /\ d.amt >= 0 /\ d.prevFrz >= 0)
    /\ ((IsEv(ev, "Debit") \/ IsEv(ev, "Credit") \/ IsEv(ev, "Abort") \/ IsEv(ev, "Refund")) =>
          LET tau == IF IsEv(ev, "Debit") THEN VariantGetUnsafe("Debit", ev).tau
                     ELSE IF IsEv(ev, "Credit") THEN VariantGetUnsafe("Credit", ev).tau
                     ELSE IF IsEv(ev, "Abort") THEN VariantGetUnsafe("Abort", ev).tau
                     ELSE VariantGetUnsafe("Refund", ev).tau IN
          /\ tau.src \in Chains /\ tau.dst \in Chains /\ tau.src # tau.dst
          /\ tau.from \in Holders /\ tau.to \in Holders /\ tau.amt > 0
          /\ tau.n >= 0 /\ tau.dl >= 0 /\ tau.id.src = tau.src /\ tau.id.n = tau.n)
    /\ (IsEv(ev, "Ext") =>
          LET d == VariantGetUnsafe("Ext", ev) IN
          /\ d.r.ch = c /\ d.r.hold \in Holders /\ d.r.amt > 0 /\ d.r.n >= 0
          /\ d.r.kappa \in {"redeem", "cancel"} /\ d.prevFrz >= 0)

IndInv_Type ==
  /\ TypeOK
  /\ SettledTypeOK
  /\ NetTypeOK
  /\ LogTypeOK
  /\ \A c \in Chains : \A i \in DOMAIN log[c] :
       LET ev == log[c][i] IN
       /\ (G7 /\ IsEv(ev, "Debit")) => VariantGetUnsafe("Debit", ev).tau.n < nonce[c]
       /\ IsEv(ev, "Ext") => VariantGetUnsafe("Ext", ev).r.n < extNonce[c]

-----------------------------------------------------------------------------
(* Stage B: Well-Formedness WF+ (Lemma 2) & LogReplay Consistency *)

W0 == \A c \in Chains : \A i, j \in DOMAIN log[c] :
  (IsEv(log[c][i], "Debit") /\ IsEv(log[c][j], "Debit") /\
   VariantGetUnsafe("Debit", log[c][i]).tau.id = VariantGetUnsafe("Debit", log[c][j]).tau.id) => i = j

W1Plus == \A dst \in Chains : \A i \in DOMAIN log[dst] :
  IsEv(log[dst][i], "Credit") =>
    LET tau == VariantGetUnsafe("Credit", log[dst][i]).tau IN
    /\ tau.dst = dst
    /\ tau.src \in Chains /\ tau.src # dst
    /\ tau.to \in Holders /\ tau.from \in Holders /\ tau.amt > 0
    /\ HasFinalEv(tau.src, EvDebit(tau))
    /\ ~\E j \in DOMAIN log[dst] :
         IsEv(log[dst][j], "Abort") /\ VariantGetUnsafe("Abort", log[dst][j]).tau.id = tau.id
    /\ \A j \in DOMAIN log[dst] :
         (IsEv(log[dst][j], "Credit") /\ VariantGetUnsafe("Credit", log[dst][j]).tau.id = tau.id) => i = j

AbortPlus == \A dst \in Chains : \A i \in DOMAIN log[dst] :
  IsEv(log[dst][i], "Abort") =>
    LET tau == VariantGetUnsafe("Abort", log[dst][i]).tau IN
    /\ tau.dst = dst
    /\ tau.src \in Chains /\ tau.src # dst
    /\ tau.from \in Holders /\ tau.to \in Holders /\ tau.amt > 0
    /\ HasFinalEv(tau.src, EvDebit(tau))
    /\ \A j \in DOMAIN log[dst] :
         (IsEv(log[dst][j], "Abort") /\ VariantGetUnsafe("Abort", log[dst][j]).tau.id = tau.id) => i = j
    /\ ~\E j \in DOMAIN log[dst] :
         IsEv(log[dst][j], "Credit") /\ VariantGetUnsafe("Credit", log[dst][j]).tau.id = tau.id

W2Plus == \A src \in Chains : \A i \in DOMAIN log[src] :
  IsEv(log[src][i], "Refund") =>
    LET tau == VariantGetUnsafe("Refund", log[src][i]).tau IN
    /\ tau.src = src
    /\ tau.dst \in Chains /\ tau.dst # src
    /\ tau.from \in Holders /\ tau.to \in Holders /\ tau.amt > 0
    /\ HasFinalEv(tau.src, EvDebit(tau))
    /\ HasFinalEv(tau.dst, EvAbort(tau))
    /\ ~\E j \in DOMAIN log[tau.dst] :
         IsEv(log[tau.dst][j], "Credit") /\ VariantGetUnsafe("Credit", log[tau.dst][j]).tau.id = tau.id
    /\ \A j \in DOMAIN log[src] :
         (IsEv(log[src][j], "Refund") /\ VariantGetUnsafe("Refund", log[src][j]).tau.id = tau.id) => i = j

W3Plus == \A r \in settledSet :
  /\ r.ch \in Chains /\ r.hold \in Holders /\ r.amt > 0
  /\ \E i \in DOMAIN log[r.ch] :
       i <= fin[r.ch] /\ IsEv(log[r.ch][i], "Ext") /\ VariantGetUnsafe("Ext", log[r.ch][i]).r = r

W4 ==
  /\ \A i \in DOMAIN log["A"] :
       IsEv(log["A"][i], "Mint") =>
         LET d == VariantGetUnsafe("Mint", log["A"][i]) IN
         /\ d.alpha \in AuthIds /\ d.h \in Holders /\ d.amt > 0
         /\ authAmt[d.alpha] = d.amt
         /\ d.alpha \in usedA
         /\ \A j \in DOMAIN log["A"] :
              (IsEv(log["A"][j], "Mint") /\ VariantGetUnsafe("Mint", log["A"][j]).alpha = d.alpha) => i = j
  /\ \A a \in usedA :
       \E i \in DOMAIN log["A"] : IsEv(log["A"][i], "Mint") /\ VariantGetUnsafe("Mint", log["A"][i]).alpha = a

W5 == \A c \in Chains : \A i \in DOMAIN log[c] :
  LET ev == log[c][i] IN
  /\ IsEv(ev, "Xfer") =>
       LET d == VariantGetUnsafe("Xfer", ev) IN d.from \in Holders /\ d.to \in Holders /\ d.amt >= 0
  /\ IsEv(ev, "Force") =>
       LET d == VariantGetUnsafe("Force", ev) IN
       d.from \in Holders /\ d.to \in Holders /\ d.amt >= 0 /\ d.prevFrz >= 0
  /\ IsEv(ev, "Recover") =>
       LET d == VariantGetUnsafe("Recover", ev) IN
       d.from \in Holders /\ d.to \in Holders /\ d.from # d.to /\ d.amt >= 0 /\ d.prevFrz >= 0
  /\ IsEv(ev, "Freeze") =>
       LET d == VariantGetUnsafe("Freeze", ev) IN d.h \in Holders /\ d.amt >= 0
  /\ IsEv(ev, "Unfreeze") =>
       LET d == VariantGetUnsafe("Unfreeze", ev) IN d.h \in Holders /\ d.amt >= 0
  /\ IsEv(ev, "Debit") =>
       LET d == VariantGetUnsafe("Debit", ev) IN
       d.tau.src = c /\ d.tau.dst = OtherChain(c) /\ d.tau.from \in Holders /\ d.tau.to \in Holders /\ d.tau.amt > 0
  /\ IsEv(ev, "Ext") =>
       LET d == VariantGetUnsafe("Ext", ev) IN d.r.ch = c /\ d.r.hold \in Holders /\ d.r.amt > 0 /\ d.prevFrz >= 0
  /\ (c = "B" => ~IsEv(ev, "Mint"))

LogEventsConsistent ==
  /\ \A c \in Chains :
       LET \* @type: (Str, $hst, $ev) => $hst;
           HStep(h, st, e) ==
             IF ~st.ok THEN st
             ELSE IF IsEv(e, "Mint") THEN
               LET d == VariantGetUnsafe("Mint", e) IN
               IF c = "A" /\ d.h \in Holders /\ d.amt > 0
               THEN IF d.h = h THEN [st EXCEPT !.b = st.b + d.amt] ELSE st
               ELSE [st EXCEPT !.ok = FALSE]
             ELSE IF IsEv(e, "Xfer") THEN
               LET d == VariantGetUnsafe("Xfer", e) IN
               IF d.from = h THEN
                 IF d.amt >= 0 /\ d.amt <= st.b - st.f
                 THEN [st EXCEPT !.b = IF d.to = h THEN st.b ELSE st.b - d.amt]
                 ELSE [st EXCEPT !.ok = FALSE]
               ELSE IF d.to = h THEN
                 IF d.amt >= 0 THEN [st EXCEPT !.b = st.b + d.amt] ELSE [st EXCEPT !.ok = FALSE]
               ELSE st
             ELSE IF IsEv(e, "Freeze") THEN
               LET d == VariantGetUnsafe("Freeze", e) IN
               IF d.h = h THEN
                 IF d.amt >= 0 /\ st.f + d.amt <= st.b THEN [st EXCEPT !.f = st.f + d.amt] ELSE [st EXCEPT !.ok = FALSE]
               ELSE st
             ELSE IF IsEv(e, "Unfreeze") THEN
               LET d == VariantGetUnsafe("Unfreeze", e) IN
               IF d.h = h THEN
                 IF d.amt >= 0 /\ d.amt <= st.f THEN [st EXCEPT !.f = st.f - d.amt] ELSE [st EXCEPT !.ok = FALSE]
               ELSE st
             ELSE IF IsEv(e, "Force") THEN
               LET d == VariantGetUnsafe("Force", e) IN
               IF d.from = h THEN
                 IF d.amt >= 0 /\ d.amt <= st.b /\ d.prevFrz = st.f
                 THEN LET nb == IF d.to = h THEN st.b ELSE st.b - d.amt
                          nf == IF st.f > st.b - d.amt THEN st.b - d.amt ELSE st.f IN
                      [b |-> nb, f |-> nf, ok |-> TRUE]
                 ELSE [st EXCEPT !.ok = FALSE]
               ELSE IF d.to = h THEN
                 IF d.amt >= 0 THEN [st EXCEPT !.b = st.b + d.amt] ELSE [st EXCEPT !.ok = FALSE]
               ELSE st
             ELSE IF IsEv(e, "Recover") THEN
               LET d == VariantGetUnsafe("Recover", e) IN
               IF d.from # d.to /\ d.amt >= 0 /\ d.prevFrz >= 0 THEN
                 IF d.from = h THEN
                   IF d.amt = st.b /\ d.prevFrz = st.f THEN [b |-> 0, f |-> 0, ok |-> TRUE]
                   ELSE [st EXCEPT !.ok = FALSE]
                 ELSE IF d.to = h THEN [b |-> st.b + d.amt, f |-> st.f + d.prevFrz, ok |-> TRUE]
                 ELSE st
               ELSE [st EXCEPT !.ok = FALSE]
             ELSE IF IsEv(e, "Debit") THEN
               LET d == VariantGetUnsafe("Debit", e) IN
               IF d.tau.src = c /\ d.tau.amt > 0 THEN
                 IF d.tau.from = h THEN
                   IF d.tau.amt <= st.b - st.f THEN [st EXCEPT !.b = st.b - d.tau.amt]
                   ELSE [st EXCEPT !.ok = FALSE]
                 ELSE st
               ELSE [st EXCEPT !.ok = FALSE]
             ELSE IF IsEv(e, "Credit") THEN
               LET d == VariantGetUnsafe("Credit", e) IN
               IF d.tau.dst = c /\ d.tau.amt > 0 THEN
                 IF d.tau.to = h THEN [st EXCEPT !.b = st.b + d.tau.amt] ELSE st
               ELSE [st EXCEPT !.ok = FALSE]
             ELSE IF IsEv(e, "Abort") THEN
               LET d == VariantGetUnsafe("Abort", e) IN
               IF d.tau.dst = c THEN st ELSE [st EXCEPT !.ok = FALSE]
             ELSE IF IsEv(e, "Refund") THEN
               LET d == VariantGetUnsafe("Refund", e) IN
               IF d.tau.src = c /\ d.tau.amt > 0 THEN
                 IF d.tau.from = h THEN [st EXCEPT !.b = st.b + d.tau.amt] ELSE st
               ELSE [st EXCEPT !.ok = FALSE]
             ELSE
               LET d == VariantGetUnsafe("Ext", e) IN
               IF d.r.ch = c /\ (Mode = "lock" => c = "A") /\ d.r.amt > 0 THEN
                 IF d.r.hold = h THEN
                   IF d.prevFrz = st.f /\
                      (IF d.r.kappa = "redeem" THEN d.r.amt <= st.b - st.f ELSE d.r.amt <= st.b)
                   THEN [b |-> st.b - d.r.amt,
                         f |-> IF st.f > st.b - d.r.amt THEN st.b - d.r.amt ELSE st.f,
                         ok |-> TRUE]
                   ELSE [st EXCEPT !.ok = FALSE]
                 ELSE st
               ELSE [st EXCEPT !.ok = FALSE]
           \* @type: ($bst, $ev) => $bst;
           BStep(st, e) ==
             IF ~st.ok THEN st
             ELSE IF IsEv(e, "Debit") THEN
               LET d == VariantGetUnsafe("Debit", e) IN
               IF Mode = "lock" /\ c = "A" THEN [st EXCEPT !.b = st.b + d.tau.amt] ELSE st
             ELSE IF IsEv(e, "Credit") THEN
               LET d == VariantGetUnsafe("Credit", e) IN
               IF Mode = "lock" /\ c = "A" THEN
                 IF d.tau.amt <= st.b THEN [st EXCEPT !.b = st.b - d.tau.amt] ELSE [st EXCEPT !.ok = FALSE]
               ELSE st
             ELSE IF IsEv(e, "Refund") THEN
               LET d == VariantGetUnsafe("Refund", e) IN
               IF Mode = "lock" /\ c = "A" THEN
                 IF d.tau.amt <= st.b THEN [st EXCEPT !.b = st.b - d.tau.amt] ELSE [st EXCEPT !.ok = FALSE]
               ELSE st
             ELSE st
           \* @type: ($nst, $ev) => $nst;
           NStep(st, e) ==
             IF ~st.ok THEN st
             ELSE IF IsEv(e, "Debit") THEN
               LET d == VariantGetUnsafe("Debit", e) IN
               IF G7 => d.tau.n = st.n
               THEN [st EXCEPT !.n = IF G7 THEN st.n + 1 ELSE st.n]
               ELSE [st EXCEPT !.ok = FALSE]
             ELSE IF IsEv(e, "Ext") THEN
               LET d == VariantGetUnsafe("Ext", e) IN
               IF d.r.n = st.xn THEN [st EXCEPT !.xn = st.xn + 1] ELSE [st EXCEPT !.ok = FALSE]
             ELSE st
           bsim == ApaFoldSeqLeft(BStep, [b |-> 0, ok |-> TRUE], log[c])
           nsim == ApaFoldSeqLeft(NStep, [n |-> 0, xn |-> 0, ok |-> TRUE], log[c]) IN
       /\ bsim.ok /\ bal[c][BridgeAcc(c)] = bsim.b
       /\ nsim.ok /\ nonce[c] = nsim.n /\ extNonce[c] = nsim.xn
       /\ \A h \in Holders :
            LET \* @type: ($hst, $ev) => $hst;
                StepOne(st, e) == HStep(h, st, e)
                hsim == ApaFoldSeqLeft(StepOne, [b |-> 0, f |-> 0, ok |-> TRUE], log[c]) IN
            hsim.ok /\ bal[c][h] = hsim.b /\ frz[c][h] = hsim.f
  /\ sumM = LogEvAmt(log["A"], "Mint")
  /\ sumD = LogEvAmt(log["A"], "Debit") + LogEvAmt(log["B"], "Debit")
  /\ sumC = LogEvAmt(log["A"], "Credit") + LogEvAmt(log["B"], "Credit")
  /\ sumRf = LogEvAmt(log["A"], "Refund") + LogEvAmt(log["B"], "Refund")
  /\ sumX = LogEvAmt(log["A"], "Ext") + LogEvAmt(log["B"], "Ext")
  /\ sumAuth = LET \* @type: (Int, Str) => Int;
                   AddA(s, a) == s + authAmt[a]
               IN ApaFoldSet(AddA, 0, AuthIds)
  /\ sumR = LET \* @type: (Int, $extReq) => Int;
                AddR(s, r) == s + r.amt
            IN ApaFoldSet(AddR, 0, settledSet)

ProcConsistent == \A dst \in Chains :
  /\ \A id \in procCredited[dst] :
       \E i \in DOMAIN log[dst] : IsEv(log[dst][i], "Credit") /\ VariantGetUnsafe("Credit", log[dst][i]).tau.id = id
  /\ \A id \in procAborted[dst] :
       \E i \in DOMAIN log[dst] : IsEv(log[dst][i], "Abort") /\ VariantGetUnsafe("Abort", log[dst][i]).tau.id = id
  /\ \A i \in DOMAIN log[dst] :
       /\ (IsEv(log[dst][i], "Credit") => VariantGetUnsafe("Credit", log[dst][i]).tau.id \in procCredited[dst])
       /\ (IsEv(log[dst][i], "Abort") => VariantGetUnsafe("Abort", log[dst][i]).tau.id \in procAborted[dst])

AttestationSoundness == \A att \in net :
  att.finalised =>
    /\ att.src \in Chains
    /\ (att.kind = "Debit" =>
          VariantTag(att.payload) = "PTransfer" /\
          HasFinalEv(att.src, EvDebit(VariantGetUnsafe("PTransfer", att.payload))))
    /\ (att.kind = "Abort" =>
          VariantTag(att.payload) = "PTransfer" /\
          HasFinalEv(att.src, EvAbort(VariantGetUnsafe("PTransfer", att.payload))))
    /\ (att.kind = "Ext" =>
          /\ VariantTag(att.payload) = "PExt"
          /\ \E j \in DOMAIN log[att.src] :
               /\ j <= fin[att.src]
               /\ IsEv(log[att.src][j], "Ext")
               /\ VariantGetUnsafe("Ext", log[att.src][j]).r = VariantGetUnsafe("PExt", att.payload))

IndInv_WFPlus ==
  /\ IndInv_Type
  /\ W0 /\ W1Plus /\ AbortPlus /\ W2Plus /\ W3Plus /\ W4 /\ W5
  /\ ProcConsistent /\ AttestationSoundness /\ LogEventsConsistent

-----------------------------------------------------------------------------
(* Stage C: Accounting Identities, Lemma 1, Theorem 1, Proposition 1 *)

SumBal(c, S) ==
  LET \* @type: (Int, Str) => Int;
      AddB(acc, x) == acc + bal[c][x]
  IN ApaFoldSet(AddB, 0, S)

HolderBalanceSum == SumBal("A", Holders) + SumBal("B", Holders)
WrappedB == SumBal("B", Holders)

InFlightSum == sumD - sumC - sumRf
PendingSum == sumX - sumR
Out == HolderBalanceSum + InFlightSum + PendingSum
Ent == sumAuth - sumR

SumUnminted ==
  LET \* @type: (Int, Str) => Int;
      AddU(acc, a) == acc + (IF a \notin usedA THEN authAmt[a] ELSE 0)
  IN ApaFoldSet(AddU, 0, AuthIds)

IndInv_AccountingDelta ==
  /\ InFlightSum >= 0
  /\ PendingSum >= 0
  /\ HolderBalanceSum = sumM - sumD + sumC + sumRf - sumX
  /\ Out = sumM - sumR
  /\ sumM = sumAuth - SumUnminted
  /\ Ent = Out + SumUnminted
  /\ Out <= Ent
  /\ (Mode = "burn" =>
        /\ sumC + sumRf - sumD + InFlightSum = 0
        /\ bal["A"]["beta_A"] = 0 /\ bal["B"]["beta_B"] = 0)
  /\ (Mode = "lock" =>
        /\ bal["A"]["beta_A"] = WrappedB + InFlightSum
        /\ bal["B"]["beta_B"] = 0)

IndInv_Accounting ==
  /\ IndInv_WFPlus
  /\ IndInv_AccountingDelta

Sup(c) == SumBal(c, Holders) + bal[c][BridgeAcc(c)]
Prop1_Burn == (Mode = "burn") => (Sup("A") + Sup("B") = Out - InFlightSum - PendingSum)
Prop1_Lock == (Mode = "lock") => (Sup("A") + Sup("B") = Out - PendingSum + WrappedB)

-----------------------------------------------------------------------------
(* Initial state, inductive pre-state generators, and transitions a1-a16 *)

Init ==
  /\ bal = [c \in Chains |-> [a \in Accounts(c) |-> 0]]
  /\ frz = [c \in Chains |-> [h \in Holders |-> 0]]
  /\ procCredited = [c \in Chains |-> {}]
  /\ procAborted = [c \in Chains |-> {}]
  /\ usedA = {}
  /\ nonce = [c \in Chains |-> 0]
  /\ extNonce = [c \in Chains |-> 0]
  /\ log = [c \in Chains |-> <<>>]
  /\ fin = [c \in Chains |-> 0]
  /\ authAmt = [a \in AuthIds |-> 0]
  /\ settledSet = {}
  /\ net = {}
  /\ clock = 0
  /\ sumM = 0 /\ sumD = 0 /\ sumC = 0 /\ sumRf = 0 /\ sumX = 0 /\ sumR = 0 /\ sumAuth = 0

CInit_Burn ==
  /\ Holders = ValidHolders /\ AuthIds = ValidAuthIds /\ Mode = "burn"
  /\ G1 = TRUE /\ G2 = TRUE /\ G3 = TRUE /\ G4 = TRUE /\ G5 = TRUE /\ G6 = TRUE /\ G7 = TRUE
CInit_Lock ==
  /\ Holders = ValidHolders /\ AuthIds = ValidAuthIds /\ Mode = "lock"
  /\ G1 = TRUE /\ G2 = TRUE /\ G3 = TRUE /\ G4 = TRUE /\ G5 = TRUE /\ G6 = TRUE /\ G7 = TRUE

\* a1 IssueAuth(alpha, n)
IssueAuth(alpha, n) ==
  /\ alpha \in AuthIds /\ n > 0
  /\ authAmt[alpha] = 0
  /\ authAmt' = [authAmt EXCEPT ![alpha] = n]
  /\ sumAuth' = sumAuth + n
  /\ UNCHANGED <<bal, frz, procCredited, procAborted, usedA, nonce, extNonce, log, fin,
               settledSet, net, clock, sumM, sumD, sumC, sumRf, sumX, sumR>>

\* a2 Mint(alpha, h, n) on chain A
Mint(alpha, h, n) ==
  /\ alpha \in AuthIds /\ h \in Holders /\ n > 0
  /\ G6 => (authAmt[alpha] = n /\ alpha \notin usedA)
  /\ usedA' = usedA \cup {alpha}
  /\ bal' = [bal EXCEPT !["A"][h] = @ + n]
  /\ log' = [log EXCEPT !["A"] = Append(@, EvMint(alpha, h, n))]
  /\ sumM' = sumM + n
  /\ UNCHANGED <<frz, procCredited, procAborted, nonce, extNonce, fin, authAmt, settledSet,
               net, clock, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

\* a3 Xfer(c, h, h', a)
Xfer(c, h, hp, a) ==
  /\ c \in Chains /\ h \in Holders /\ hp \in Holders /\ a >= 0
  /\ G5 => (h \in Holders /\ hp \in Holders)
  /\ a <= bal[c][h] - frz[c][h]
  /\ bal' = IF h = hp THEN bal ELSE [bal EXCEPT ![c][h] = @ - a, ![c][hp] = @ + a]
  /\ log' = [log EXCEPT ![c] = Append(@, EvXfer(h, hp, a))]
  /\ UNCHANGED <<frz, procCredited, procAborted, usedA, nonce, extNonce, fin, authAmt,
               settledSet, net, clock, sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

\* a4 Freeze / Unfreeze
Freeze(c, h, a) ==
  /\ c \in Chains /\ h \in Holders /\ a >= 0
  /\ frz[c][h] + a <= bal[c][h]
  /\ frz' = [frz EXCEPT ![c][h] = @ + a]
  /\ log' = [log EXCEPT ![c] = Append(@, EvFreeze(h, a))]
  /\ UNCHANGED <<bal, procCredited, procAborted, usedA, nonce, extNonce, fin, authAmt,
               settledSet, net, clock, sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

Unfreeze(c, h, a) ==
  /\ c \in Chains /\ h \in Holders /\ a >= 0
  /\ a <= frz[c][h]
  /\ frz' = [frz EXCEPT ![c][h] = @ - a]
  /\ log' = [log EXCEPT ![c] = Append(@, EvUnfreeze(h, a))]
  /\ UNCHANGED <<bal, procCredited, procAborted, usedA, nonce, extNonce, fin, authAmt,
               settledSet, net, clock, sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

\* a5 Force(c, h, h', a)
Force(c, h, hp, a) ==
  /\ c \in Chains /\ a >= 0
  /\ h \in Accounts(c) /\ hp \in Accounts(c)
  /\ G5 => (h \in Holders /\ hp \in Holders)
  /\ h \in Holders /\ hp \in Holders
  /\ a <= bal[c][h]
  /\ bal' = IF h = hp THEN bal ELSE [bal EXCEPT ![c][h] = @ - a, ![c][hp] = @ + a]
  /\ frz' = IF frz[c][h] > bal[c][h] - a THEN [frz EXCEPT ![c][h] = bal[c][h] - a] ELSE frz
  /\ log' = [log EXCEPT ![c] = Append(@, EvForce(h, hp, a, frz[c][h]))]
  /\ UNCHANGED <<procCredited, procAborted, usedA, nonce, extNonce, fin, authAmt,
               settledSet, net, clock, sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

\* a6 Recover(c, h, h')
Recover(c, h, hp) ==
  /\ c \in Chains /\ h \in Holders /\ hp \in Holders /\ h # hp
  /\ LET b == bal[c][h] f == frz[c][h] IN
     /\ bal' = [bal EXCEPT ![c][h] = 0, ![c][hp] = @ + b]
     /\ frz' = [frz EXCEPT ![c][h] = 0, ![c][hp] = @ + f]
     /\ log' = [log EXCEPT ![c] = Append(@, EvRecover(h, hp, b, f))]
  /\ UNCHANGED <<procCredited, procAborted, usedA, nonce, extNonce, fin, authAmt,
               settledSet, net, clock, sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

\* a7 Debit(tau)
Debit(src, from, to, amt, dl, cn) ==
  /\ src \in Chains /\ from \in Holders /\ to \in Holders /\ amt > 0 /\ dl >= 0 /\ cn >= 0
  /\ amt <= bal[src][from] - frz[src][from]
  /\ LET n == IF G7 THEN nonce[src] ELSE cn
         dst == OtherChain(src)
         tau == [id |-> [src |-> src, n |-> n], n |-> n, src |-> src, dst |-> dst,
                 from |-> from, to |-> to, amt |-> amt, dl |-> dl] IN
     /\ nonce' = IF G7 THEN [nonce EXCEPT ![src] = @ + 1] ELSE nonce
     /\ bal' = IF Mode = "lock" /\ src = "A"
               THEN [bal EXCEPT ![src][from] = @ - amt, ![src][BridgeAcc(src)] = @ + amt]
               ELSE [bal EXCEPT ![src][from] = @ - amt]
     /\ log' = [log EXCEPT ![src] = Append(@, EvDebit(tau))]
     /\ sumD' = sumD + amt
  /\ UNCHANGED <<frz, procCredited, procAborted, usedA, extNonce, fin, authAmt,
               settledSet, net, clock, sumM, sumC, sumRf, sumX, sumR, sumAuth>>

\* a8 Credit(tau)
\* @type: ($att) => Bool;
Credit(att) ==
  /\ att \in net /\ att.kind = "Debit" /\ VariantTag(att.payload) = "PTransfer"
  /\ G2 => att.finalised
  /\ LET tau == VariantGetUnsafe("PTransfer", att.payload)
         dst == tau.dst IN
     /\ att.src = tau.src
     /\ G1 => (tau.id \notin procCredited[dst] /\ tau.id \notin procAborted[dst])
     /\ procCredited' = [procCredited EXCEPT ![dst] = @ \cup {tau.id}]
     /\ bal' = IF Mode = "lock" /\ dst = "A"
               THEN [bal EXCEPT ![dst][BridgeAcc(dst)] = @ - tau.amt, ![dst][tau.to] = @ + tau.amt]
               ELSE [bal EXCEPT ![dst][tau.to] = @ + tau.amt]
     /\ log' = [log EXCEPT ![dst] = Append(@, EvCredit(tau))]
     /\ sumC' = sumC + tau.amt
  /\ UNCHANGED <<frz, procAborted, usedA, nonce, extNonce, fin, authAmt,
               settledSet, net, clock, sumM, sumD, sumRf, sumX, sumR, sumAuth>>

\* a9 Abort(tau)
\* @type: ($att) => Bool;
Abort(att) ==
  /\ att \in net /\ att.kind = "Debit" /\ att.finalised /\ VariantTag(att.payload) = "PTransfer"
  /\ LET tau == VariantGetUnsafe("PTransfer", att.payload)
         dst == tau.dst IN
     /\ att.src = tau.src
     /\ clock > tau.dl
     /\ tau.id \notin procCredited[dst] /\ tau.id \notin procAborted[dst]
     /\ procAborted' = [procAborted EXCEPT ![dst] = @ \cup {tau.id}]
     /\ log' = [log EXCEPT ![dst] = Append(@, EvAbort(tau))]
  /\ UNCHANGED <<bal, frz, procCredited, usedA, nonce, extNonce, fin, authAmt,
               settledSet, net, clock, sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

\* a10 Refund(tau)
\* @type: ($transfer, $att) => Bool;
Refund(tau, att) ==
  /\ LET src == tau.src IN
     /\ HasEv(log[src], EvDebit(tau))
     /\ ~HasEv(log[src], EvRefund(tau))
     /\ IF G3
        THEN att \in net /\ att.kind = "Abort" /\ VariantTag(att.payload) = "PTransfer"
             /\ att.src = tau.dst /\ VariantGetUnsafe("PTransfer", att.payload) = tau /\ att.finalised
        ELSE clock > tau.dl
     /\ bal' = IF Mode = "lock" /\ src = "A"
               THEN [bal EXCEPT ![src][BridgeAcc(src)] = @ - tau.amt, ![src][tau.from] = @ + tau.amt]
               ELSE [bal EXCEPT ![src][tau.from] = @ + tau.amt]
     /\ log' = [log EXCEPT ![src] = Append(@, EvRefund(tau))]
     /\ sumRf' = sumRf + tau.amt
  /\ UNCHANGED <<frz, procCredited, procAborted, usedA, nonce, extNonce, fin, authAmt,
               settledSet, net, clock, sumM, sumD, sumC, sumX, sumR, sumAuth>>

\* a11 Ext(r)
Ext(ch, hold, amt, kappa) ==
  /\ ch \in Chains /\ hold \in Holders /\ amt > 0 /\ kappa \in {"redeem", "cancel"}
  /\ Mode = "lock" => ch = "A"
  /\ IF kappa = "redeem" THEN amt <= bal[ch][hold] - frz[ch][hold] ELSE amt <= bal[ch][hold]
  /\ LET r == [ch |-> ch, n |-> extNonce[ch], hold |-> hold, amt |-> amt, kappa |-> kappa] IN
     /\ extNonce' = [extNonce EXCEPT ![ch] = @ + 1]
     /\ bal' = [bal EXCEPT ![ch][hold] = @ - amt]
     /\ frz' = IF frz[ch][hold] > bal[ch][hold] - amt THEN [frz EXCEPT ![ch][hold] = bal[ch][hold] - amt] ELSE frz
     /\ log' = [log EXCEPT ![ch] = Append(@, EvExt(r, frz[ch][hold]))]
     /\ sumX' = sumX + amt
  /\ UNCHANGED <<procCredited, procAborted, usedA, nonce, fin, authAmt,
               settledSet, net, clock, sumM, sumD, sumC, sumRf, sumR, sumAuth>>

\* a12 Settle(r)
\* @type: ($att) => Bool;
Settle(att) ==
  /\ att \in net /\ att.kind = "Ext" /\ VariantTag(att.payload) = "PExt"
  /\ G4 => att.finalised
  /\ LET r == VariantGetUnsafe("PExt", att.payload) IN
     /\ att.src = r.ch
     /\ r \notin settledSet
     /\ settledSet' = settledSet \cup {r}
     /\ sumR' = sumR + r.amt
  /\ UNCHANGED <<bal, frz, procCredited, procAborted, usedA, nonce, extNonce, log, fin,
               authAmt, net, clock, sumM, sumD, sumC, sumRf, sumX, sumAuth>>

\* a13 Finalise(c, nf)
Finalise(c, nf) ==
  /\ c \in Chains /\ fin[c] <= nf /\ nf <= Len(log[c])
  /\ fin' = [fin EXCEPT ![c] = nf]
  /\ UNCHANGED <<bal, frz, procCredited, procAborted, usedA, nonce, extNonce, log, authAmt,
               settledSet, net, clock, sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

\* a14 ReorgStep(c)
ReorgStep(c) ==
  /\ c \in Chains /\ Len(log[c]) > fin[c]
  /\ LET ev == log[c][Len(log[c])] IN
     /\ log' = [log EXCEPT ![c] = SubSeq(@, 1, Len(@) - 1)]
     /\ IF IsEv(ev, "Mint") THEN
          LET d == VariantGetUnsafe("Mint", ev) IN
          /\ bal' = [bal EXCEPT !["A"][d.h] = @ - d.amt]
          /\ usedA' = usedA \ {d.alpha}
          /\ sumM' = sumM - d.amt
          /\ UNCHANGED <<frz, procCredited, procAborted, nonce, extNonce, sumD, sumC, sumRf, sumX>>
        ELSE IF IsEv(ev, "Xfer") THEN
          LET d == VariantGetUnsafe("Xfer", ev) IN
          /\ bal' = IF d.from = d.to THEN bal ELSE [bal EXCEPT ![c][d.from] = @ + d.amt, ![c][d.to] = @ - d.amt]
          /\ UNCHANGED <<frz, procCredited, procAborted, usedA, nonce, extNonce, sumM, sumD, sumC, sumRf, sumX>>
        ELSE IF IsEv(ev, "Freeze") THEN
          LET d == VariantGetUnsafe("Freeze", ev) IN
          /\ frz' = [frz EXCEPT ![c][d.h] = @ - d.amt]
          /\ UNCHANGED <<bal, procCredited, procAborted, usedA, nonce, extNonce, sumM, sumD, sumC, sumRf, sumX>>
        ELSE IF IsEv(ev, "Unfreeze") THEN
          LET d == VariantGetUnsafe("Unfreeze", ev) IN
          /\ frz' = [frz EXCEPT ![c][d.h] = @ + d.amt]
          /\ UNCHANGED <<bal, procCredited, procAborted, usedA, nonce, extNonce, sumM, sumD, sumC, sumRf, sumX>>
        ELSE IF IsEv(ev, "Force") THEN
          LET d == VariantGetUnsafe("Force", ev) IN
          /\ bal' = IF d.from = d.to THEN bal ELSE [bal EXCEPT ![c][d.from] = @ + d.amt, ![c][d.to] = @ - d.amt]
          /\ frz' = [frz EXCEPT ![c][d.from] = d.prevFrz]
          /\ UNCHANGED <<procCredited, procAborted, usedA, nonce, extNonce, sumM, sumD, sumC, sumRf, sumX>>
        ELSE IF IsEv(ev, "Recover") THEN
          LET d == VariantGetUnsafe("Recover", ev) IN
          /\ bal' = [bal EXCEPT ![c][d.from] = d.amt, ![c][d.to] = @ - d.amt]
          /\ frz' = [frz EXCEPT ![c][d.from] = d.prevFrz, ![c][d.to] = @ - d.prevFrz]
          /\ UNCHANGED <<procCredited, procAborted, usedA, nonce, extNonce, sumM, sumD, sumC, sumRf, sumX>>
        ELSE IF IsEv(ev, "Debit") THEN
          LET d == VariantGetUnsafe("Debit", ev) IN
          /\ bal' = IF Mode = "lock" /\ c = "A"
                    THEN [bal EXCEPT ![c][d.tau.from] = @ + d.tau.amt, ![c][BridgeAcc(c)] = @ - d.tau.amt]
                    ELSE [bal EXCEPT ![c][d.tau.from] = @ + d.tau.amt]
          /\ nonce' = IF G7 THEN [nonce EXCEPT ![c] = d.tau.n] ELSE nonce
          /\ sumD' = sumD - d.tau.amt
          /\ UNCHANGED <<frz, procCredited, procAborted, usedA, extNonce, sumM, sumC, sumRf, sumX>>
        ELSE IF IsEv(ev, "Credit") THEN
          LET d == VariantGetUnsafe("Credit", ev) IN
          /\ bal' = IF Mode = "lock" /\ c = "A"
                    THEN [bal EXCEPT ![c][BridgeAcc(c)] = @ + d.tau.amt, ![c][d.tau.to] = @ - d.tau.amt]
                    ELSE [bal EXCEPT ![c][d.tau.to] = @ - d.tau.amt]
          /\ procCredited' = [procCredited EXCEPT ![c] = @ \ {d.tau.id}]
          /\ sumC' = sumC - d.tau.amt
          /\ UNCHANGED <<frz, procAborted, usedA, nonce, extNonce, sumM, sumD, sumRf, sumX>>
        ELSE IF IsEv(ev, "Abort") THEN
          LET d == VariantGetUnsafe("Abort", ev) IN
          /\ procAborted' = [procAborted EXCEPT ![c] = @ \ {d.tau.id}]
          /\ UNCHANGED <<bal, frz, procCredited, usedA, nonce, extNonce, sumM, sumD, sumC, sumRf, sumX>>
        ELSE IF IsEv(ev, "Refund") THEN
          LET d == VariantGetUnsafe("Refund", ev) IN
          /\ bal' = IF Mode = "lock" /\ c = "A"
                    THEN [bal EXCEPT ![c][BridgeAcc(c)] = @ + d.tau.amt, ![c][d.tau.from] = @ - d.tau.amt]
                    ELSE [bal EXCEPT ![c][d.tau.from] = @ - d.tau.amt]
          /\ sumRf' = sumRf - d.tau.amt
          /\ UNCHANGED <<frz, procCredited, procAborted, usedA, nonce, extNonce, sumM, sumD, sumC, sumX>>
        ELSE
          LET d == VariantGetUnsafe("Ext", ev) IN
          /\ bal' = [bal EXCEPT ![c][d.r.hold] = @ + d.r.amt]
          /\ frz' = [frz EXCEPT ![c][d.r.hold] = d.prevFrz]
          /\ extNonce' = [extNonce EXCEPT ![c] = d.r.n]
          /\ sumX' = sumX - d.r.amt
          /\ UNCHANGED <<procCredited, procAborted, usedA, nonce, sumM, sumD, sumC, sumRf>>
  /\ UNCHANGED <<fin, authAmt, settledSet, net, clock, sumR, sumAuth>>

\* a15 Attest
AttestFinal(c, i) ==
  /\ c \in Chains /\ i \in 1..fin[c]
  /\ LET ev == log[c][i] IN
     /\ VariantTag(ev) \in {"Debit", "Abort", "Ext"}
     /\ LET pay == IF IsEv(ev, "Debit") THEN Variant("PTransfer", VariantGetUnsafe("Debit", ev).tau)
                   ELSE IF IsEv(ev, "Abort") THEN Variant("PTransfer", VariantGetUnsafe("Abort", ev).tau)
                   ELSE Variant("PExt", VariantGetUnsafe("Ext", ev).r) IN
        net' = net \cup {[kind |-> VariantTag(ev), src |-> c, payload |-> pay, finalised |-> TRUE]}
  /\ UNCHANGED <<bal, frz, procCredited, procAborted, usedA, nonce, extNonce, log, fin,
               authAmt, settledSet, clock, sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

AttestTentative(c, i) ==
  /\ c \in Chains /\ i \in (fin[c] + 1)..Len(log[c])
  /\ LET ev == log[c][i] IN
     /\ VariantTag(ev) \in {"Debit", "Abort", "Ext"}
     /\ LET pay == IF IsEv(ev, "Debit") THEN Variant("PTransfer", VariantGetUnsafe("Debit", ev).tau)
                   ELSE IF IsEv(ev, "Abort") THEN Variant("PTransfer", VariantGetUnsafe("Abort", ev).tau)
                   ELSE Variant("PExt", VariantGetUnsafe("Ext", ev).r) IN
        net' = net \cup {[kind |-> VariantTag(ev), src |-> c, payload |-> pay, finalised |-> FALSE]}
  /\ UNCHANGED <<bal, frz, procCredited, procAborted, usedA, nonce, extNonce, log, fin,
               authAmt, settledSet, clock, sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

\* a16 Tick
Tick(dt) ==
  /\ dt > 0
  /\ clock' = clock + dt
  /\ UNCHANGED <<bal, frz, procCredited, procAborted, usedA, nonce, extNonce, log, fin,
               authAmt, settledSet, net, sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

Next ==
  \/ \E alpha \in AuthIds : \E n \in {Gen(1)} : IssueAuth(alpha, n)
  \/ \E alpha \in AuthIds, h \in Holders : \E n \in {Gen(1)} : Mint(alpha, h, n)
  \/ \E c \in Chains, h, hp \in Holders : \E a \in {Gen(1)} : Xfer(c, h, hp, a)
  \/ \E c \in Chains, h \in Holders : \E a \in {Gen(1)} : Freeze(c, h, a) \/ Unfreeze(c, h, a)
  \/ \E c \in Chains : \E h, hp \in Accounts(c) : \E a \in {Gen(1)} : Force(c, h, hp, a)
  \/ \E c \in Chains, h, hp \in Holders : Recover(c, h, hp)
  \/ \E src \in Chains, from, to \in Holders : \E amt \in {Gen(1)}, dl \in {Gen(1)}, cn \in {Gen(1)} :
       Debit(src, from, to, amt, dl, cn)
  \/ \E att \in net : Credit(att) \/ Abort(att) \/ Settle(att)
  \/ \E c \in Chains : \E i \in DOMAIN log[c] :
       IsEv(log[c][i], "Debit") /\
       \E att \in net : Refund(VariantGetUnsafe("Debit", log[c][i]).tau, att)
  \/ \E ch \in Chains, hold \in Holders, kappa \in {"redeem", "cancel"} : \E amt \in {Gen(1)} :
       Ext(ch, hold, amt, kappa)
  \/ \E c \in Chains : \E nf \in {Gen(1)} : Finalise(c, nf)
  \/ \E c \in Chains : ReorgStep(c)
  \/ \E c \in Chains : \E i \in DOMAIN log[c] : AttestFinal(c, i) \/ AttestTentative(c, i)
  \/ \E dt \in {Gen(1)} : Tick(dt)

ForwardNext ==
  \/ \E alpha \in AuthIds : \E n \in {Gen(1)} : IssueAuth(alpha, n)
  \/ \E alpha \in AuthIds, h \in Holders : \E n \in {Gen(1)} : Mint(alpha, h, n)
  \/ \E c \in Chains, h, hp \in Holders : \E a \in {Gen(1)} : Xfer(c, h, hp, a)
  \/ \E c \in Chains, h \in Holders : \E a \in {Gen(1)} : Freeze(c, h, a) \/ Unfreeze(c, h, a)
  \/ \E c \in Chains : \E h, hp \in Accounts(c) : \E a \in {Gen(1)} : Force(c, h, hp, a)
  \/ \E c \in Chains, h, hp \in Holders : Recover(c, h, hp)
  \/ \E src \in Chains, from, to \in Holders : \E amt \in {Gen(1)}, dl \in {Gen(1)}, cn \in {Gen(1)} :
       Debit(src, from, to, amt, dl, cn)
  \/ \E att \in net : Credit(att) \/ Abort(att) \/ Settle(att)
  \/ \E c \in Chains : \E i \in DOMAIN log[c] :
       IsEv(log[c][i], "Debit") /\
       \E att \in net : Refund(VariantGetUnsafe("Debit", log[c][i]).tau, att)
  \/ \E ch \in Chains, hold \in Holders, kappa \in {"redeem", "cancel"} : \E amt \in {Gen(1)} :
       Ext(ch, hold, amt, kappa)
  \/ \E c \in Chains : \E nf \in {Gen(1)} : Finalise(c, nf)
  \/ \E c \in Chains : \E i \in DOMAIN log[c] : AttestFinal(c, i) \/ AttestTentative(c, i)
  \/ \E dt \in {Gen(1)} : Tick(dt)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Symbolic inductive state generators for Apalache --length=1 checks *)

\* @type: $ev;
SymEv ==
  LET k == Gen(1) IN
  IF k = 0 THEN EvMint(Gen(1), Gen(1), Gen(1))
  ELSE IF k = 1 THEN EvXfer(Gen(1), Gen(1), Gen(1))
  ELSE IF k = 2 THEN EvFreeze(Gen(1), Gen(1))
  ELSE IF k = 3 THEN EvUnfreeze(Gen(1), Gen(1))
  ELSE IF k = 4 THEN EvForce(Gen(1), Gen(1), Gen(1), Gen(1))
  ELSE IF k = 5 THEN EvRecover(Gen(1), Gen(1), Gen(1), Gen(1))
  ELSE IF k = 6 THEN EvDebit([id |-> [src |-> Gen(1), n |-> Gen(1)], n |-> Gen(1), src |-> Gen(1), dst |-> Gen(1), from |-> Gen(1), to |-> Gen(1), amt |-> Gen(1), dl |-> Gen(1)])
  ELSE IF k = 7 THEN EvCredit([id |-> [src |-> Gen(1), n |-> Gen(1)], n |-> Gen(1), src |-> Gen(1), dst |-> Gen(1), from |-> Gen(1), to |-> Gen(1), amt |-> Gen(1), dl |-> Gen(1)])
  ELSE IF k = 8 THEN EvAbort([id |-> [src |-> Gen(1), n |-> Gen(1)], n |-> Gen(1), src |-> Gen(1), dst |-> Gen(1), from |-> Gen(1), to |-> Gen(1), amt |-> Gen(1), dl |-> Gen(1)])
  ELSE IF k = 9 THEN EvRefund([id |-> [src |-> Gen(1), n |-> Gen(1)], n |-> Gen(1), src |-> Gen(1), dst |-> Gen(1), from |-> Gen(1), to |-> Gen(1), amt |-> Gen(1), dl |-> Gen(1)])
  ELSE EvExt([ch |-> Gen(1), n |-> Gen(1), hold |-> Gen(1), amt |-> Gen(1), kappa |-> Gen(1)], Gen(1))

InitSymBase ==
  /\ \E lA \in {<<>>, <<SymEv>>},
        lB \in {<<>>, <<SymEv>>} :
       log = [c \in Chains |-> IF c = "A" THEN lA ELSE lB]
  /\ bal = Gen(3)
  /\ frz = Gen(3)
  /\ procCredited = Gen(3)
  /\ procAborted = Gen(3)
  /\ usedA = Gen(2)
  /\ nonce = Gen(2)
  /\ extNonce = Gen(2)
  /\ fin = Gen(2)
  /\ authAmt = Gen(2)
  /\ settledSet = Gen(2)
  /\ net = Gen(2)
  /\ clock \in {Gen(1)}
  /\ sumM \in {Gen(1)} /\ sumD \in {Gen(1)} /\ sumC \in {Gen(1)}
  /\ sumRf \in {Gen(1)} /\ sumX \in {Gen(1)} /\ sumR \in {Gen(1)} /\ sumAuth \in {Gen(1)}

InitInd_StageA == InitSymBase /\ IndInv_Type
InitInd_StageB == InitSymBase /\ IndInv_WFPlus
InitInd_StageC == InitSymBase /\ IndInv_Accounting

=============================================================================
