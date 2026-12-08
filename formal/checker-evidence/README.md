# Model-checker evidence

The archive contains current-source TLC and Apalache runs and recovered Apalache transcripts.
The [manifest](manifest.json) records commands, tool versions, verdicts, and SHA-256 hashes.
The exact inputs for the reruns are in [inputs/tlc](inputs/tlc) and
[inputs/apalache](inputs/apalache). Logs retain checker output with local path prefixes
replaced by placeholders. The archive concerns model-level checks under the recorded guards
and bounds.

## TLC reruns

The reruns used TLC 2.19, revision `5a47802`, with Java 21.0.13.1, one worker, and fingerprint
polynomial 0. The manifest records the jar digest and exact arguments.
[TLA+ tools release](https://github.com/tlaplus/tlaplus/releases/tag/v1.7.4)

| Run | Scope | Verdict | Generated | Distinct | Complete depth |
| --- | --- | --- | ---: | ---: | ---: |
| [Three-chain burn safety](logs/tlc/guarded-burn-three-chains.log) | Three chains, two holders, amounts 1 and 2 | Timed out at 55 s | 19,708 | 6,513 | — |
| [Three-chain lock safety](logs/tlc/guarded-lock-three-chains.log) | Three chains, two holders, amounts 1 and 2 | Timed out at 55 s | 21,300 | 6,598 | — |
| [Bounded burn safety](logs/tlc/guarded-burn-bounded.log) | Two chains, one holder, unit amounts | No error, search complete | 412,853 | 54,920 | 33 |
| [Bounded lock safety](logs/tlc/guarded-lock-bounded.log) | Two chains, one holder, unit amounts | No error, search complete | 44,525 | 6,152 | 27 |
| [Constrained liveness](logs/tlc/guarded-liveness.log) | Two burn-mode chains, one holder, unit amounts | No error, state and temporal searches complete | 105,609 | 10,156 | 30 |

The completed safety configurations check `IndInv_Accounting`, `I1_ClaimConservation`,
and `I1_Strong` with all eight guards enabled. They override `AuthIds` to one identifier,
`MaxClock` to 1, and `MaxLogs` to 2. `MaxLogs` gates the transitions that consult it.
The original three-chain runs use the module defaults and did not complete. Their
numbers are the last reported progress counters.

The liveness configuration checks `Lv1d_Multi` under `FairSpec` and `Lv1dConstraint`.
The constraint limits authorized issuance and nonces, excludes extinctions, and
restricts the event types in retained logs. It checks eventual credit or refund only in the
constrained model under its stated fairness assumptions.

To reproduce a completed safety check, change to `inputs/tlc`, provide the jar matching
the manifest, and run:

~~~sh
java -Xmx1024m -XX:+UseParallelGC -cp /path/to/tla2tools.jar tlc2.TLC \
  -workers 1 -fp 0 -config GuardedSafety_Burn_2chains_1holder.cfg RWACrossChainMulti
~~~

The manifest lists the other input names and commands. The 55-second cutoff was a run
resource limit for the three-chain attempts.

## Current-source Apalache reruns

The reruns used Apalache 0.63.0, build `67b8ec6`, and Java 21.0.13.1. The manifest records
the distribution and jar hashes, the exact command arguments, and the wall limits.
[Apalache 0.63.0 release](https://github.com/apalache-mc/apalache/releases/tag/v0.63.0)

| Run | Initial predicate / transition / invariant | Transition bound | Verdict |
| --- | --- | ---: | --- |
| [Stage A, burn](logs/apalache-current/guarded-stage-a.log) | `InitInd_StageA` / `ForwardNext` / `IndInv_Type` | 1 | No error through length 1 |
| [From initialization, burn](logs/apalache-current/guarded-init-burn-depth-two.log) | `Init` / `Next` / `IndInv_Accounting` | 2 | No error through length 2 |
| [From initialization, lock](logs/apalache-current/guarded-init-lock-depth-two.log) | `Init` / `Next` / `IndInv_Accounting` | 2 | No error through length 2 |
| [From initialization, burn](logs/apalache-current/guarded-init-burn.log) | `Init` / `Next` / `IndInv_Accounting` | 3 | Timed out at 220 s |
| [From initialization, lock](logs/apalache-current/guarded-init-lock.log) | `Init` / `Next` / `IndInv_Accounting` | 3 | Timed out at 220 s |

All of these checks use two chains, two holders, two authorization identifiers, and
guards `G1` through `G7` enabled. Stage A starts from a symbolic pre-state with at
most one log entry per chain and uses the transition relation that excludes rollback.
The reachability checks start with empty logs and use the full transition relation.
The bounds are lengths of symbolic computations.

To reproduce the completed burn-mode reachability check, change to `inputs/apalache`,
provide the jar matching the manifest, and run the recorded command:

~~~sh
java -Xmx1536m -jar /path/to/apalache.jar check --out-dir=output \
  --cinit=CInit_Burn --init=Init --next=Next --inv=IndInv_Accounting \
  --length=2 RWACrossChainInductive.tla
~~~

## Recovered Apalache transcripts

These December 7, 2026 transcripts report Apalache **0.63.0**, build **67b8ec6**.
They record one-transition checks initialized from stage-specific symbolic predicates.
The configured symbolic pre-state shape allows at most one log entry per chain in the
repository's model. The historical records preserve command arguments, configuration
names and resolved predicates, and reported outcomes. They contain no input snapshots
or hashes, so their exact source bytes cannot be authenticated to the current checkout.

| Recovered run | Transition and invariant | Reported verdict |
| --- | --- | --- |
| [Stage A, burn](logs/apalache-recovered/stage-a-burn-forward.log) | `ForwardNext` / `IndInv_Type` | No error through length 1 |
| [Stage B, burn](logs/apalache-recovered/stage-b-burn.log) | `Next` / `IndInv_WFPlus` | No error through length 1 |
| [Stage B, lock](logs/apalache-recovered/stage-b-lock.log) | `Next` / `IndInv_WFPlus` | No error through length 1 |
| [Stage C, burn](logs/apalache-recovered/stage-c-burn.log) | `Next` / `IndInv_Accounting` | No error through length 1 |
| [Stage C, lock accounting delta](logs/apalache-recovered/stage-c-lock-delta.log) | `Next` / `IndInv_AccountingDelta` | No error through length 1 |
| [Stage C, lock full accounting](logs/apalache-recovered/stage-c-lock-full.log) | `Next` / `IndInv_Accounting` | Transcript ends before a final verdict |

The lock accounting-delta verdict applies to its predicate. The archive provides no final
verdict for the historical full lock accounting job and no transcript for a historical
depth-three check from initialization.
