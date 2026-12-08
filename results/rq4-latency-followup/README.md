# Counterbalanced RQ4 latency follow-up

The follow-up reuses the honest E1 workload and its original 20 workload seeds in each
bridge mode. A pair contains adjacent runs of the same mode and seed, one in the fully
guarded configuration G and one in the baseline B. Each run starts from a restored
genesis on the same three local Anvil processes and gets a fresh deployment. Deployment
and funding take place before the timed workload. Both configurations wait three source
confirmations before credit.

Order seed `20261208` shuffles the workload repetitions and assigns two G-first and
two B-first pairs to each four-pair block within each mode. Pair order is shuffled
across modes within the block. [Execution schedule](schedule.csv)

The endpoint is the harness's `credit_wall_ms`, from the start of debit processing
through the successful credit and its synchronous monitoring. It includes local RPC,
instant mining, attestation, and instrumentation. The analysis takes one median of
the ten transfers per run and computes G minus B within each pair. For each mode,
the median pair difference is the statistic for a two-sided exact randomization test.
Under the sharp null of no timing effect, first- and second-period outcomes are fixed.
The test reassigns the G-first label under the original two-of-four constraint in every
block, giving 7,776 assignments per mode. Holm adjustment covers the two mode tests.
[Randomization test method](https://academic.oup.com/jrsssb/article/85/5/1471/7246293)

## Results

All 80 runs completed, and all 800 transfers were credited at source depth three.
The effect is the median of the seed-matched G-minus-B differences between run
medians. Positive values mean G was slower.

| Mode | Pairs | Median G − B (ms) | G-first (ms) | B-first (ms) | Exact p | Holm-adjusted p |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Burn | 20 | +1.54 | +1.54 | +0.54 | 0.8326 | 0.8326 |
| Lock | 20 | −3.99 | +0.57 | −8.50 | 0.0445 | 0.0890 |

Both adjusted p-values exceed 0.05. The order columns are descriptive medians
within each sequence and show how the lock-mode estimates varied with order.
These timings describe one local Anvil session.

## Reproduce

From the repository root, build the pinned Solidity 0.8.24 contracts with Forge and
install the packages in `harness/requirements.txt`. The run uses loopback ports
8545 through 8547 and writes to a new directory.

```sh
python -m experiments.rq4_latency results/rq4-latency-rerun
```

The optional `--artifacts` flag points to another Foundry build directory. The command
below recomputes the archived statistics from the schedule, run rows, and transfer timings.

```sh
python -m experiments.rq4_latency results/rq4-latency-followup --analyse-only
```

The manifest records the versions, source and bytecode hashes, and evidence hashes.
[Run manifest](manifest.json) · [Run rows](runs.csv) · [Transfer timings](transfers.csv) ·
[Paired differences](pairs.csv) · [Summary](summary.json)
