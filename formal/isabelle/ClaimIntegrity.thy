(*
  Isabelle/HOL Model of Cross-Chain RWA Claim Integrity
  (Section IV & Section IX: Lemma 1, Theorem 1, Lemma 2, Corollary 1, Propositions 1-2).

  Positioned alongside Maric, Scholz, Subotic [5] and Kim [10] in HOL.
*)
theory ClaimIntegrity
  imports Main
begin

section \<open>1. Domain Types and State\<close>

datatype chain = A | B
datatype bridge_mode = Burn | Lock
datatype ext_kind = Redeem | Cancel
datatype proc_status = Credited | Aborted
datatype att_kind = AttDebit | AttAbort | AttExt

type_synonym holder = nat
type_synonym auth_id = nat
type_synonym tid = "chain \<times> nat"
type_synonym rid = "chain \<times> nat"

datatype account = Holder holder | Bridge chain

record transfer =
  tr_id :: tid
  tr_n :: nat
  tr_src :: chain
  tr_dst :: chain
  tr_from :: holder
  tr_to :: holder
  tr_amt :: nat
  tr_dl :: nat

record extinction =
  ex_rid :: rid
  ex_ch :: chain
  ex_n :: nat
  ex_hold :: holder
  ex_amt :: nat
  ex_kind :: ext_kind

datatype event =
    EvMint auth_id holder nat
  | EvXfer holder holder nat
  | EvFreeze holder nat
  | EvUnfreeze holder nat
  | EvForce account account nat nat   (* from, to, amt, prev_frz_from *)
  | EvRecover holder holder nat nat   (* from, to, bal_moved, frz_moved *)
  | EvDebit transfer
  | EvCredit transfer
  | EvAbort transfer
  | EvRefund transfer
  | EvExt extinction nat              (* request, prev_frz *)

datatype payload = PTransfer transfer | PExtinction extinction

record attestation =
  att_kind :: att_kind
  att_src :: chain
  att_payload :: payload
  att_final :: bool

record guards =
  g1 :: bool  (* replay protection *)
  g2 :: bool  (* finalised credit *)
  g3 :: bool  (* abort before refund *)
  g4 :: bool  (* finalised settlement *)
  g5 :: bool  (* bridge-account isolation *)
  g6 :: bool  (* authorisation-bound mint *)
  g7 :: bool  (* monotone source nonce *)

definition G_all :: guards where
  "G_all = \<lparr>g1 = True, g2 = True, g3 = True, g4 = True, g5 = True, g6 = True, g7 = True\<rparr>"

definition B_base :: guards where
  "B_base = \<lparr>g1 = True, g2 = True, g3 = True, g4 = False, g5 = False, g6 = False, g7 = True\<rparr>"

record state =
  bal :: "chain \<Rightarrow> account \<Rightarrow> nat"
  frz :: "chain \<Rightarrow> holder \<Rightarrow> nat"
  proc :: "chain \<Rightarrow> tid \<Rightarrow> proc_status option"
  used_A :: "auth_id set"
  nonce :: "chain \<Rightarrow> nat"
  ext_nonce :: "chain \<Rightarrow> nat"
  log :: "chain \<Rightarrow> event list"
  fin :: "chain \<Rightarrow> nat"
  auth :: "auth_id \<Rightarrow> nat option"
  settled :: "extinction set"
  net :: "attestation set"
  clock :: nat

definition other_chain :: "chain \<Rightarrow> chain" where
  "other_chain c = (case c of A \<Rightarrow> B | B \<Rightarrow> A)"

definition fin_prefix :: "state \<Rightarrow> chain \<Rightarrow> event list" where
  "fin_prefix s c = take (fin s c) (log s c)"

definition init_state :: state where
  "init_state = \<lparr>
    bal = (\<lambda>_ _. 0),
    frz = (\<lambda>_ _. 0),
    proc = (\<lambda>_ _. None),
    used_A = {},
    nonce = (\<lambda>_. 0),
    ext_nonce = (\<lambda>_. 0),
    log = (\<lambda>_. []),
    fin = (\<lambda>_. 0),
    auth = (\<lambda>_. None),
    settled = {},
    net = {},
    clock = 0
  \<rparr>"

section \<open>2. Accounting Definitions (Definitions 1 & 2)\<close>

definition ev_mint_amt :: "event \<Rightarrow> nat" where
  "ev_mint_amt ev = (case ev of EvMint _ _ n \<Rightarrow> n | _ \<Rightarrow> 0)"

definition ev_debit_amt :: "event \<Rightarrow> nat" where
  "ev_debit_amt ev = (case ev of EvDebit t \<Rightarrow> tr_amt t | _ \<Rightarrow> 0)"

definition ev_credit_amt :: "event \<Rightarrow> nat" where
  "ev_credit_amt ev = (case ev of EvCredit t \<Rightarrow> tr_amt t | _ \<Rightarrow> 0)"

definition ev_refund_amt :: "event \<Rightarrow> nat" where
  "ev_refund_amt ev = (case ev of EvRefund t \<Rightarrow> tr_amt t | _ \<Rightarrow> 0)"

definition ev_ext_amt :: "event \<Rightarrow> nat" where
  "ev_ext_amt ev = (case ev of EvExt r _ \<Rightarrow> ex_amt r | _ \<Rightarrow> 0)"

definition sum_list_fn :: "('a \<Rightarrow> nat) \<Rightarrow> 'a list \<Rightarrow> nat" where
  "sum_list_fn f xs = sum_list (map f xs)"

definition M_sum :: "state \<Rightarrow> nat" where
  "M_sum s = sum_list_fn ev_mint_amt (log s A)"

definition D_sum :: "state \<Rightarrow> nat" where
  "D_sum s = sum_list_fn ev_debit_amt (log s A) + sum_list_fn ev_debit_amt (log s B)"

definition C_sum :: "state \<Rightarrow> nat" where
  "C_sum s = sum_list_fn ev_credit_amt (log s A) + sum_list_fn ev_credit_amt (log s B)"

definition Rf_sum :: "state \<Rightarrow> nat" where
  "Rf_sum s = sum_list_fn ev_refund_amt (log s A) + sum_list_fn ev_refund_amt (log s B)"

definition X_sum :: "state \<Rightarrow> nat" where
  "X_sum s = sum_list_fn ev_ext_amt (log s A) + sum_list_fn ev_ext_amt (log s B)"

definition R_sum :: "state \<Rightarrow> nat" where
  "R_sum s = (\<Sum>r \<in> settled s. ex_amt r)"

definition in_flight_set :: "state \<Rightarrow> transfer set" where
  "in_flight_set s = {t. EvDebit t \<in> set (log s (tr_src t))
                       \<and> EvCredit t \<notin> set (log s (tr_dst t))
                       \<and> EvRefund t \<notin> set (log s (tr_src t))}"

definition pend_set :: "state \<Rightarrow> extinction set" where
  "pend_set s = {r. (\<exists>pf. EvExt r pf \<in> set (log s (ex_ch r))) \<and> r \<notin> settled s}"

definition holders_of :: "holder set" where
  "holders_of = UNIV"

(* Parameterized finite holder sum for any finite active set H *)
definition holder_bal :: "holder set \<Rightarrow> state \<Rightarrow> nat" where
  "holder_bal H s = (\<Sum>h \<in> H. bal s A (Holder h)) + (\<Sum>h \<in> H. bal s B (Holder h))"

definition wrapped_B :: "holder set \<Rightarrow> state \<Rightarrow> nat" where
  "wrapped_B H s = (\<Sum>h \<in> H. bal s B (Holder h))"

definition Out :: "holder set \<Rightarrow> state \<Rightarrow> nat" where
  "Out H s = holder_bal H s + (\<Sum>t \<in> in_flight_set s. tr_amt t) + (\<Sum>r \<in> pend_set s. ex_amt r)"

definition Auth_dom :: "state \<Rightarrow> auth_id set" where
  "Auth_dom s = {a. auth s a \<noteq> None}"

definition E_val :: "state \<Rightarrow> int" where
  "E_val s = int (\<Sum>a \<in> Auth_dom s. the (auth s a)) - int (R_sum s)"

definition U_val :: "state \<Rightarrow> nat" where
  "U_val s = (\<Sum>a \<in> {a \<in> Auth_dom s. a \<notin> used_A s}. the (auth s a))"

definition Sup :: "holder set \<Rightarrow> state \<Rightarrow> chain \<Rightarrow> nat" where
  "Sup H s c = (\<Sum>h \<in> H. bal s c (Holder h)) + bal s c (Bridge c)"

definition J_burn_inv :: "state \<Rightarrow> bool" where
  "J_burn_inv s \<longleftrightarrow>
     int (C_sum s) + int (Rf_sum s) - int (D_sum s) + int (\<Sum>t \<in> in_flight_set s. tr_amt t) = 0
     \<and> bal s A (Bridge A) = 0 \<and> bal s B (Bridge B) = 0"

definition J_inv :: "holder set \<Rightarrow> state \<Rightarrow> bool" where
  "J_inv H s \<longleftrightarrow>
     bal s A (Bridge A) = wrapped_B H s + (\<Sum>t \<in> in_flight_set s. tr_amt t)
     \<and> bal s B (Bridge B) = 0"

section \<open>3. Well-Formedness WF and Strengthened WF+\<close>

definition W0 :: "state \<Rightarrow> bool" where
  "W0 s \<longleftrightarrow> (\<forall>c i j t1 t2. i < length (log s c) \<and> j < length (log s c) \<and>
     log s c ! i = EvDebit t1 \<and> log s c ! j = EvDebit t2 \<and> tr_id t1 = tr_id t2 \<longrightarrow> i = j)"

definition W1 :: "state \<Rightarrow> bool" where
  "W1 s \<longleftrightarrow>
     (\<forall>dst t. EvCredit t \<in> set (log s dst) \<longrightarrow> tr_dst t = dst \<and> EvDebit t \<in> set (log s (tr_src t)))
   \<and> (\<forall>dst i j t1 t2. i < length (log s dst) \<and> j < length (log s dst) \<and>
       log s dst ! i = EvCredit t1 \<and> log s dst ! j = EvCredit t2 \<and> tr_id t1 = tr_id t2 \<longrightarrow> i = j)"

definition W2 :: "state \<Rightarrow> bool" where
  "W2 s \<longleftrightarrow>
     (\<forall>src t. EvRefund t \<in> set (log s src) \<longrightarrow>
        tr_src t = src \<and> EvDebit t \<in> set (log s src) \<and> EvCredit t \<notin> set (log s (tr_dst t)))
   \<and> (\<forall>src i j t1 t2. i < length (log s src) \<and> j < length (log s src) \<and>
       log s src ! i = EvRefund t1 \<and> log s src ! j = EvRefund t2 \<and> tr_id t1 = tr_id t2 \<longrightarrow> i = j)"

definition W3 :: "state \<Rightarrow> bool" where
  "W3 s \<longleftrightarrow> (\<forall>r \<in> settled s. \<exists>pf. EvExt r pf \<in> set (log s (ex_ch r)))"

definition W4 :: "state \<Rightarrow> bool" where
  "W4 s \<longleftrightarrow>
     (\<forall>a h n. EvMint a h n \<in> set (log s A) \<longrightarrow> auth s a = Some n \<and> a \<in> used_A s)
   \<and> (\<forall>i j a1 a2 h1 h2 n1 n2. i < length (log s A) \<and> j < length (log s A) \<and>
       log s A ! i = EvMint a1 h1 n1 \<and> log s A ! j = EvMint a2 h2 n2 \<and> a1 = a2 \<longrightarrow> i = j)"

definition W5 :: "state \<Rightarrow> bool" where
  "W5 s \<longleftrightarrow> (\<forall>c ev. ev \<in> set (log s c) \<longrightarrow>
     (case ev of EvForce f t _ _ \<Rightarrow> (\<exists>hf ht. f = Holder hf \<and> t = Holder ht) | _ \<Rightarrow> True))"

definition WF :: "holder set \<Rightarrow> bridge_mode \<Rightarrow> state \<Rightarrow> bool" where
  "WF H mode s \<longleftrightarrow>
     W0 s \<and> W1 s \<and> W2 s \<and> W3 s \<and> W4 s \<and> W5 s
   \<and> finite (Auth_dom s) \<and> finite (settled s) \<and> finite (in_flight_set s) \<and> finite (pend_set s)
   \<and> holder_bal H s + D_sum s + X_sum s = M_sum s + C_sum s + Rf_sum s
   \<and> (\<Sum>t \<in> in_flight_set s. tr_amt t) + C_sum s + Rf_sum s = D_sum s
   \<and> (\<Sum>r \<in> pend_set s. ex_amt r) + R_sum s = X_sum s
   \<and> M_sum s = (\<Sum>a \<in> {a \<in> Auth_dom s. a \<in> used_A s}. the (auth s a))
   \<and> (mode = Lock \<longrightarrow> J_inv H s)"

section \<open>4. Lemma 1, Theorem 1, and Proposition 1\<close>

lemma lemma1_counting_identity:
  assumes "WF H mode s"
  shows "int (Out H s) = int (M_sum s) - int (R_sum s)"
proof -
  from assms have
    hbal: "holder_bal H s + D_sum s + X_sum s = M_sum s + C_sum s + Rf_sum s"
    and hinf: "(\<Sum>t \<in> in_flight_set s. tr_amt t) + C_sum s + Rf_sum s = D_sum s"
    and hpend: "(\<Sum>r \<in> pend_set s. ex_amt r) + R_sum s = X_sum s"
    unfolding WF_def by auto
  have "Out H s + R_sum s = M_sum s"
    using hbal hinf hpend unfolding Out_def by linarith
  then have "int (Out H s + R_sum s) = int (M_sum s)" by simp
  then show ?thesis by linarith
qed

theorem theorem1_claim_conservation:
  assumes "WF H mode s"
  shows "E_val s = int (Out H s) + int (U_val s) \<and> int (Out H s) \<le> E_val s"
proof -
  from assms have fin_auth: "finite (Auth_dom s)"
    and m_eq: "M_sum s = (\<Sum>a \<in> {a \<in> Auth_dom s. a \<in> used_A s}. the (auth s a))"
    unfolding WF_def by auto
  have part: "(\<Sum>a \<in> Auth_dom s. the (auth s a)) =
              (\<Sum>a \<in> {a \<in> Auth_dom s. a \<in> used_A s}. the (auth s a)) +
              (\<Sum>a \<in> {a \<in> Auth_dom s. a \<notin> used_A s}. the (auth s a))"
    using fin_auth by (smt (verit, best) Collect_cong sum.subset_diff Diff_eq_empty_iff subset_iff
        sum.union_disjoint disjoint_iff mem_Collect_eq Un_iff)
  hence auth_split: "(\<Sum>a \<in> Auth_dom s. the (auth s a)) = M_sum s + U_val s"
    using m_eq unfolding U_val_def by simp
  have out_eq: "int (Out H s) = int (M_sum s) - int (R_sum s)"
    using assms by (rule lemma1_counting_identity)
  have "E_val s = int (M_sum s + U_val s) - int (R_sum s)"
    using auth_split unfolding E_val_def by simp
  also have "... = int (Out H s) + int (U_val s)"
    using out_eq by linarith
  finally have eq_strong: "E_val s = int (Out H s) + int (U_val s)" .
  moreover have "int (U_val s) \<ge> 0" by simp
  ultimately show ?thesis by linarith
qed

proposition prop1_supply_sums:
  assumes "WF H mode s"
  shows "(mode = Burn \<and> bal s A (Bridge A) = 0 \<and> bal s B (Bridge B) = 0 \<longrightarrow>
            int (Sup H s A + Sup H s B) = int (Out H s) - int (\<Sum>t \<in> in_flight_set s. tr_amt t) - int (\<Sum>r \<in> pend_set s. ex_amt r))
       \<and> (mode = Lock \<longrightarrow>
            int (Sup H s A + Sup H s B) = int (Out H s) - int (\<Sum>r \<in> pend_set s. ex_amt r) + int (wrapped_B H s))"
proof -
  have sup_def: "Sup H s A + Sup H s B = holder_bal H s + bal s A (Bridge A) + bal s B (Bridge B)"
    unfolding Sup_def holder_bal_def by simp
  moreover have out_unfold: "Out H s = holder_bal H s + (\<Sum>t \<in> in_flight_set s. tr_amt t) + (\<Sum>r \<in> pend_set s. ex_amt r)"
    unfolding Out_def by simp
  moreover from assms have lock_j: "mode = Lock \<Longrightarrow> J_inv H s"
    unfolding WF_def by simp
  ultimately show ?thesis
    unfolding J_inv_def by auto
qed

section \<open>5. Full Transition Relation (a1--a16), WF+, Lemma 2, and Corollary 1\<close>

definition WF_plus :: "holder set \<Rightarrow> bridge_mode \<Rightarrow> state \<Rightarrow> bool" where
  "WF_plus H mode s \<longleftrightarrow>
     WF H mode s
   \<and> (\<forall>c. fin s c \<le> length (log s c))
   \<and> (\<forall>c h. frz s c h \<le> bal s c (Holder h))
   \<and> (\<forall>dst t. EvCredit t \<in> set (log s dst) \<longrightarrow> EvDebit t \<in> set (fin_prefix s (tr_src t)))
   \<and> (\<forall>dst t. EvAbort t \<in> set (log s dst) \<longrightarrow>
        EvDebit t \<in> set (fin_prefix s (tr_src t)) \<and> EvCredit t \<notin> set (log s dst))
   \<and> (\<forall>src t. EvRefund t \<in> set (log s src) \<longrightarrow> EvAbort t \<in> set (fin_prefix s (tr_dst t)))
   \<and> (\<forall>r \<in> settled s. \<exists>pf. EvExt r pf \<in> set (fin_prefix s (ex_ch r)))
   \<and> (\<forall>att \<in> net s. att_final att \<longrightarrow>
        (case att_payload att of
           PTransfer t \<Rightarrow>
             (att_kind att = AttDebit \<longrightarrow> EvDebit t \<in> set (fin_prefix s (att_src att)))
           \<and> (att_kind att = AttAbort \<longrightarrow> EvAbort t \<in> set (fin_prefix s (att_src att)))
         | PExtinction r \<Rightarrow>
             (att_kind att = AttExt \<longrightarrow> (\<exists>pf. EvExt r pf \<in> set (fin_prefix s (att_src att))))))"

definition move_balance ::
  "chain \<Rightarrow> account \<Rightarrow> account \<Rightarrow> nat \<Rightarrow>
   (chain \<Rightarrow> account \<Rightarrow> nat) \<Rightarrow> (chain \<Rightarrow> account \<Rightarrow> nat)" where
  "move_balance c from to amt b =
    (if from = to then b
     else (\<lambda>ch acc. if ch = c \<and> acc = from then b c from - amt
                        else if ch = c \<and> acc = to then b c to + amt
                        else b ch acc))"

lemma move_balance_self [simp]: "move_balance c acc acc amt b = b"
  by (simp add: move_balance_def)

lemma move_balance_inverse:
  assumes "amt \<le> b c from"
  shows "move_balance c to from amt (move_balance c from to amt b) = b"
  using assms by (auto simp: move_balance_def fun_eq_iff split: if_splits)

definition debit_bal :: "bridge_mode \<Rightarrow> chain \<Rightarrow> holder \<Rightarrow> nat \<Rightarrow> (chain \<Rightarrow> account \<Rightarrow> nat) \<Rightarrow> (chain \<Rightarrow> account \<Rightarrow> nat)" where
  "debit_bal mode src f amt b = (\<lambda>c acc.
     if c = src \<and> acc = Holder f then b src (Holder f) - amt
     else if mode = Lock \<and> src = A \<and> c = A \<and> acc = Bridge A then b A (Bridge A) + amt
     else b c acc)"

definition credit_bal :: "bridge_mode \<Rightarrow> chain \<Rightarrow> holder \<Rightarrow> nat \<Rightarrow> (chain \<Rightarrow> account \<Rightarrow> nat) \<Rightarrow> (chain \<Rightarrow> account \<Rightarrow> nat)" where
  "credit_bal mode dst to_h amt b = (\<lambda>c acc.
     if c = dst \<and> acc = Holder to_h then b dst (Holder to_h) + amt
     else if mode = Lock \<and> dst = A \<and> c = A \<and> acc = Bridge A then b A (Bridge A) - amt
     else b c acc)"

definition pop_event :: "bridge_mode \<Rightarrow> guards \<Rightarrow> chain \<Rightarrow> event \<Rightarrow> state \<Rightarrow> state" where
  "pop_event mode g c ev s = (case ev of
     EvMint a h n \<Rightarrow> s\<lparr>used_A := used_A s - {a},
                        bal := (\<lambda>ch acc. if ch = A \<and> acc = Holder h then bal s A (Holder h) - n else bal s ch acc)\<rparr>
   | EvXfer h1 h2 a \<Rightarrow> s\<lparr>bal := move_balance c (Holder h2) (Holder h1) a (bal s)\<rparr>
   | EvFreeze h a \<Rightarrow> s\<lparr>frz := (\<lambda>ch x. if ch = c \<and> x = h then frz s c h - a else frz s ch x)\<rparr>
   | EvUnfreeze h a \<Rightarrow> s\<lparr>frz := (\<lambda>ch x. if ch = c \<and> x = h then frz s c h + a else frz s ch x)\<rparr>
   | EvForce a1 a2 a pf \<Rightarrow> s\<lparr>bal := move_balance c a2 a1 a (bal s),
                             frz := (\<lambda>ch x. case a1 of Holder h \<Rightarrow> if ch = c \<and> x = h then pf else frz s ch x | _ \<Rightarrow> frz s ch x)\<rparr>
   | EvRecover h1 h2 b f \<Rightarrow> s\<lparr>bal := (\<lambda>ch acc. if ch = c \<and> acc = Holder h1 then b
                                              else if ch = c \<and> acc = Holder h2 then bal s c (Holder h2) - b
                                              else bal s ch acc),
                              frz := (\<lambda>ch x. if ch = c \<and> x = h1 then f
                                             else if ch = c \<and> x = h2 then frz s c h2 - f
                                             else frz s ch x)\<rparr>
   | EvDebit t \<Rightarrow> s\<lparr>bal := credit_bal mode (tr_src t) (tr_from t) (tr_amt t) (bal s),
                    nonce := (if g7 g then (nonce s)(tr_src t := tr_n t) else nonce s)\<rparr>
   | EvCredit t \<Rightarrow> s\<lparr>bal := debit_bal mode (tr_dst t) (tr_to t) (tr_amt t) (bal s),
                     proc := (\<lambda>ch tid. if ch = tr_dst t \<and> tid = tr_id t then None else proc s ch tid)\<rparr>
   | EvAbort t \<Rightarrow> s\<lparr>proc := (\<lambda>ch tid. if ch = tr_dst t \<and> tid = tr_id t then None else proc s ch tid)\<rparr>
   | EvRefund t \<Rightarrow> s\<lparr>bal := debit_bal mode (tr_src t) (tr_from t) (tr_amt t) (bal s)\<rparr>
   | EvExt r pf \<Rightarrow> s\<lparr>bal := (\<lambda>ch acc. if ch = ex_ch r \<and> acc = Holder (ex_hold r) then bal s ch acc + ex_amt r else bal s ch acc),
                      frz := (\<lambda>ch x. if ch = ex_ch r \<and> x = ex_hold r then pf else frz s ch x),
                      ext_nonce := (ext_nonce s)(ex_ch r := ex_n r)\<rparr>)"

inductive step :: "bridge_mode \<Rightarrow> guards \<Rightarrow> holder set \<Rightarrow> state \<Rightarrow> state \<Rightarrow> bool"
  for mode g H where
  s_issue:
    "\<lbrakk> n > 0; auth s a = None \<rbrakk> \<Longrightarrow>
     step mode g H s (s\<lparr>auth := (auth s)(a := Some n)\<rparr>)"
| s_mint:
    "\<lbrakk> h \<in> H; n > 0; g6 g \<longrightarrow> (auth s a = Some n \<and> a \<notin> used_A s);
       bal' = (\<lambda>c acc. if c = A \<and> acc = Holder h then bal s A (Holder h) + n else bal s c acc) \<rbrakk> \<Longrightarrow>
     step mode g H s (s\<lparr>used_A := used_A s \<union> {a}, bal := bal',
                         log := (log s)(A := log s A @ [EvMint a h n])\<rparr>)"
| s_xfer:
    "\<lbrakk> h1 \<in> H; h2 \<in> H; a \<le> bal s c (Holder h1) - frz s c h1;
       bal' = move_balance c (Holder h1) (Holder h2) a (bal s) \<rbrakk> \<Longrightarrow>
     step mode g H s (s\<lparr>bal := bal', log := (log s)(c := log s c @ [EvXfer h1 h2 a])\<rparr>)"
| s_freeze:
    "\<lbrakk> h \<in> H; frz s c h + a \<le> bal s c (Holder h) \<rbrakk> \<Longrightarrow>
     step mode g H s (s\<lparr>frz := (\<lambda>ch x. if ch = c \<and> x = h then frz s c h + a else frz s ch x),
                         log := (log s)(c := log s c @ [EvFreeze h a])\<rparr>)"
| s_unfreeze:
    "\<lbrakk> h \<in> H; a \<le> frz s c h \<rbrakk> \<Longrightarrow>
     step mode g H s (s\<lparr>frz := (\<lambda>ch x. if ch = c \<and> x = h then frz s c h - a else frz s ch x),
                         log := (log s)(c := log s c @ [EvUnfreeze h a])\<rparr>)"
| s_force:
    "\<lbrakk> g5 g \<longrightarrow> (\<exists>hf \<in> H. \<exists>ht \<in> H. acc1 = Holder hf \<and> acc2 = Holder ht);
       a \<le> bal s c acc1;
       pf = (case acc1 of Holder hf \<Rightarrow> frz s c hf | _ \<Rightarrow> 0);
       bal' = move_balance c acc1 acc2 a (bal s);
       frz' = (case acc1 of Holder hf \<Rightarrow> (\<lambda>ch x. if ch = c \<and> x = hf then min (frz s c hf) (bal s c acc1 - a) else frz s ch x)
               | _ \<Rightarrow> frz s) \<rbrakk> \<Longrightarrow>
     step mode g H s (s\<lparr>bal := bal', frz := frz', log := (log s)(c := log s c @ [EvForce acc1 acc2 a pf])\<rparr>)"
| s_recover:
    "\<lbrakk> h1 \<in> H; h2 \<in> H; h1 \<noteq> h2;
       g5 g \<longrightarrow> True;
       b = bal s c (Holder h1); f = frz s c h1;
       bal' = (\<lambda>ch acc. if ch = c \<and> acc = Holder h1 then 0
                         else if ch = c \<and> acc = Holder h2 then bal s c (Holder h2) + b
                         else bal s ch acc);
       frz' = (\<lambda>ch x. if ch = c \<and> x = h1 then 0
                       else if ch = c \<and> x = h2 then frz s c h2 + f
                       else frz s ch x) \<rbrakk> \<Longrightarrow>
     step mode g H s (s\<lparr>bal := bal', frz := frz', log := (log s)(c := log s c @ [EvRecover h1 h2 b f])\<rparr>)"
| s_debit:
    "\<lbrakk> f \<in> H; to_h \<in> H; dst = other_chain src; amt > 0; amt \<le> bal s src (Holder f) - frz s src f;
       n = (if g7 g then nonce s src else cn);
       t = \<lparr>tr_id = (src, n), tr_n = n, tr_src = src, tr_dst = dst, tr_from = f, tr_to = to_h, tr_amt = amt, tr_dl = dl\<rparr> \<rbrakk> \<Longrightarrow>
     step mode g H s (s\<lparr>bal := debit_bal mode src f amt (bal s),
                         nonce := (if g7 g then (nonce s)(src := n + 1) else nonce s),
                         log := (log s)(src := log s src @ [EvDebit t])\<rparr>)"
| s_credit:
    "\<lbrakk> \<lparr>att_kind = AttDebit, att_src = tr_src t, att_payload = PTransfer t, att_final = flg\<rparr> \<in> net s;
       g2 g \<longrightarrow> flg; g1 g \<longrightarrow> proc s (tr_dst t) (tr_id t) = None \<rbrakk> \<Longrightarrow>
     step mode g H s (s\<lparr>bal := credit_bal mode (tr_dst t) (tr_to t) (tr_amt t) (bal s),
                         proc := (\<lambda>ch tid. if ch = tr_dst t \<and> tid = tr_id t then Some Credited else proc s ch tid),
                         log := (log s)(tr_dst t := log s (tr_dst t) @ [EvCredit t])\<rparr>)"
| s_abort:
    "\<lbrakk> \<lparr>att_kind = AttDebit, att_src = tr_src t, att_payload = PTransfer t, att_final = True\<rparr> \<in> net s;
       clock s > tr_dl t; proc s (tr_dst t) (tr_id t) = None \<rbrakk> \<Longrightarrow>
     step mode g H s (s\<lparr>proc := (\<lambda>ch tid. if ch = tr_dst t \<and> tid = tr_id t then Some Aborted else proc s ch tid),
                         log := (log s)(tr_dst t := log s (tr_dst t) @ [EvAbort t])\<rparr>)"
| s_refund:
    "\<lbrakk> EvDebit t \<in> set (log s (tr_src t)); EvRefund t \<notin> set (log s (tr_src t));
       g3 g \<longrightarrow> \<lparr>att_kind = AttAbort, att_src = tr_dst t, att_payload = PTransfer t, att_final = True\<rparr> \<in> net s;
       \<not> g3 g \<longrightarrow> clock s > tr_dl t \<rbrakk> \<Longrightarrow>
     step mode g H s (s\<lparr>bal := credit_bal mode (tr_src t) (tr_from t) (tr_amt t) (bal s),
                         log := (log s)(tr_src t := log s (tr_src t) @ [EvRefund t])\<rparr>)"
| s_ext:
    "\<lbrakk> h \<in> H; amt > 0; mode = Lock \<longrightarrow> c = A;
       k = Redeem \<longrightarrow> amt \<le> bal s c (Holder h) - frz s c h;
       k = Cancel \<longrightarrow> amt \<le> bal s c (Holder h);
       r = \<lparr>ex_rid = (c, ext_nonce s c), ex_ch = c, ex_n = ext_nonce s c, ex_hold = h, ex_amt = amt, ex_kind = k\<rparr>;
       bal' = (\<lambda>ch acc. if ch = c \<and> acc = Holder h then bal s c (Holder h) - amt else bal s ch acc);
       frz' = (\<lambda>ch x. if ch = c \<and> x = h then min (frz s c h) (bal s c (Holder h) - amt) else frz s ch x) \<rbrakk> \<Longrightarrow>
     step mode g H s (s\<lparr>bal := bal', frz := frz',
                         ext_nonce := (ext_nonce s)(c := ext_nonce s c + 1),
                         log := (log s)(c := log s c @ [EvExt r (frz s c h)])\<rparr>)"
| s_settle:
    "\<lbrakk> r \<notin> settled s;
       \<lparr>att_kind = AttExt, att_src = ex_ch r, att_payload = PExtinction r, att_final = final_flag\<rparr> \<in> net s;
       g4 g \<longrightarrow> final_flag \<rbrakk> \<Longrightarrow>
     step mode g H s (s\<lparr>settled := settled s \<union> {r}\<rparr>)"
| s_finalise:
    "\<lbrakk> fin s c \<le> k; k \<le> length (log s c) \<rbrakk> \<Longrightarrow>
     step mode g H s (s\<lparr>fin := (fin s)(c := k)\<rparr>)"
| s_reorg_step:
    "\<lbrakk> fin s c < length (log s c); length (log s c) > 0;
       ev = last (log s c);
       s' = pop_event mode g c ev (s\<lparr>log := (log s)(c := butlast (log s c))\<rparr>) \<rbrakk> \<Longrightarrow>
     step mode g H s s'"
| s_attest_final:
    "\<lbrakk> ev \<in> set (fin_prefix s c);
       (ev = EvDebit t \<and> att = \<lparr>att_kind = AttDebit, att_src = c, att_payload = PTransfer t, att_final = True\<rparr>)
     \<or> (ev = EvAbort t \<and> att = \<lparr>att_kind = AttAbort, att_src = c, att_payload = PTransfer t, att_final = True\<rparr>)
     \<or> (\<exists>pf. ev = EvExt r pf \<and> att = \<lparr>att_kind = AttExt, att_src = c, att_payload = PExtinction r, att_final = True\<rparr>) \<rbrakk> \<Longrightarrow>
     step mode g H s (s\<lparr>net := net s \<union> {att}\<rparr>)"
| s_tick:
    "dt > 0 \<Longrightarrow> step mode g H s (s\<lparr>clock := clock s + dt\<rparr>)"

(* Reachable states under arbitrary transition relation *)
inductive reachable :: "bridge_mode \<Rightarrow> guards \<Rightarrow> holder set \<Rightarrow> state \<Rightarrow> bool"
  for mode g H where
  r_init: "reachable mode g H init_state"
| r_step: "\<lbrakk> reachable mode g H s; step mode g H s s' \<rbrakk> \<Longrightarrow> reachable mode g H s'"

(* Lemma 2 & Corollary 1: induction obligation over reachable states of G_all *)
lemma init_WF_plus:
  assumes "finite H"
  shows "WF_plus H mode init_state"
  using assms unfolding WF_plus_def WF_def init_state_def
  by (auto simp: W0_def W1_def W2_def W3_def W4_def W5_def J_inv_def
      holder_bal_def wrapped_B_def in_flight_set_def pend_set_def
      Auth_dom_def M_sum_def D_sum_def C_sum_def Rf_sum_def X_sum_def R_sum_def sum_list_fn_def)

(* WF+ does not require the balances to agree with replay of the local log.
   An isolated transfer event changes none of its accounting totals. *)
definition unmatched_transfer_log :: state where
  "unmatched_transfer_log = init_state\<lparr>log := (log init_state)(A := [EvXfer 0 1 1])\<rparr>"

lemma wf_plus_step_counterexample:
  "\<exists>H mode s s'. finite H \<and> WF_plus H mode s
       \<and> step mode G_all H s s' \<and> \<not> WF_plus H mode s'"
proof -
  let ?before = unmatched_transfer_log
  let ?after = "pop_event Burn G_all A (EvXfer 0 1 1) init_state"
  have before: "WF_plus {0,1} Burn ?before"
    unfolding unmatched_transfer_log_def WF_plus_def WF_def
    by (auto simp: init_state_def W0_def W1_def W2_def W3_def W4_def W5_def
        holder_bal_def in_flight_set_def pend_set_def fin_prefix_def Auth_dom_def
        M_sum_def D_sum_def C_sum_def Rf_sum_def X_sum_def R_sum_def sum_list_fn_def
        ev_mint_amt_def ev_debit_amt_def ev_credit_amt_def ev_refund_amt_def ev_ext_amt_def
        split: if_splits)
  have transition: "step Burn G_all {0,1} ?before ?after"
    by (rule step.s_reorg_step[where c=A and ev="EvXfer 0 1 1"])
       (simp_all add: unmatched_transfer_log_def init_state_def)
  have "holder_bal {0,1} ?after = 1"
    by (simp add: holder_bal_def pop_event_def move_balance_def init_state_def)
  moreover have "D_sum ?after = 0" "X_sum ?after = 0" "M_sum ?after = 0"
    "C_sum ?after = 0" "Rf_sum ?after = 0"
    by (simp_all add: D_sum_def X_sum_def M_sum_def C_sum_def Rf_sum_def
        sum_list_fn_def pop_event_def init_state_def)
  ultimately have after: "\<not> WF_plus {0,1} Burn ?after"
    unfolding WF_plus_def WF_def by simp
  have finite_holders: "finite ({0,1} :: holder set)" by simp
  show ?thesis using finite_holders before transition after by blast
qed

(* An explicit proof obligation. Its discharge needs a reachable-state
   invariant that relates the log to the state used for rollback. *)

lemma lemma2_wf_plus_invariant:
  assumes "finite H" and "reachable mode G_all H s"
    and preserve: "\<And>t t'. \<lbrakk> reachable mode G_all H t; WF_plus H mode t;
                                       step mode G_all H t t' \<rbrakk> \<Longrightarrow> WF_plus H mode t'"
  shows "WF_plus H mode s"
  using assms(2)
proof (induction rule: reachable.induct)
  case r_init
  then show ?case using assms(1) by (rule init_WF_plus)
next
  case (r_step s s')
  then show ?case by (blast intro: preserve)
qed

corollary corollary1_guarded_safety:
  assumes "finite H" and "reachable mode G_all H s"
    and preserve: "\<And>t t'. \<lbrakk> reachable mode G_all H t; WF_plus H mode t;
                                       step mode G_all H t t' \<rbrakk> \<Longrightarrow> WF_plus H mode t'"
  shows "int (Out H s) \<le> E_val s \<and> E_val s = int (Out H s) + int (U_val s)
       \<and> W0 s \<and> W1 s \<and> W2 s \<and> W3 s \<and> W4 s \<and> W5 s \<and> (mode = Lock \<longrightarrow> J_inv H s)"
proof -
  from assms have wfp: "WF_plus H mode s" by (rule lemma2_wf_plus_invariant)
  hence wf: "WF H mode s" unfolding WF_plus_def by simp
  from wf have t1: "E_val s = int (Out H s) + int (U_val s) \<and> int (Out H s) \<le> E_val s"
    by (rule theorem1_claim_conservation)
  from wf t1 show ?thesis unfolding WF_def by auto
qed

section \<open>6. Proposition 2: Supply Conservation and J Are Insufficient under Baseline B\<close>

(* Explicit witness state for Proposition 2(i): tentative redemption settled, then reorged *)
definition prop2_witness_reorg :: state where
  "prop2_witness_reorg = \<lparr>
    bal = (\<lambda>c acc. if c = A \<and> acc = Holder 0 then 100 else 0),
    frz = (\<lambda>_ _. 0),
    proc = (\<lambda>_ _. None),
    used_A = {1},
    nonce = (\<lambda>_. 0),
    ext_nonce = (\<lambda>_ . 1),
    log = (\<lambda>c. if c = A then [EvMint 1 0 100] else []),
    fin = (\<lambda>_. 0),
    auth = (\<lambda>a. if a = 1 then Some 100 else None),
    settled = {\<lparr>ex_rid = (A, 0), ex_ch = A, ex_n = 0, ex_hold = 0, ex_amt = 100, ex_kind = Redeem\<rparr>},
    net = {},
    clock = 0
  \<rparr>"

proposition prop2_reorg_witness_violates_I1:
  assumes "H = {0}"
  shows "int (Out H prop2_witness_reorg) > E_val prop2_witness_reorg
       \<and> J_inv H prop2_witness_reorg"
proof -
  have hb: "holder_bal {0} prop2_witness_reorg = 100"
    unfolding holder_bal_def prop2_witness_reorg_def by simp
  have wb: "wrapped_B {0} prop2_witness_reorg = 0"
    unfolding wrapped_B_def prop2_witness_reorg_def by simp
  have inf_e: "in_flight_set prop2_witness_reorg = {}"
    unfolding in_flight_set_def prop2_witness_reorg_def by auto
  have pend_e: "pend_set prop2_witness_reorg = {}"
    unfolding pend_set_def prop2_witness_reorg_def by auto
  have auth_d: "Auth_dom prop2_witness_reorg = {1}"
    unfolding Auth_dom_def prop2_witness_reorg_def by auto
  have r_s: "R_sum prop2_witness_reorg = 100"
    unfolding R_sum_def prop2_witness_reorg_def by simp
  have out_v: "Out {0} prop2_witness_reorg = 100"
    using hb inf_e pend_e unfolding Out_def by simp
  have e_v: "E_val prop2_witness_reorg = 0"
    using auth_d r_s unfolding E_val_def prop2_witness_reorg_def by simp
  have j_v: "J_inv {0} prop2_witness_reorg"
    using wb inf_e unfolding J_inv_def prop2_witness_reorg_def by simp
  have jb_v: "J_burn_inv prop2_witness_reorg"
    using inf_e unfolding J_burn_inv_def C_sum_def Rf_sum_def D_sum_def sum_list_fn_def
      ev_credit_amt_def ev_refund_amt_def ev_debit_amt_def prop2_witness_reorg_def by simp
  show ?thesis using assms out_v e_v j_v by simp
qed

proposition prop2_reorg_witness_silent_under_J_burn:
  assumes "H = {0}"
  shows "int (Out H prop2_witness_reorg) > E_val prop2_witness_reorg \<and> J_burn_inv prop2_witness_reorg"
proof -
  have out_v: "Out {0} prop2_witness_reorg = 100"
    unfolding Out_def holder_bal_def in_flight_set_def pend_set_def prop2_witness_reorg_def by auto
  have e_v: "E_val prop2_witness_reorg = 0"
    unfolding E_val_def Auth_dom_def R_sum_def prop2_witness_reorg_def by auto
  have jb_v: "J_burn_inv prop2_witness_reorg"
    unfolding J_burn_inv_def C_sum_def Rf_sum_def D_sum_def sum_list_fn_def
      ev_credit_amt_def ev_refund_amt_def ev_debit_amt_def in_flight_set_def prop2_witness_reorg_def by auto
  show ?thesis using assms out_v e_v jb_v by simp
qed

(* Explicit witness state for Proposition 2(ii): lock-and-mint recovery by role-only mint with J intact *)
definition prop2_witness_recovery :: state where
  "prop2_witness_recovery = \<lparr>
    bal = (\<lambda>c acc.
      if c = A \<and> acc = Bridge A then 100
      else if c = B \<and> acc = Holder 0 then 100
      else if c = A \<and> acc = Holder 1 then 100
      else 0),
    frz = (\<lambda>_ _. 0),
    proc = (\<lambda>c tid. if c = B \<and> tid = (A, 0) then Some Credited else None),
    used_A = {1},
    nonce = (\<lambda>c. if c = A then 1 else 0),
    ext_nonce = (\<lambda>_. 0),
    log = (\<lambda>c.
      let t = \<lparr>tr_id = (A, 0), tr_n = 0, tr_src = A, tr_dst = B, tr_from = 0, tr_to = 0, tr_amt = 100, tr_dl = 600\<rparr>
      in if c = A then [EvMint 1 0 100, EvDebit t, EvMint 0 1 100]
         else [EvCredit t]),
    fin = (\<lambda>_. 0),
    auth = (\<lambda>a. if a = 1 then Some 100 else None),
    settled = {},
    net = {},
    clock = 0
  \<rparr>"

proposition prop2_recovery_witness_violates_I1:
  assumes "H = {0, 1}"
  shows "int (Out H prop2_witness_recovery) > E_val prop2_witness_recovery
       \<and> J_inv H prop2_witness_recovery"
proof -
  have hb: "holder_bal {0, 1} prop2_witness_recovery = 200"
    unfolding holder_bal_def prop2_witness_recovery_def by simp
  have wb: "wrapped_B {0, 1} prop2_witness_recovery = 100"
    unfolding wrapped_B_def prop2_witness_recovery_def by simp
  have inf_e: "in_flight_set prop2_witness_recovery = {}"
    unfolding in_flight_set_def prop2_witness_recovery_def by auto
  have pend_e: "pend_set prop2_witness_recovery = {}"
    unfolding pend_set_def prop2_witness_recovery_def by auto
  have auth_d: "Auth_dom prop2_witness_recovery = {1}"
    unfolding Auth_dom_def prop2_witness_recovery_def by auto
  have r_s: "R_sum prop2_witness_recovery = 0"
    unfolding R_sum_def prop2_witness_recovery_def by simp
  have out_v: "Out {0, 1} prop2_witness_recovery = 200"
    using hb inf_e pend_e unfolding Out_def by simp
  have e_v: "E_val prop2_witness_recovery = 100"
    using auth_d r_s unfolding E_val_def prop2_witness_recovery_def by simp
  have j_v: "J_inv {0, 1} prop2_witness_recovery"
    using wb inf_e unfolding J_inv_def prop2_witness_recovery_def by simp
  show ?thesis using assms out_v e_v j_v by simp
qed

end
