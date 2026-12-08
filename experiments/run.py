"""Stage 5 campaign runner.

    python3 -m experiments.run                 # all experiments, full repetitions
    python3 -m experiments.run --exp E2 E9     # selected experiments
    python3 -m experiments.run --smoke         # one repetition and the first grid point of each

Writes dataset/raw/<exp>/{runs,steps,ownership,transfers,extinctions,messages}.csv and
dataset/manifest.json. Starts and stops its own three anvil nodes (ports 8545-8547).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import shutil
import subprocess
import sys
import time
import traceback
from datetime import datetime, timezone
from pathlib import Path

from harness.env import ROOT, Nodes
from .catalogue import EXPERIMENTS
from .schema import Sink
from .testbed import Run, Testbed

MASTER_SEED = 20261116
DATA = ROOT / "dataset"


def derive_seed(exp: str, mode: str, params: dict, rep: int) -> int:
    """Seed of a run's workload. The configuration is deliberately excluded (paired design)."""
    s = f"{MASTER_SEED}|{exp}|{mode}|{json.dumps(params, sort_keys=True)}|{rep}"
    return int(hashlib.sha256(s.encode()).hexdigest()[:12], 16)


def scenario_name(params: dict) -> str:
    return ";".join(f"{k}={v}" for k, v in sorted(params.items())) or "default"


def code_hash() -> str:
    h = hashlib.sha256()
    files = list((ROOT / "src").rglob("*.sol")) + list((ROOT / "harness").glob("*.py")) + \
        [ROOT / "experiments" / f for f in ("testbed.py", "catalogue.py", "run.py", "schema.py")]
    for p in sorted(files):  # data-generating code only (analysis scripts excluded)
        h.update(p.read_bytes())
    return h.hexdigest()


def run_experiment(nodes, name: str, smoke: bool, log) -> dict:
    spec = EXPERIMENTS[name]
    sink = Sink(DATA / "raw" / name)
    grid = spec["grid"][:1] if smoke else spec["grid"]
    reps = 1 if smoke else spec["reps"]
    counts = {"runs": 0, "crashes": 0}
    t0 = time.time()
    for mode in spec["modes"]:
        for config in spec["configs"]:
            tb = Testbed(nodes, mode, config, k_final=3)
            for params in grid:
                for rep in range(reps):
                    seed = derive_seed(name, mode, params, rep)
                    phash = hashlib.sha256(json.dumps(params, sort_keys=True).encode()).hexdigest()[:8]
                    run_id = f"{name}/{mode}/{config}/{phash}/r{rep}"
                    tb.reset()
                    run = Run(tb, sink, run_id, name, scenario_name(params), seed, rep, params, spec["track_reorgs"])
                    if "k" in params:
                        run.k = params["k"]
                    if spec["track_reorgs"]:
                        depth = max(params.get("d", 0), run.k) + 1
                        run.mine("A", depth)
                        run.mine("B", depth)
                    try:
                        spec["fn"](run, params)
                        in_model = not (
                            (name == "E8" and params["d"] > params["k"])
                            or (name == "E11" and getattr(run, "_out_of_model", False))
                        )
                        row = run.finish({"in_model": in_model})
                        counts["runs"] += 1
                    except Exception:
                        counts["crashes"] += 1
                        log.write(f"CRASH {run_id}\n{traceback.format_exc()}\n")
                        log.flush()
                        sink.buf = {t: [] for t in sink.buf}
                        continue
                    sink.flush()
            print(f"  {name} {mode:<4} {config:<11} done ({counts['runs']} runs, {time.time() - t0:.0f}s)",
                  flush=True)
    counts["seconds"] = round(time.time() - t0, 1)
    return counts


def _toolchain_info() -> str:
    lines = []
    for exe in ("forge", "anvil"):
        cand = shutil.which(exe) or os.path.expanduser(f"~/.foundry/bin/{exe}")
        if not os.path.exists(cand) and os.path.exists(cand + ".exe"):
            cand = cand + ".exe"
        if os.path.exists(cand):
            out = subprocess.run([cand, "--version"], capture_output=True, text=True).stdout.strip().splitlines()
            if out:
                lines.append(out[0])
    return "\n".join(lines)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--exp", nargs="*", default=list(EXPERIMENTS))
    ap.add_argument("--smoke", action="store_true")
    a = ap.parse_args(argv)
    DATA.mkdir(parents=True, exist_ok=True)
    manifest_p = DATA / "manifest.json"
    manifest = json.loads(manifest_p.read_text()) if manifest_p.exists() else {"experiments": {}}
    tool = _toolchain_info()
    manifest.update({"master_seed": MASTER_SEED, "code_sha256": code_hash(), "toolchain": tool,
                     "python": platform.python_version(), "platform": platform.platform(),
                     "smoke": a.smoke})
    with (DATA / "crashes.log").open("a") as log, Nodes() as nodes:
        for name in a.exp:
            for t in ("runs", "steps", "ownership", "transfers", "extinctions", "messages"):
                (DATA / "raw" / name / f"{t}.csv").unlink(missing_ok=True)
            print(f"== {name}", flush=True)
            started = datetime.now(timezone.utc).isoformat()
            c = run_experiment(nodes, name, a.smoke, log)
            manifest["experiments"][name] = {"started_utc": started, **c,
                                             "finished_utc": datetime.now(timezone.utc).isoformat()}
            manifest_p.write_text(json.dumps(manifest, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
