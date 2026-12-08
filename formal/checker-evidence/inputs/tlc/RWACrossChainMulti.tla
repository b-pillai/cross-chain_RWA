---------------------- MODULE RWACrossChainMulti ----------------------
(*
  Generalized Formal Model of Cross-Chain RWA Claim Integrity
  (D8 recipient eligibility, D9 non-unit amounts {1, 2}, and Section VIII-D:
   N > 2 chains + multi-chain native issuance with guard G8).

  Extends RWACrossChainInductive.tla in three directions:
    1. D8 (Eligibility): `elig[c]` tracks eligible holders per chain, updated via
       `SetEligible(c, h, ok)`, and enforced by `Mint`, `Xfer`, `Force`, `Recover`,
       and `Credit` (and omitted on `Refund`, matching D8/D10).
    2. D9 (Non-unit amounts): `Amounts` constant (e.g. {1, 2} for TLC, or Nat \ {0}
       for Apalache) enables partial transfers, partial freezes, and partial extinctions.
    3. Section VIII-D (N > 2 chains & multi-chain native issuance):
       - Arbitrary finite `Chains` (e.g. {"A", "B", "C"}).
       - Transfers target any `dst \in Chains \ {src}`.
       - `IssuanceChains \subseteq Chains` may natively mint from `Auth`.
       - Guard `G8` (cross-chain authorization uniqueness): binds each authorization
         `alpha` in `Auth` to a single target chain `auth[alpha].ch` (or single-chain
         atomic claim in R) so `alpha` cannot be minted on two chains simultaneously.
         Removing `G8` with |IssuanceChains| >= 2 admits CE8 (cross-chain double-mint).
*)

EXTENDS Integers, Sequences, FiniteSets, TLC

CONSTANTS
  Chains,           \* finite set of chains, e.g. {"A", "B", "C"} (|Chains| >= 2)
  Holders,          \* finite set of investor accounts H
  Amounts,          \* admissible issuance/transfer/extinction amounts (e.g. {1, 2})
  Mode,             \* "burn" or "lock"
  HomeChain,        \* designated escrow chain in "lock" mode (e.g. "A")
  IssuanceChains,   \* subset of Chains allowed to perform native Mint (e.g. Chains in burn mode)
  G1, G2, G3, G4, G5, G6, G7, G8  \* Guard flags (G8 = cross-chain auth uniqueness)

BridgeAcc(c) == "beta_" \o c
Accounts(c) == Holders \cup {BridgeAcc(c)}

VARIABLES
  bal,          \* [c \in Chains -> [Accounts(c) -> Nat]]
  frz,          \* [c \in Chains -> [Holders -> Nat]]
  elig,         \* [c \in Chains -> SUBSET Holders]  (D8)
  proc,         \* [c \in Chains -> [id -> {"credited", "aborted"}]]
  used,         \* [c \in Chains -> SUBSET AuthIds] (local per-chain usedAuth)
  nonce,        \* [c \in Chains -> Nat]
  extNonce,     \* [c \in Chains -> Nat]
  log,          \* [c \in Chains -> Seq(Event)]
  fin,          \* [c \in Chains -> Nat]
  auth,         \* [alpha -> [ch |-> c, amt |-> n]]
  settledSet,   \* set of settled extinction request records
  net,          \* set of attestations
  clock,        \* Nat
  sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth

vars == <<bal, frz, elig, proc, used, nonce, extNonce, log, fin, auth, settledSet,
          net, clock, sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

-----------------------------------------------------------------------------
(* Type invariants and Stage A *)

TypeOK ==
  /\ \A c \in Chains :
       /\ fin[c] \in Nat /\ fin[c] <= Len(log[c])
       /\ nonce[c] \in Nat /\ extNonce[c] \in Nat
       /\ elig[c] \subseteq Holders
       /\ \A a \in Accounts(c) : bal[c][a] \in Nat
       /\ \A h \in Holders : frz[c][h] \in Nat /\ frz[c][h] <= bal[c][h]
  /\ clock \in Nat
  /\ sumM \in Nat /\ sumD \in Nat /\ sumC \in Nat
  /\ sumRf \in Nat /\ sumX \in Nat /\ sumR \in Nat /\ sumAuth \in Nat

FinalPrefix(c) == SubSeq(log[c], 1, fin[c])
HasEvent(seq, ev) == \E i \in 1..Len(seq) : seq[i] = ev

IndInv_Type ==
  /\ TypeOK
  /\ (G7 => \A c \in Chains : \A i \in 1..Len(log[c]) :
        log[c][i].tag = "Debit" => log[c][i].tau.n < nonce[c])
  /\ \A c \in Chains : \A i \in 1..Len(log[c]) :
        log[c][i].tag = "Ext" => log[c][i].r.n < extNonce[c]

-----------------------------------------------------------------------------
(* Stage B: Well-Formedness WF+ over N chains and multi-chain issuance *)

W0 == \A c \in Chains : \A i, j \in 1..Len(log[c]) :
  (log[c][i].tag = "Debit" /\ log[c][j].tag = "Debit" /\
   log[c][i].tau.id = log[c][j].tau.id) => i = j

W1Plus == \A dst \in Chains : \A i \in 1..Len(log[dst]) :
  log[dst][i].tag = "Credit" =>
    LET tau == log[dst][i].tau IN
    /\ tau.dst = dst
    /\ HasEvent(FinalPrefix(tau.src), [tag |-> "Debit", tau |-> tau])
    /\ \A j \in 1..Len(log[dst]) :
         (log[dst][j].tag = "Credit" /\ log[dst][j].tau.id = tau.id) => i = j

AbortPlus == \A dst \in Chains : \A i \in 1..Len(log[dst]) :
  log[dst][i].tag = "Abort" =>
    LET tau == log[dst][i].tau IN
    /\ tau.dst = dst
    /\ HasEvent(FinalPrefix(tau.src), [tag |-> "Debit", tau |-> tau])
    /\ \A j \in 1..Len(log[dst]) :
         (log[dst][j].tag = "Abort" /\ log[dst][j].tau.id = tau.id) => i = j
    /\ ~\E j \in 1..Len(log[dst]) :
         log[dst][j].tag = "Credit" /\ log[dst][j].tau.id = tau.id

W2Plus == \A src \in Chains : \A i \in 1..Len(log[src]) :
  log[src][i].tag = "Refund" =>
    LET tau == log[src][i].tau IN
    /\ tau.src = src
    /\ HasEvent(FinalPrefix(tau.src), [tag |-> "Debit", tau |-> tau])
    /\ HasEvent(FinalPrefix(tau.dst), [tag |-> "Abort", tau |-> tau])
    /\ ~\E j \in 1..Len(log[tau.dst]) :
         log[tau.dst][j].tag = "Credit" /\ log[tau.dst][j].tau.id = tau.id
    /\ \A j \in 1..Len(log[src]) :
         (log[src][j].tag = "Refund" /\ log[src][j].tau.id = tau.id) => i = j

W3Plus == \A r \in settledSet :
  \E j \in 1..Len(FinalPrefix(r.ch)) :
    FinalPrefix(r.ch)[j].tag = "Ext" /\ FinalPrefix(r.ch)[j].r = r

\* W4 (multi-chain): every Mint on c has a matching authorization in auth, and alpha is
\* minted at most once GLOBALLY across all c \in Chains (requires G6 and G8).
W4_Multi ==
  /\ \A c \in Chains : \A i \in 1..Len(log[c]) :
       log[c][i].tag = "Mint" =>
         LET ev == log[c][i] IN
         /\ ev.alpha \in DOMAIN auth
         /\ auth[ev.alpha].amt = ev.amt
         /\ auth[ev.alpha].ch = c
         /\ ev.alpha \in used[c]
         /\ \A c2 \in Chains : \A j \in 1..Len(log[c2]) :
              (log[c2][j].tag = "Mint" /\ log[c2][j].alpha = ev.alpha) => (c2 = c /\ j = i)

W5 == \A c \in Chains : \A i \in 1..Len(log[c]) :
  LET ev == log[c][i] IN
  /\ (ev.tag = "Xfer" => ev.from \in Holders /\ ev.to \in Holders)
  /\ (ev.tag = "Force" => ev.from \in Holders /\ ev.to \in Holders)
  /\ (ev.tag = "Recover" => ev.from \in Holders /\ ev.to \in Holders)
  /\ (ev.tag = "Ext" => ev.r.hold \in Holders)

ProcConsistent == \A dst \in Chains : \A id \in DOMAIN proc[dst] :
  /\ (proc[dst][id] = "credited" <=>
        \E i \in 1..Len(log[dst]) : log[dst][i].tag = "Credit" /\ log[dst][i].tau.id = id)
  /\ (proc[dst][id] = "aborted" <=>
        \E i \in 1..Len(log[dst]) : log[dst][i].tag = "Abort" /\ log[dst][i].tau.id = id)

AttestationSoundness == \A att \in net :
  att.finalised =>
    \/ (att.kind = "Debit" /\ HasEvent(FinalPrefix(att.src), [tag |-> "Debit", tau |-> att.payload]))
    \/ (att.kind = "Abort" /\ HasEvent(FinalPrefix(att.src), [tag |-> "Abort", tau |-> att.payload]))
    \/ (att.kind = "Ext"   /\ \E j \in 1..Len(FinalPrefix(att.src)) :
          FinalPrefix(att.src)[j].tag = "Ext" /\ FinalPrefix(att.src)[j].r = att.payload)

IndInv_WFPlus ==
  /\ IndInv_Type
  /\ W0 /\ W1Plus /\ AbortPlus /\ W2Plus /\ W3Plus /\ W4_Multi /\ W5
  /\ ProcConsistent /\ AttestationSoundness

-----------------------------------------------------------------------------
(* Stage C: Accounting over N chains *)

RECURSIVE SumHolderOnChain(_, _)
SumHolderOnChain(c, S) ==
  IF S = {} THEN 0
  ELSE LET x == CHOOSE y \in S : TRUE
       IN bal[c][x] + SumHolderOnChain(c, S \ {x})

RECURSIVE SumHoldersAllChains(_, _)
SumHoldersAllChains(Cs, S) ==
  IF Cs = {} THEN 0
  ELSE LET c == CHOOSE y \in Cs : TRUE
       IN SumHolderOnChain(c, S) + SumHoldersAllChains(Cs \ {c}, S)

HolderBalanceSum == SumHoldersAllChains(Chains, Holders)
WrappedNonHome == SumHoldersAllChains(Chains \ {HomeChain}, Holders)

InFlightSum == sumD - sumC - sumRf
PendingSum  == sumX - sumR
Out == HolderBalanceSum + InFlightSum + PendingSum
Ent == sumAuth - sumR

AllUsed == UNION {used[c] : c \in Chains}

RECURSIVE SumUnminted(_)
SumUnminted(Alphas) ==
  IF Alphas = {} THEN 0
  ELSE LET a == CHOOSE x \in Alphas : TRUE
           add == IF a \notin AllUsed THEN auth[a].amt ELSE 0
       IN add + SumUnminted(Alphas \ {a})

\* Multi-chain J: in lock mode (with issuance/extinction on HomeChain), HomeChain's escrow
\* backs all wrapped balances on non-home chains plus all in-flight transfers.
J_Multi ==
  IF Mode = "burn"
  THEN \A c \in Chains : bal[c][BridgeAcc(c)] = 0
  ELSE /\ bal[HomeChain][BridgeAcc(HomeChain)] = WrappedNonHome + InFlightSum
       /\ \A c \in Chains \ {HomeChain} : bal[c][BridgeAcc(c)] = 0

IndInv_Accounting ==
  /\ IndInv_WFPlus
  /\ HolderBalanceSum = sumM - sumD + sumC + sumRf - sumX
  /\ Out = sumM - sumR
  /\ sumM = sumAuth - SumUnminted(DOMAIN auth)
  /\ Ent = Out + SumUnminted(DOMAIN auth)
  /\ Out <= Ent
  /\ J_Multi

I1_ClaimConservation == Out <= Ent
I1_Strong == (Ent = Out + SumUnminted(DOMAIN auth))

-----------------------------------------------------------------------------
(* Initial state and transitions a1-a16 + SetEligible *)

Init ==
  /\ bal = [c \in Chains |-> [a \in Accounts(c) |-> 0]]
  /\ frz = [c \in Chains |-> [h \in Holders |-> 0]]
  /\ elig = [c \in Chains |-> Holders]
  /\ proc = [c \in Chains |-> <<>>]
  /\ used = [c \in Chains |-> {}]
  /\ nonce = [c \in Chains |-> 0]
  /\ extNonce = [c \in Chains |-> 0]
  /\ log = [c \in Chains |-> <<>>]
  /\ fin = [c \in Chains |-> 0]
  /\ auth = <<>>
  /\ settledSet = {}
  /\ net = {}
  /\ clock = 0
  /\ sumM = 0 /\ sumD = 0 /\ sumC = 0 /\ sumRf = 0 /\ sumX = 0 /\ sumR = 0 /\ sumAuth = 0

\* D8: Administrative eligibility toggle
SetEligible(c, h, ok) ==
  /\ c \in Chains /\ h \in Holders /\ ok \in BOOLEAN
  /\ elig' = [elig EXCEPT ![c] = IF ok THEN @ \cup {h} ELSE @ \ {h}]
  /\ UNCHANGED <<bal, frz, proc, used, nonce, extNonce, log, fin, auth, settledSet,
               net, clock, sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

\* a1 IssueAuth(alpha, dst, n): binds alpha to target chain dst \in IssuanceChains
IssueAuth(alpha, dst, n) ==
  /\ dst \in IssuanceChains /\ n \in Amounts /\ n > 0
  /\ alpha \notin DOMAIN auth
  /\ auth' = auth @@ (alpha :> [ch |-> dst, amt |-> n])
  /\ sumAuth' = sumAuth + n
  /\ UNCHANGED <<bal, frz, elig, proc, used, nonce, extNonce, log, fin, settledSet,
               net, clock, sumM, sumD, sumC, sumRf, sumX, sumR>>

\* a2 Mint(alpha, c, h, n): G6 checks auth & local used[c]; G8 checks auth[alpha].ch = c
Mint(alpha, c, h, n) ==
  /\ c \in IssuanceChains /\ h \in Holders /\ n \in Amounts /\ n > 0
  /\ h \in elig[c]
  /\ G6 => (alpha \in DOMAIN auth /\ auth[alpha].amt = n /\ alpha \notin used[c])
  /\ G8 => (alpha \in DOMAIN auth /\ auth[alpha].ch = c)
  /\ used' = [used EXCEPT ![c] = @ \cup {alpha}]
  /\ bal' = [bal EXCEPT ![c][h] = @ + n]
  /\ log' = [log EXCEPT ![c] = Append(@, [tag |-> "Mint", alpha |-> alpha, h |-> h, amt |-> n])]
  /\ sumM' = sumM + n
  /\ UNCHANGED <<frz, elig, proc, nonce, extNonce, fin, auth, settledSet, net, clock,
               sumD, sumC, sumRf, sumX, sumR, sumAuth>>

\* a3 Xfer(c, h, h', a): D8 checks h' \in elig[c]
Xfer(c, h, hp, a) ==
  /\ c \in Chains /\ h \in Holders /\ hp \in Holders /\ a \in Amounts
  /\ hp \in elig[c]
  /\ G5 => (h \in Holders /\ hp \in Holders)
  /\ a <= bal[c][h] - frz[c][h]
  /\ bal' = [bal EXCEPT ![c][h] = @ - a, ![c][hp] = @ + a]
  /\ log' = [log EXCEPT ![c] = Append(@, [tag |-> "Xfer", from |-> h, to |-> hp, amt |-> a])]
  /\ UNCHANGED <<frz, elig, proc, used, nonce, extNonce, fin, auth, settledSet, net, clock,
               sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

\* a4 Freeze / Unfreeze
Freeze(c, h, a) ==
  /\ c \in Chains /\ h \in Holders /\ a \in Amounts
  /\ frz[c][h] + a <= bal[c][h]
  /\ frz' = [frz EXCEPT ![c][h] = @ + a]
  /\ log' = [log EXCEPT ![c] = Append(@, [tag |-> "Freeze", h |-> h, amt |-> a])]
  /\ UNCHANGED <<bal, elig, proc, used, nonce, extNonce, fin, auth, settledSet, net, clock,
               sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

Unfreeze(c, h, a) ==
  /\ c \in Chains /\ h \in Holders /\ a \in Amounts
  /\ a <= frz[c][h]
  /\ frz' = [frz EXCEPT ![c][h] = @ - a]
  /\ log' = [log EXCEPT ![c] = Append(@, [tag |-> "Unfreeze", h |-> h, amt |-> a])]
  /\ UNCHANGED <<bal, elig, proc, used, nonce, extNonce, fin, auth, settledSet, net, clock,
               sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

\* a5 Force(c, h, h', a): D12 checks recipient eligibility
Force(c, h, hp, a) ==
  /\ c \in Chains /\ a \in Amounts
  /\ h \in Accounts(c) /\ hp \in Accounts(c)
  /\ (hp \in Holders => hp \in elig[c])
  /\ G5 => (h \in Holders /\ hp \in Holders)
  /\ a <= bal[c][h]
  /\ bal' = [bal EXCEPT ![c][h] = @ - a, ![c][hp] = @ + a]
  /\ frz' = IF h \in Holders /\ frz[c][h] > bal[c][h] - a
            THEN [frz EXCEPT ![c][h] = bal[c][h] - a]
            ELSE frz
  /\ log' = [log EXCEPT ![c] = Append(@, [tag |-> "Force", from |-> h, to |-> hp, amt |-> a,
                                          prevFrz |-> IF h \in Holders THEN frz[c][h] ELSE 0])]
  /\ UNCHANGED <<elig, proc, used, nonce, extNonce, fin, auth, settledSet, net, clock,
               sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

\* a6 Recover(c, h, h'): D12 checks replacement eligibility
Recover(c, h, hp) ==
  /\ c \in Chains /\ h \in Holders /\ hp \in Holders /\ h # hp
  /\ hp \in elig[c]
  /\ G5 => (h \in Holders /\ hp \in Holders)
  /\ LET b == bal[c][h]
         f == frz[c][h] IN
     /\ bal' = [bal EXCEPT ![c][h] = 0, ![c][hp] = @ + b]
     /\ frz' = [frz EXCEPT ![c][h] = 0, ![c][hp] = @ + f]
     /\ log' = [log EXCEPT ![c] = Append(@, [tag |-> "Recover", from |-> h, to |-> hp, amt |-> b, prevFrz |-> f])]
  /\ UNCHANGED <<elig, proc, used, nonce, extNonce, fin, auth, settledSet, net, clock,
               sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

\* a7 Debit(tau): dst can be ANY chain in Chains \ {src} (N > 2)
Debit(src, dst, from, to, amt, dl, chosenN) ==
  /\ src \in Chains /\ dst \in Chains \ {src} /\ from \in Holders /\ to \in Holders
  /\ amt \in Amounts /\ amt > 0 /\ amt <= bal[src][from] - frz[src][from]
  /\ LET n == IF G7 THEN nonce[src] ELSE chosenN
         tau == [id |-> <<src, n>>, n |-> n, src |-> src, dst |-> dst,
                 from |-> from, to |-> to, amt |-> amt, dl |-> dl] IN
     /\ nonce' = IF G7 THEN [nonce EXCEPT ![src] = @ + 1] ELSE nonce
     /\ bal' = IF Mode = "lock" /\ src = HomeChain
               THEN [bal EXCEPT ![src][from] = @ - amt, ![src][BridgeAcc(src)] = @ + amt]
               ELSE [bal EXCEPT ![src][from] = @ - amt]
     /\ log' = [log EXCEPT ![src] = Append(@, [tag |-> "Debit", tau |-> tau])]
     /\ sumD' = sumD + amt
  /\ UNCHANGED <<frz, elig, proc, used, extNonce, fin, auth, settledSet, net, clock,
               sumM, sumC, sumRf, sumX, sumR, sumAuth>>

\* a8 Credit(tau): D8 checks tau.to \in elig[dst]
Credit(att) ==
  /\ att \in net /\ att.kind = "Debit"
  /\ G2 => att.finalised
  /\ LET tau == att.payload
         dst == tau.dst IN
     /\ att.src = tau.src
     /\ tau.to \in elig[dst]
     /\ G1 => tau.id \notin DOMAIN proc[dst]
     /\ proc' = [proc EXCEPT ![dst] = @ @@ (tau.id :> "credited")]
     /\ bal' = IF Mode = "lock" /\ dst = HomeChain
               THEN [bal EXCEPT ![dst][BridgeAcc(dst)] = @ - tau.amt, ![dst][tau.to] = @ + tau.amt]
               ELSE [bal EXCEPT ![dst][tau.to] = @ + tau.amt]
     /\ log' = [log EXCEPT ![dst] = Append(@, [tag |-> "Credit", tau |-> tau])]
     /\ sumC' = sumC + tau.amt
  /\ UNCHANGED <<frz, elig, used, nonce, extNonce, fin, auth, settledSet, net, clock,
               sumM, sumD, sumRf, sumX, sumR, sumAuth>>

\* a9 Abort(tau)
Abort(att) ==
  /\ att \in net /\ att.kind = "Debit" /\ att.finalised
  /\ LET tau == att.payload
         dst == tau.dst IN
     /\ att.src = tau.src
     /\ clock > tau.dl
     /\ tau.id \notin DOMAIN proc[dst]
     /\ proc' = [proc EXCEPT ![dst] = @ @@ (tau.id :> "aborted")]
     /\ log' = [log EXCEPT ![dst] = Append(@, [tag |-> "Abort", tau |-> tau])]
  /\ UNCHANGED <<bal, frz, elig, used, nonce, extNonce, fin, auth, settledSet, net, clock,
               sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

\* a10 Refund(tau): no eligibility check on tau.from (D8/D10)
Refund(tau, att) ==
  /\ LET src == tau.src IN
     /\ HasEvent(log[src], [tag |-> "Debit", tau |-> tau])
     /\ ~HasEvent(log[src], [tag |-> "Refund", tau |-> tau])
     /\ IF G3
        THEN att \in net /\ att.kind = "Abort" /\ att.src = tau.dst /\ att.payload = tau /\ att.finalised
        ELSE clock > tau.dl
     /\ bal' = IF Mode = "lock" /\ src = HomeChain
               THEN [bal EXCEPT ![src][BridgeAcc(src)] = @ - tau.amt, ![src][tau.from] = @ + tau.amt]
               ELSE [bal EXCEPT ![src][tau.from] = @ + tau.amt]
     /\ log' = [log EXCEPT ![src] = Append(@, [tag |-> "Refund", tau |-> tau])]
     /\ sumRf' = sumRf + tau.amt
  /\ UNCHANGED <<frz, elig, proc, used, nonce, extNonce, fin, auth, settledSet, net, clock,
               sumM, sumD, sumC, sumX, sumR, sumAuth>>

\* a11 Ext(r)
Ext(ch, hold, amt, kappa) ==
  /\ ch \in Chains /\ hold \in Holders /\ amt \in Amounts /\ amt > 0
  /\ (Mode = "lock" => ch = HomeChain)
  /\ IF kappa = "redeem" THEN amt <= bal[ch][hold] - frz[ch][hold] ELSE amt <= bal[ch][hold]
  /\ LET r == [rid |-> <<ch, extNonce[ch]>>, ch |-> ch, n |-> extNonce[ch],
               hold |-> hold, amt |-> amt, kappa |-> kappa] IN
     /\ extNonce' = [extNonce EXCEPT ![ch] = @ + 1]
     /\ bal' = [bal EXCEPT ![ch][hold] = @ - amt]
     /\ frz' = IF frz[ch][hold] > bal[ch][hold] - amt
               THEN [frz EXCEPT ![ch][hold] = bal[ch][hold] - amt]
               ELSE frz
     /\ log' = [log EXCEPT ![ch] = Append(@, [tag |-> "Ext", r |-> r, prevFrz |-> frz[ch][hold]])]
     /\ sumX' = sumX + amt
  /\ UNCHANGED <<elig, proc, used, nonce, fin, auth, settledSet, net, clock,
               sumM, sumD, sumC, sumRf, sumR, sumAuth>>

\* a12 Settle(r)
Settle(att) ==
  /\ att \in net /\ att.kind = "Ext"
  /\ G4 => att.finalised
  /\ LET r == att.payload IN
     /\ att.src = r.ch
     /\ r \notin settledSet
     /\ settledSet' = settledSet \cup {r}
     /\ sumR' = sumR + r.amt
  /\ UNCHANGED <<bal, frz, elig, proc, used, nonce, extNonce, log, fin, auth, net, clock,
               sumM, sumD, sumC, sumRf, sumX, sumAuth>>

\* a13 Finalise_c
Finalise(c, newFin) ==
  /\ c \in Chains /\ newFin \in Nat
  /\ fin[c] <= newFin /\ newFin <= Len(log[c])
  /\ fin' = [fin EXCEPT ![c] = newFin]
  /\ UNCHANGED <<bal, frz, elig, proc, used, nonce, extNonce, log, auth, settledSet, net, clock,
               sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

\* a14 ReorgStep_c
ReorgStep(c) ==
  /\ c \in Chains /\ Len(log[c]) > fin[c]
  /\ LET ev == log[c][Len(log[c])] IN
     /\ log' = [log EXCEPT ![c] = SubSeq(@, 1, Len(@) - 1)]
     /\ CASE ev.tag = "Mint" ->
             /\ bal' = [bal EXCEPT ![c][ev.h] = @ - ev.amt]
             /\ used' = [used EXCEPT ![c] = @ \ {ev.alpha}]
             /\ sumM' = sumM - ev.amt
             /\ UNCHANGED <<frz, proc, nonce, extNonce, sumD, sumC, sumRf, sumX>>
          [] ev.tag = "Xfer" ->
             /\ bal' = [bal EXCEPT ![c][ev.from] = @ + ev.amt, ![c][ev.to] = @ - ev.amt]
             /\ UNCHANGED <<frz, proc, used, nonce, extNonce, sumM, sumD, sumC, sumRf, sumX>>
          [] ev.tag = "Freeze" ->
             /\ frz' = [frz EXCEPT ![c][ev.h] = @ - ev.amt]
             /\ UNCHANGED <<bal, proc, used, nonce, extNonce, sumM, sumD, sumC, sumRf, sumX>>
          [] ev.tag = "Unfreeze" ->
             /\ frz' = [frz EXCEPT ![c][ev.h] = @ + ev.amt]
             /\ UNCHANGED <<bal, proc, used, nonce, extNonce, sumM, sumD, sumC, sumRf, sumX>>
          [] ev.tag = "Force" ->
             /\ bal' = [bal EXCEPT ![c][ev.from] = @ + ev.amt, ![c][ev.to] = @ - ev.amt]
             /\ frz' = IF ev.from \in Holders THEN [frz EXCEPT ![c][ev.from] = ev.prevFrz] ELSE frz
             /\ UNCHANGED <<proc, used, nonce, extNonce, sumM, sumD, sumC, sumRf, sumX>>
          [] ev.tag = "Recover" ->
             /\ bal' = [bal EXCEPT ![c][ev.from] = ev.amt, ![c][ev.to] = @ - ev.amt]
             /\ frz' = [frz EXCEPT ![c][ev.from] = ev.prevFrz, ![c][ev.to] = @ - ev.prevFrz]
             /\ UNCHANGED <<proc, used, nonce, extNonce, sumM, sumD, sumC, sumRf, sumX>>
          [] ev.tag = "Debit" ->
             /\ bal' = IF Mode = "lock" /\ c = HomeChain
                       THEN [bal EXCEPT ![c][ev.tau.from] = @ + ev.tau.amt, ![c][BridgeAcc(c)] = @ - ev.tau.amt]
                       ELSE [bal EXCEPT ![c][ev.tau.from] = @ + ev.tau.amt]
             /\ nonce' = IF G7 THEN [nonce EXCEPT ![c] = ev.tau.n] ELSE nonce
             /\ sumD' = sumD - ev.tau.amt
             /\ UNCHANGED <<frz, proc, used, extNonce, sumM, sumC, sumRf, sumX>>
          [] ev.tag = "Credit" ->
             /\ bal' = IF Mode = "lock" /\ c = HomeChain
                       THEN [bal EXCEPT ![c][BridgeAcc(c)] = @ + ev.tau.amt, ![c][ev.tau.to] = @ - ev.tau.amt]
                       ELSE [bal EXCEPT ![c][ev.tau.to] = @ - ev.tau.amt]
             /\ proc' = [proc EXCEPT ![c] = [id \in (DOMAIN @ \ {ev.tau.id}) |-> @[id]]]
             /\ sumC' = sumC - ev.tau.amt
             /\ UNCHANGED <<frz, used, nonce, extNonce, sumM, sumD, sumRf, sumX>>
          [] ev.tag = "Abort" ->
             /\ proc' = [proc EXCEPT ![c] = [id \in (DOMAIN @ \ {ev.tau.id}) |-> @[id]]]
             /\ UNCHANGED <<bal, frz, used, nonce, extNonce, sumM, sumD, sumC, sumRf, sumX>>
          [] ev.tag = "Refund" ->
             /\ bal' = IF Mode = "lock" /\ c = HomeChain
                       THEN [bal EXCEPT ![c][BridgeAcc(c)] = @ + ev.tau.amt, ![c][ev.tau.from] = @ - ev.tau.amt]
                       ELSE [bal EXCEPT ![c][ev.tau.from] = @ - ev.tau.amt]
             /\ sumRf' = sumRf - ev.tau.amt
             /\ UNCHANGED <<frz, proc, used, nonce, extNonce, sumM, sumD, sumC, sumX>>
          [] ev.tag = "Ext" ->
             /\ bal' = [bal EXCEPT ![c][ev.r.hold] = @ + ev.r.amt]
             /\ frz' = [frz EXCEPT ![c][ev.r.hold] = ev.prevFrz]
             /\ extNonce' = [extNonce EXCEPT ![c] = ev.r.n]
             /\ sumX' = sumX - ev.r.amt
             /\ UNCHANGED <<proc, used, nonce, sumM, sumD, sumC, sumRf>>
  /\ UNCHANGED <<elig, fin, auth, settledSet, net, clock, sumR, sumAuth>>

\* a15 Attest
AttestFinal(c, i) ==
  /\ c \in Chains /\ i \in 1..fin[c]
  /\ LET ev == log[c][i] IN
     /\ ev.tag \in {"Debit", "Abort", "Ext"}
     /\ LET payload == IF ev.tag = "Ext" THEN ev.r ELSE ev.tau IN
        net' = net \cup {[kind |-> ev.tag, src |-> c, payload |-> payload, finalised |-> TRUE]}
  /\ UNCHANGED <<bal, frz, elig, proc, used, nonce, extNonce, log, fin, auth, settledSet, clock,
               sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

AttestTentative(c, i) ==
  /\ c \in Chains /\ i \in (fin[c] + 1)..Len(log[c])
  /\ LET ev == log[c][i] IN
     /\ ev.tag \in {"Debit", "Abort", "Ext"}
     /\ LET payload == IF ev.tag = "Ext" THEN ev.r ELSE ev.tau IN
        net' = net \cup {[kind |-> ev.tag, src |-> c, payload |-> payload, finalised |-> FALSE]}
  /\ UNCHANGED <<bal, frz, elig, proc, used, nonce, extNonce, log, fin, auth, settledSet, clock,
               sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

\* a16 Tick
Tick(dt) ==
  /\ dt \in Nat /\ dt > 0
  /\ clock' = clock + dt
  /\ UNCHANGED <<bal, frz, elig, proc, used, nonce, extNonce, log, fin, auth, settledSet, net,
               sumM, sumD, sumC, sumRf, sumX, sumR, sumAuth>>

AuthIds == {"a1", "a2"}
MaxClock == 2
MaxLogs == 4

DebitEvents == UNION {{log[c][i].tau : i \in {j \in 1..Len(log[c]) : log[c][j].tag = "Debit"}} : c \in Chains}

Next ==
  \/ \E c \in Chains, h \in Holders, ok \in BOOLEAN : SetEligible(c, h, ok)
  \/ \E alpha \in AuthIds, dst \in IssuanceChains, n \in Amounts :
       /\ sumAuth < 3
       /\ IssueAuth(alpha, dst, n)
  \/ \E alpha \in AuthIds, c \in IssuanceChains, h \in Holders, n \in Amounts :
       /\ Len(log[c]) < MaxLogs
       /\ Mint(alpha, c, h, n)
  \/ \E c \in Chains, h \in Holders, hp \in Holders, a \in Amounts :
       /\ Len(log[c]) < MaxLogs
       /\ Xfer(c, h, hp, a)
  \/ \E c \in Chains, h \in Holders, a \in Amounts :
       /\ Len(log[c]) < MaxLogs
       /\ (Freeze(c, h, a) \/ Unfreeze(c, h, a))
  \/ \E c \in Chains : \E h, hp \in Accounts(c) : \E a \in Amounts :
       /\ Len(log[c]) < MaxLogs
       /\ Force(c, h, hp, a)
  \/ \E c \in Chains, h \in Holders, hp \in Holders :
       /\ Len(log[c]) < MaxLogs
       /\ Recover(c, h, hp)
  \/ \E src \in Chains : \E dst \in Chains \ {src} :
       \E from, to \in Holders, amt \in Amounts, dl \in {clock}, cn \in {0} :
         /\ clock < MaxClock
         /\ Len(log[src]) < MaxLogs
         /\ Debit(src, dst, from, to, amt, dl, cn)
  \/ \E att \in net :
       /\ Credit(att) \/ Abort(att) \/ Settle(att)
  \/ \E tau \in DebitEvents :
       IF G3 THEN \E att \in net : Refund(tau, att)
             ELSE Refund(tau, [kind |-> "None", src |-> "A", payload |-> tau, finalised |-> FALSE])
  \/ \E ch \in Chains, hold \in Holders, amt \in Amounts, kappa \in {"redeem", "cancel"} :
       /\ Len(log[ch]) < MaxLogs
       /\ Ext(ch, hold, amt, kappa)
  \/ \E c \in Chains : \E nf \in (fin[c] + 1)..Len(log[c]) : Finalise(c, nf)
  \/ \E c \in Chains : ReorgStep(c)
  \/ \E c \in Chains :
       \/ \E i \in 1..fin[c] : AttestFinal(c, i)
       \/ \E i \in (fin[c] + 1)..Len(log[c]) : AttestTentative(c, i)
  \/ (clock < MaxClock /\ Tick(1))

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Liveness (Lv1d), Proposition 2 (H1) Witnesses, and Non-Vacuity *)

Fairness ==
  /\ WF_vars(clock < MaxClock /\ Tick(1))
  /\ \A c \in Chains : SF_vars(\E nf \in (fin[c] + 1)..Len(log[c]) : Finalise(c, nf))
  /\ \A c \in Chains : SF_vars(\E i \in 1..fin[c] : AttestFinal(c, i))
  /\ SF_vars(\E att \in net : Credit(att) \/ Abort(att))
  /\ SF_vars(\E tau \in DebitEvents, att \in net : Refund(tau, att))

FairSpec == Spec /\ Fairness

PossibleTaus ==
  { tau \in UNION {
      { [id |-> <<src, n>>, n |-> n, src |-> src, dst |-> dst,
         from |-> from, to |-> to, amt |-> amt, dl |-> dl] :
        n \in {0}, dst \in Chains, from, to \in Holders, amt \in Amounts, dl \in 0..(MaxClock - 1) } :
      src \in Chains } :
    tau.src # tau.dst }

Lv1dConstraint ==
  /\ sumAuth <= 1
  /\ sumX = 0
  /\ clock <= MaxClock
  /\ \A c \in Chains :
       /\ nonce[c] <= 1
       /\ \A i \in 1..Len(log[c]) :
            log[c][i].tag \in {"Mint", "Debit", "Credit", "Abort", "Refund"}

\* Lv1d_Multi: every finalized Debit eventually reaches Credit on tau.dst or Refund on tau.src
\* (holds even when D8 eligibility blocks Credit, via Abort + Refund after deadline).
Lv1d_Multi ==
  \A tau \in PossibleTaus :
    HasEvent(FinalPrefix(tau.src), [tag |-> "Debit", tau |-> tau])
    ~> (HasEvent(FinalPrefix(tau.dst), [tag |-> "Credit", tau |-> tau]) \/
        HasEvent(FinalPrefix(tau.src), [tag |-> "Refund", tau |-> tau]))

\* Non-vacuity reachability witnesses (check negated as invariants in TLC to confirm reachability):
Witness_3ChainHop ==
  ~(\E c \in Chains \ {HomeChain} :
      c # "B" /\ \E h \in Holders : bal[c][h] > 0)

Witness_D8_IneligibleAbortRefund ==
  ~(\E src \in Chains : \E i \in 1..Len(log[src]) :
      log[src][i].tag = "Refund" /\ log[src][i].tau.to \notin elig[log[src][i].tau.dst])

Witness_D9_NonUnitPartialFreeze ==
  ~(\E c \in Chains, h \in Holders : frz[c][h] > 0 /\ frz[c][h] < bal[c][h])

Witness_MultiNativeIssuance ==
  ~(\E c1, c2 \in IssuanceChains :
      c1 # c2 /\ used[c1] # {} /\ used[c2] # {})

\* Proposition 2 / H1 witness invariants (check under Baseline B / NOT_G4 / NOT_G6 in TLC:
\* a reachable state satisfies J_Multi while violating claim conservation Out <= Ent).
NoH1Witness_J_Holds_I1_Fails ==
  ~(J_Multi /\ ~(Out <= Ent))

NoH1Witness_Bridged_J_Holds_I1_Fails ==
  ~(J_Multi /\ sumC > 0 /\ ~(Out <= Ent))

=============================================================================
