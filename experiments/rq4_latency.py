"""Run and analyse the counterbalanced RQ4 follow-up on the honest E1 workload."""
from __future__ import annotations

import argparse
import csv
import hashlib
import json
import platform
import random
import socket
import subprocess
from collections import defaultdict
from contextlib import ExitStack
from dataclasses import asdict, dataclass
from datetime import datetime, timezone
from decimal import Decimal
from importlib.metadata import version
from itertools import combinations, product
from pathlib import Path
from statistics import median

from .schema import Sink

MODES = ("burn", "lock")
BLOCKS = 5
PAIRS_PER_BLOCK = 4
TRANSFERS = 10
ORDER_SEED = 20261208
EXPERIMENT = "E1"
WORKLOAD = {"n_transfers": TRANSFERS}


@dataclass(frozen=True)
class Pair:
    block: int
    mode: str
    rep: int
    seed: int
    first: str

    @property
    def configs(self) -> tuple[str, str]:
        return (self.first, "B" if self.first == "G" else "G")

    def run_id(self, config: str) -> str:
        return f"RQ4-order/{self.mode}/{config}/r{self.rep}"


def write_json(path: Path, data: dict) -> None:
    path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8", newline="\n")


def write_csv(path: Path, rows: list[dict]) -> None:
    with path.open("w", encoding="utf-8", newline="") as out:
        writer = csv.DictWriter(out, fieldnames=list(rows[0]), lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)


def read_csv(path: Path) -> list[dict]:
    with path.open(encoding="utf-8", newline="") as stream:
        return list(csv.DictReader(stream))


def schedule(order_seed: int, workload_seed) -> list[Pair]:
    rng = random.Random(order_seed)
    repetitions = {mode: rng.sample(range(BLOCKS * PAIRS_PER_BLOCK), BLOCKS * PAIRS_PER_BLOCK)
                   for mode in MODES}
    pairs = []
    for block in range(BLOCKS):
        group = []
        for mode in MODES:
            start = block * PAIRS_PER_BLOCK
            reps = repetitions[mode][start:start + PAIRS_PER_BLOCK]
            g_first = set(rng.sample(reps, PAIRS_PER_BLOCK // 2))
            group.extend(Pair(block + 1, mode, rep, workload_seed(mode, rep),
                              "G" if rep in g_first else "B") for rep in reps)
        rng.shuffle(group)
        pairs.extend(group)
    return pairs


class TimingSink(Sink):
    def add(self, table: str, row: dict) -> None:
        if table in ("runs", "transfers"):
            super().add(table, row)


def execute(destination: Path, order_seed: int, artifacts: Path | None) -> None:
    from harness import env
    from .catalogue import EXPERIMENTS
    from .run import MASTER_SEED, code_hash, derive_seed, scenario_name
    from .testbed import Run, Testbed

    if artifacts is not None:
        env.OUT = artifacts.resolve()
    spec = EXPERIMENTS[EXPERIMENT]
    if spec["grid"] != [WORKLOAD] or spec["track_reorgs"] or spec["reps"] != BLOCKS * PAIRS_PER_BLOCK:
        raise ValueError("The follow-up expects the original honest E1 workload and repetitions.")
    pairs = schedule(order_seed, lambda mode, rep: derive_seed(EXPERIMENT, mode, WORKLOAD, rep))
    nodes = env.Nodes()
    for port in env.PORT.values():
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", port))

    destination.mkdir(parents=True, exist_ok=False)
    write_csv(destination / "schedule.csv", [
        {"sequence": sequence, **asdict(pair)} for sequence, pair in enumerate(pairs, 1)
    ])
    manifest = {
        "experiment": EXPERIMENT,
        "status": "running",
        "started_utc": datetime.now(timezone.utc).isoformat(),
        "order_seed": order_seed,
        "workload_master_seed": MASTER_SEED,
        "workload": WORKLOAD,
        "blocks": BLOCKS,
        "pairs_per_mode_per_block": PAIRS_PER_BLOCK,
        "k_final": 3,
        "python": platform.python_version(),
        "platform": platform.platform(),
        "anvil": subprocess.check_output([env.anvil_bin(), "--version"], text=True).strip(),
        "dependencies": {name: version(name) for name in ("web3", "eth-account", "eth-abi")},
        "workload_code_sha256": code_hash(),
        "followup_code_sha256": hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
        "contract_artifacts": {
            name: {
                "compiler": artifact["metadata"]["compiler"]["version"],
                "bytecode_sha256": hashlib.sha256(bytes.fromhex(artifact["bytecode"]["object"][2:])).hexdigest(),
            }
            for name in ("AttestationVerifier", "AuthoritativeRegistry", "BondToken",
                         "CrossChainBridge", "ClaimLens")
            for artifact in [env.artifact(name)]
        },
    }
    write_json(destination / "manifest.json", manifest)
    sink = TimingSink(destination)
    with ExitStack() as stack:
        for node in nodes.n.values():
            stack.callback(node.stop)
            node.start()
            if node.proc.poll() is not None or node.w3.eth.chain_id != node.chain_id:
                raise RuntimeError(f"Could not verify the local Anvil node for chain {node.name}.")
        genesis = {name: node.snapshot() for name, node in nodes.n.items()}
        for sequence, pair in enumerate(pairs, 1):
            for config in pair.configs:
                for name, node in nodes.n.items():
                    node.revert(genesis[name])
                    genesis[name] = node.snapshot()
                testbed = Testbed(nodes, pair.mode, config, k_final=3)
                run = Run(testbed, sink, pair.run_id(config), EXPERIMENT, scenario_name(WORKLOAD),
                          pair.seed, pair.rep, WORKLOAD)
                spec["fn"](run, WORKLOAD)
                run.finish({"in_model": True})
                sink.flush()
            print(f"Pair {sequence:02}/{len(pairs)} {pair.mode} r{pair.rep} {''.join(pair.configs)}", flush=True)

    analyse(destination)
    manifest.update(status="complete", finished_utc=datetime.now(timezone.utc).isoformat())
    manifest["outputs_sha256"] = {name: hashlib.sha256((destination / name).read_bytes()).hexdigest()
                                  for name in ("schedule.csv", "runs.csv", "transfers.csv", "pairs.csv", "summary.json")}
    write_json(destination / "manifest.json", manifest)


def exact_p_value(blocks: list[list[float]], observed: float) -> tuple[float, int]:
    """Randomize the G-first labels within each block under the sharp null."""
    allocations = []
    for differences in blocks:
        orders = combinations(range(len(differences)), len(differences) // 2)
        allocations.append([
            [delta if i in g_first else -delta for i, delta in enumerate(differences)]
            for g_first in orders
        ])
    extreme, total = 0, 0
    for assignment in product(*allocations):
        effect = median(delta for block in assignment for delta in block)
        extreme += abs(effect) >= abs(observed)
        total += 1
    return extreme / total, total


def analyse(directory: Path) -> dict:
    design = read_csv(directory / "schedule.csv")
    runs = read_csv(directory / "runs.csv")
    runs_by_id = {row["run_id"]: row for row in runs}
    transfers = defaultdict(list)
    for row in read_csv(directory / "transfers.csv"):
        transfers[row["run_id"]].append(row)
    pairs = [Pair(int(row["block"]), row["mode"], int(row["rep"]), int(row["seed"]), row["first"])
             for row in design]
    expected_runs = {pair.run_id(config) for pair in pairs for config in pair.configs}
    if (len(pairs) != len(MODES) * BLOCKS * PAIRS_PER_BLOCK
            or len(expected_runs) != len(runs) or runs_by_id.keys() != expected_runs
            or transfers.keys() != expected_runs):
        raise ValueError("The archived runs and transfers must cover the full planned schedule.")

    paired = []
    for sequence, pair in enumerate(pairs, 1):
        workloads, medians = [], {}
        for config in pair.configs:
            run_id = pair.run_id(config)
            row = runs_by_id[run_id]
            credits = sorted(transfers[run_id], key=lambda credit: int(credit["debit_step"]))
            if (row["config"] != config or row["mode"] != pair.mode or int(row["seed"]) != pair.seed
                    or row["any_violation"] != "False" or row["n_attack"] != "0" or row["n_reverted"] != "0"
                    or len(credits) != TRANSFERS or any(
                        credit["final_status"] != "credited" or credit["credit_src_depth"] != "3"
                        for credit in credits)):
                raise ValueError(f"Unexpected honest E1 outcome in {run_id}.")
            workloads.append([tuple(c[key] for key in ("src", "dst", "from", "to", "amount"))
                              for c in credits])
            medians[config] = median(int(Decimal(c["credit_wall_ms"]) * 1000) for c in credits)
        if workloads[0] != workloads[1]:
            raise ValueError(f"Transfer workloads diverged in pair {sequence}.")
        paired.append({"sequence": sequence, **asdict(pair),
                       "g_median_ms": medians["G"] / 1000,
                       "b_median_ms": medians["B"] / 1000,
                       "g_minus_b_us": medians["G"] - medians["B"]})

    summary = {}
    for mode in MODES:
        mode_rows = [row for row in paired if row["mode"] == mode]
        differences, time_order_differences = [], []
        for block in range(1, BLOCKS + 1):
            rows = [row for row in mode_rows if row["block"] == block]
            if len(rows) != PAIRS_PER_BLOCK or sum(row["first"] == "G" for row in rows) != PAIRS_PER_BLOCK // 2:
                raise ValueError(f"Unbalanced schedule for {mode}, block {block}.")
            differences.extend(row["g_minus_b_us"] for row in rows)
            time_order_differences.append([row["g_minus_b_us"] if row["first"] == "G"
                                          else -row["g_minus_b_us"] for row in rows])
        effect = median(differences)
        p_value, assignments = exact_p_value(time_order_differences, effect)
        summary[mode] = {
            "pairs": len(mode_rows),
            "transfers_per_run": TRANSFERS,
            "median_paired_g_minus_b_ms": effect / 1000,
            "median_g_minus_b_ms_by_first": {
                config: median(row["g_minus_b_us"] for row in mode_rows if row["first"] == config) / 1000
                for config in ("G", "B")
            },
            "exact_two_sided_p": p_value,
            "assignments": assignments,
        }
    for rank, mode in enumerate(sorted(MODES, key=lambda mode: summary[mode]["exact_two_sided_p"])):
        adjusted = min(1, (len(MODES) - rank) * summary[mode]["exact_two_sided_p"])
        summary[mode]["holm_p"] = max(adjusted, previous) if rank else adjusted
        previous = summary[mode]["holm_p"]
    write_csv(directory / "pairs.csv", paired)
    write_json(directory / "summary.json", summary)
    return summary


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--order-seed", type=int, default=ORDER_SEED)
    parser.add_argument("--artifacts", type=Path, help="Compiled Foundry output directory")
    parser.add_argument("--analyse-only", action="store_true", help="Recompute from existing run and transfer data")
    args = parser.parse_args()
    if args.analyse_only:
        print(json.dumps(analyse(args.output), indent=2))
    else:
        execute(args.output, args.order_seed, args.artifacts)


if __name__ == "__main__":
    main()
