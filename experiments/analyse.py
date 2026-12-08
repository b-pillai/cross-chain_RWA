"""Stage 5 analysis: merges raw tables, computes statistics, writes tables, figures and summary.json.

    python3 -m experiments.analyse

Statistics
- Proportions (violation rates, acceptance rates): Wilson score 95% interval.
- Paired comparison of a configuration with G on the same seeds: exact McNemar test (two-sided
  binomial test on discordant pairs). Runs are paired because workload seeds exclude the config.
- E1 debit-to-credit timings: pooled transfer medians are descriptive. The two-sided exact sign
  test compares median times within runs paired by mode, scenario, repetition, and workload seed.
- Continuous measures (gas, latency, recovery time): mean or median with a percentile bootstrap
  95% interval (10,000 resamples, seed 20261116). Differences of means G - B: bootstrap of the
  difference with independent resampling. Wall-clock measures are local-testbed timings only.
"""
from __future__ import annotations

import json
import math
from pathlib import Path

import numpy as np
import pandas as pd
from scipy import stats

from .catalogue import H4_GAS_THRESHOLDS

ROOT = Path(__file__).resolve().parents[1]
RAW = ROOT / "dataset" / "raw"
DS = ROOT / "dataset"
OUT = ROOT / "results" / "stage5"
TAB = OUT / "tables"
FIG = OUT / "figures"
RNG = np.random.default_rng(20261116)
NBOOT = 10_000
TABLES = ["runs", "steps", "ownership", "transfers", "extinctions", "messages"]
CONFIG_ORDER = ["G", "B"] + [f"G-minus-G{i}" for i in range(1, 8)]
BLUE, ORANGE, AQUA = "#2a78d6", "#eb6834", "#1baf7a"
INK, INK2, GRID = "#0b0b0b", "#52514e", "#e4e3df"
SEQ = ["#fcfcfb", "#cde2fb", "#9ec5f4", "#6da7ec", "#3987e5", "#256abf", "#184f95", "#0d366b"]


# ------------------------------------------------------------------------------- utilities
def wilson(k: int, n: int, z: float = 1.959964):
    if n == 0:
        return (math.nan, math.nan, math.nan)
    p = k / n
    d = 1 + z * z / n
    c = (p + z * z / (2 * n)) / d
    h = z * math.sqrt(p * (1 - p) / n + z * z / (4 * n * n)) / d
    return (p, max(0.0, c - h), min(1.0, c + h))


def boot_ci(x, fn=np.mean):
    x = np.asarray(x, dtype=float)
    x = x[~np.isnan(x)]
    if len(x) == 0:
        return (math.nan, math.nan, math.nan)
    if np.all(x == x[0]):
        return (float(x[0]), float(x[0]), float(x[0]))
    idx = RNG.integers(0, len(x), size=(NBOOT, len(x)))
    b = fn(x[idx], axis=1)
    return (float(fn(x)), float(np.percentile(b, 2.5)), float(np.percentile(b, 97.5)))


def boot_diff(a, b):
    a, b = np.asarray(a, float), np.asarray(b, float)
    if len(a) == 0 or len(b) == 0:
        return (math.nan,) * 3
    d = a.mean() - b.mean()
    if np.all(a == a[0]) and np.all(b == b[0]):
        return (float(d), float(d), float(d))
    ia = RNG.integers(0, len(a), size=(NBOOT, len(a)))
    ib = RNG.integers(0, len(b), size=(NBOOT, len(b)))
    bd = a[ia].mean(1) - b[ib].mean(1)
    return (float(d), float(np.percentile(bd, 2.5)), float(np.percentile(bd, 97.5)))


def mcnemar(x_ref: pd.Series, x_cmp: pd.Series):
    """Exact McNemar on paired booleans; returns (b, c, p) with b = ref only, c = cmp only."""
    b = int((x_ref & ~x_cmp).sum())
    c = int((~x_ref & x_cmp).sum())
    if b + c == 0:
        return b, c, 1.0
    return b, c, float(stats.binomtest(b, b + c, 0.5).pvalue)


def fmt_ci(t, nd=1, pct=False):
    if any(isinstance(v, float) and math.isnan(v) for v in t):
        return "n/a"
    m = 100 if pct else 1
    return f"{t[0]*m:.{nd}f} [{t[1]*m:.{nd}f}, {t[2]*m:.{nd}f}]"


def save(df: pd.DataFrame, name: str, note: str = ""):
    TAB.mkdir(parents=True, exist_ok=True)
    df.to_csv(TAB / f"{name}.csv", index=False)
    md = (f"<!-- {note} -->\n" if note else "") + df.to_markdown(index=False)
    (TAB / f"{name}.md").write_text(md + "\n")


def load():
    data = {}
    for t in TABLES:
        parts = [pd.read_csv(p, low_memory=False) for p in sorted(RAW.glob(f"*/{t}.csv"))]
        df = pd.concat(parts, ignore_index=True) if parts else pd.DataFrame()
        df.to_csv(DS / f"{t}.csv.gz", index=False, compression="gzip")
        data[t] = df
    r = data["runs"]
    r["params_d"] = r["params"].apply(json.loads)
    return data


def cfg_sort(df, col="config"):
    df[col] = pd.Categorical(df[col], [c for c in CONFIG_ORDER if c in set(df[col])], ordered=True)
    return df.sort_values([c for c in ["exp", "mode", col] if c in df.columns])


def violation_table(runs, by, ref="G"):
    rows = []
    for key, g in runs.groupby(by, observed=True):
        key = key if isinstance(key, tuple) else (key,)
        k, n = int(g.any_violation.sum()), len(g)
        p = wilson(k, n)
        row = dict(zip(by, key))
        row.update({"runs": n, "violating_runs": k, "rate_pct_[95%CI]": fmt_ci(p, 1, True),
                    "mean_max_excess": round(g.max_excess.mean(), 1),
                    "attack_accepted": int(g.n_attack_success.sum()), "attacks": int(g.n_attack.sum())})
        rows.append(row)
    return pd.DataFrame(rows)


def paired_vs(runs, ref="G", keys=("mode", "scenario", "rep")):
    """McNemar of each config against `ref` on runs matched by (mode, scenario, rep)."""
    out = []
    base = runs[runs.config == ref].set_index(list(keys)).any_violation
    for cfg, g in runs[runs.config != ref].groupby("config", observed=True):
        gi = g.set_index(list(keys)).any_violation
        j = base.to_frame("ref").join(gi.to_frame("cmp"), how="inner")
        b, c, p = mcnemar(j.ref.astype(bool), j.cmp.astype(bool))
        out.append({"config": cfg, "pairs": len(j), f"{ref}_only": b, "config_only": c, "exact_mcnemar_p": p})
    return pd.DataFrame(out)


def paired_wall_time_summary(transfers):
    """Compare G and B using one median credit time per matched run."""
    pair_keys = ["scenario", "rep", "seed"]
    run_medians = transfers.groupby(
        ["run_id", "mode", "config", *pair_keys], as_index=False
    ).credit_wall_ms.median()
    results = {}
    for mode, group in run_medians.groupby("mode"):
        pairs = group.pivot(index=pair_keys, columns="config", values="credit_wall_ms")
        pairs = pairs.reindex(columns=["G", "B"]).dropna()
        # Timings are stored to 0.001 ms, so an even-sized median can add one decimal.
        differences = (pairs["G"] - pairs["B"]).round(4)
        slower = int((differences > 0).sum())
        faster = int((differences < 0).sum())
        non_tied = slower + faster
        results[mode] = {
            "pairs": len(differences),
            "G_slower": slower,
            "G_faster": faster,
            "ties": len(differences) - non_tied,
            "median_paired_difference_ms": round(float(differences.median()), 4) if len(differences) else None,
            "exact_sign_p": float(stats.binomtest(slower, non_tied, 0.5).pvalue) if non_tied else None,
        }
    return results


# ------------------------------------------------------------------------------- figures
def _mpl():
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    plt.rcParams.update({"font.size": 9, "axes.edgecolor": INK2, "axes.labelcolor": INK, "xtick.color": INK2,
                         "ytick.color": INK2, "axes.grid": True, "grid.color": GRID, "grid.linewidth": 0.6,
                         "axes.spines.top": False, "axes.spines.right": False, "font.family": "DejaVu Sans",
                         "figure.dpi": 150, "savefig.bbox": "tight", "axes.axisbelow": True})
    return plt


def savefig(fig, name):
    FIG.mkdir(parents=True, exist_ok=True)
    fig.savefig(FIG / f"{name}.png", dpi=200)
    fig.savefig(FIG / f"{name}.pdf")


def heat(ax, M, rows, cols, title, vmax=1.0, fmt="{:.0%}", annotate=True):
    from matplotlib.colors import LinearSegmentedColormap
    cmap = LinearSegmentedColormap.from_list("seq", SEQ)
    ax.imshow(M, cmap=cmap, vmin=0, vmax=vmax, aspect="auto")
    ax.set_xticks(range(len(cols)), cols, rotation=0)
    ax.set_yticks(range(len(rows)), rows)
    ax.grid(False)
    ax.tick_params(length=0)
    for i in range(M.shape[0] if annotate else 0):
        for j in range(M.shape[1]):
            v = M[i, j]
            if np.isnan(v):
                continue
            ax.text(j, i, fmt.format(v), ha="center", va="center", fontsize=7,
                    color="#fcfcfb" if v / vmax > 0.55 else INK)
    ax.set_title(title, fontsize=9, color=INK, loc="left")
    for s in ax.spines.values():
        s.set_visible(False)


# ------------------------------------------------------------------------------- analyses
def main():
    d = load()
    runs, steps, tr, ex, msgs = d["runs"], d["steps"], d["transfers"], d["extinctions"], d["messages"]
    S: dict = {"n_runs": int(len(runs)), "n_steps": int(len(steps)), "n_transfers": int(len(tr)),
               "n_messages": int(len(msgs)), "runs_per_exp": runs.groupby("exp").size().to_dict()}
    plt = _mpl()

    # ---------------- overall violation table, all experiments
    v = cfg_sort(violation_table(runs, ["exp", "mode", "config"]))
    save(v, "T0_violations_by_experiment", "Runs with any invariant failure; Wilson 95% CI")
    S["G_violating_runs_in_model"] = int(runs[(runs.config == "G") & runs.in_model].any_violation.sum())
    S["G_runs_in_model"] = int(((runs.config == "G") & runs.in_model).sum())
    S["G_attacks_accepted"] = int(runs[runs.config == "G"].n_attack_success.sum())
    S["G_attacks"] = int(runs[runs.config == "G"].n_attack.sum())
    gin = runs[(runs.config == "G") & runs.in_model]
    S["G_violation_rate_ci"] = wilson(int(gin.any_violation.sum()), len(gin))

    # ---------------- E1 gas and latency
    e1 = steps[(steps.exp == "E1") & (steps.status == "ok") & steps.gas_used.notna()].merge(
        runs[["run_id", "mode", "config"]], on="run_id")
    rows = []
    h4_rows = []
    for (mode, action), g in e1.groupby(["mode", "action"]):
        a = g[g.config == "G"].gas_used.astype(float)
        b = g[g.config == "B"].gas_used.astype(float)
        if action in ("MintAuthorised", "MintAuthorisedBatch", "MintAuthorisedWithProof", "MintByRole",
                      "IssueAuthBatch", "IssueAuthMerkleBatch", "RegisterAuthRoot"):
            continue
        diff = boot_diff(a, b)
        ov_pct = round(100 * diff[0] / b.mean(), 2) if len(b) else math.nan
        rows.append({"mode": mode, "action": action, "n_G": len(a), "n_B": len(b),
                     "G_mean_gas_[95%CI]": fmt_ci(boot_ci(a), 0), "B_mean_gas_[95%CI]": fmt_ci(boot_ci(b), 0),
                     "G_minus_B_[95%CI]": fmt_ci(diff, 0), "overhead_pct": ov_pct})
        if action in H4_GAS_THRESHOLDS and len(a) and len(b):
            th = H4_GAS_THRESHOLDS[action]
            h4_rows.append({"mode": mode, "action": action, "overhead_pct": ov_pct,
                            "threshold_pct": th["max_overhead_pct"], "extra_gas": round(diff[0], 1),
                            "threshold_gas": th["max_extra_gas"],
                            "H4_pass": bool(ov_pct <= th["max_overhead_pct"] and diff[0] <= th["max_extra_gas"])})
    for mode in ("burn", "lock"):  # issuance path differs by design: G = MintAuthorised, B = MintByRole
        a = e1[(e1["mode"] == mode) & (e1.config == "G") & (e1.action == "MintAuthorised")].gas_used.astype(float)
        b = e1[(e1["mode"] == mode) & (e1.config == "B") & (e1.action == "MintByRole")].gas_used.astype(float)
        diff = boot_diff(a, b)
        rows.append({"mode": mode, "action": "Issuance (G: MintAuthorised, B: MintByRole)", "n_G": len(a),
                     "n_B": len(b), "G_mean_gas_[95%CI]": fmt_ci(boot_ci(a), 0),
                     "B_mean_gas_[95%CI]": fmt_ci(boot_ci(b), 0), "G_minus_B_[95%CI]": fmt_ci(diff, 0),
                     "overhead_pct": round(100 * diff[0] / b.mean(), 2)})
        ab = e1[(e1["mode"] == mode) & (e1.config == "G") & (e1.action == "MintAuthorisedBatch")].gas_used.astype(float) / 4.0
        if len(ab) and len(b):
            diff_b = boot_diff(ab, b)
            ov_b = round(100 * diff_b[0] / b.mean(), 2)
            rows.append({"mode": mode, "action": "IssuanceBatchPerHolder (n=4)", "n_G": len(ab),
                         "n_B": len(b), "G_mean_gas_[95%CI]": fmt_ci(boot_ci(ab), 0),
                         "B_mean_gas_[95%CI]": fmt_ci(boot_ci(b), 0), "G_minus_B_[95%CI]": fmt_ci(diff_b, 0),
                         "overhead_pct": ov_b})
            th = H4_GAS_THRESHOLDS["IssuanceBatchPerHolder"]
            h4_rows.append({"mode": mode, "action": "IssuanceBatchPerHolder", "overhead_pct": ov_b,
                            "threshold_pct": th["max_overhead_pct"], "extra_gas": round(diff_b[0], 1),
                            "threshold_gas": th["max_extra_gas"],
                            "H4_pass": bool(ov_b <= th["max_overhead_pct"] and diff_b[0] <= th["max_extra_gas"])})
        mp = e1[(e1["mode"] == mode) & (e1.config == "G") & (e1.action == "MintAuthorisedWithProof")].gas_used.astype(float)
        if len(mp) and len(b):
            diff_m = boot_diff(mp, b)
            ov_m = round(100 * diff_m[0] / b.mean(), 2)
            rows.append({"mode": mode, "action": "IssuanceMerkleProof", "n_G": len(mp),
                         "n_B": len(b), "G_mean_gas_[95%CI]": fmt_ci(boot_ci(mp), 0),
                         "B_mean_gas_[95%CI]": fmt_ci(boot_ci(b), 0), "G_minus_B_[95%CI]": fmt_ci(diff_m, 0),
                         "overhead_pct": ov_m})
            th_m = H4_GAS_THRESHOLDS["IssuanceMerkleProof"]
            h4_rows.append({"mode": mode, "action": "IssuanceMerkleProof", "overhead_pct": ov_m,
                            "threshold_pct": th_m["max_overhead_pct"], "extra_gas": round(diff_m[0], 1),
                            "threshold_gas": th_m["max_extra_gas"],
                            "H4_pass": bool(ov_m <= th_m["max_overhead_pct"] and diff_m[0] <= th_m["max_extra_gas"])})
    gas = pd.DataFrame(rows).sort_values(["mode", "action"])
    save(gas, "T1_E1_gas_G_vs_B", "Gas per successful transaction, E1 normal operation; bootstrap 95% CI")
    S["E1_gas"] = gas.to_dict("records")
    if h4_rows:
        h4_df = pd.DataFrame(h4_rows)
        save(h4_df, "T1b_E1_H4_thresholds", "RQ4 / H4 pre-registered gas threshold evaluation")
        S["H4_gas_verdict"] = h4_df.to_dict("records")

    t1 = tr[tr.exp == "E1"].merge(
        runs[["run_id", "mode", "config", "scenario", "rep", "seed"]], on="run_id", validate="many_to_one"
    )
    lat = []
    for (mode, cfg), g in t1.groupby(["mode", "config"]):
        lat.append({"mode": mode, "config": cfg, "runs": int(g.run_id.nunique()), "transfers": len(g),
                    "credited_pct": round(100 * (g.final_status == "credited").mean(), 2),
                    "credit_src_depth_blocks_[95%CI]": fmt_ci(boot_ci(g.credit_src_depth), 2),
                    "pooled_median_wall_ms_debit_to_credit": round(float(g.credit_wall_ms.median()), 2)})
    x1 = ex[ex.exp == "E1"].merge(runs[["run_id", "mode", "config"]], on="run_id")
    for i, row in enumerate(lat):
        g = x1[(x1["mode"] == row["mode"]) & (x1.config == row["config"])]
        row["redemptions_settled_pct"] = round(100 * (g.final_status == "settled").mean(), 2)
        row["settle_depth_blocks_[95%CI]"] = fmt_ci(boot_ci(g.settle_depth), 2)
    lat = pd.DataFrame(lat)
    save(lat, "T2_E1_latency", "Policy-determined depth and descriptive pooled local debit-to-credit medians")
    S["E1_latency"] = lat.to_dict("records")
    paired_wall = paired_wall_time_summary(t1)
    S["E1_wall_paired_sign"] = paired_wall

    # Figure 1: gas per operation, G vs B (burn mode and lock mode side by side)
    fig, axes = plt.subplots(1, 2, figsize=(7.2, 3.1), sharey=True, layout="constrained")
    acts = ["Debit", "Credit", "Xfer", "Freeze", "Redeem", "Settle", "Issuance"]
    for ax, mode in zip(axes, ("burn", "lock")):
        gm, bm = [], []
        for act in acts:
            if act == "Issuance":
                a = e1[(e1["mode"] == mode) & (e1.config == "G") & (e1.action == "MintAuthorised")].gas_used
                b = e1[(e1["mode"] == mode) & (e1.config == "B") & (e1.action == "MintByRole")].gas_used
            else:
                a = e1[(e1["mode"] == mode) & (e1.config == "G") & (e1.action == act)].gas_used
                b = e1[(e1["mode"] == mode) & (e1.config == "B") & (e1.action == act)].gas_used
            gm.append(a.astype(float).mean() / 1000)
            bm.append(b.astype(float).mean() / 1000)
        x = np.arange(len(acts))
        ax.bar(x - 0.19, gm, 0.36, color=BLUE, label="G (all guards)", edgecolor="#fcfcfb", linewidth=1)
        ax.bar(x + 0.19, bm, 0.36, color=ORANGE, label="B (baseline)", edgecolor="#fcfcfb", linewidth=1)
        ax.set_xticks(x, acts, rotation=30, ha="right")
        ax.set_title(f"{mode}-and-mint" if mode == "burn" else "lock-and-mint", fontsize=9, loc="left", color=INK)
        ax.grid(axis="x", visible=False)
    axes[0].set_ylabel("mean gas used (thousands)")
    fig.legend(*axes[0].get_legend_handles_labels(), frameon=False, fontsize=8, loc="outside upper right", ncols=2)
    fig.suptitle("E1  Gas per successful operation (normal workload, 20 runs per cell)", x=0.02, ha="left",
                 fontsize=9.5, color=INK)
    savefig(fig, "F1_E1_gas")
    plt.close(fig)

    # ---------------- E2 replay
    r2 = runs[runs.exp == "E2"].copy()
    r2["dup"] = r2.params_d.apply(lambda p: p["dup"])
    t2 = tr[tr.exp == "E2"].groupby("run_id").amount.sum().rename("sum_amt")
    r2 = r2.join(t2, on="run_id")
    r2["predicted_excess_noG1"] = (r2.dup - 1) * r2.sum_amt
    rows = []
    for (mode, cfg, dup), g in r2.groupby(["mode", "config", "dup"], observed=True):
        acc = g.n_attack_success.sum()
        rows.append({"mode": mode, "config": cfg, "dup_factor": dup, "runs": len(g),
                     "replays_attempted": int(g.n_attack.sum()), "replays_accepted": int(acc),
                     "violating_runs": int(g.any_violation.sum()),
                     "mean_final_excess": round(g.final_excess.mean(), 1),
                     "excess_equals_(r-1)*sum(amt)": bool((g.final_excess == g.predicted_excess_noG1).all())
                     if cfg == "G-minus-G1" else ""})
    e2 = cfg_sort(pd.DataFrame(rows))
    save(e2, "T3_E2_replay", "Replays include the cross-destination replay (1 per run)")
    S["E2"] = e2.to_dict("records")

    # ---------------- E3 delay / reorder
    r3 = runs[runs.exp == "E3"].copy()
    r3["p_late"] = r3.params_d.apply(lambda p: p["p_late"])
    t3 = tr[tr.exp == "E3"].merge(r3[["run_id", "mode", "config", "p_late"]], on="run_id")
    rows = []
    for (mode, cfg, pl), g in t3.groupby(["mode", "config", "p_late"]):
        n = len(g)
        dbl = int((g.final_status == "credited+refunded").sum())
        rows.append({"mode": mode, "config": cfg, "p_late": pl, "transfers": n,
                     "credited": int((g.final_status == "credited").sum()),
                     "refunded": int((g.final_status == "refunded").sum()),
                     "credited_and_refunded": dbl, "double_claim_pct_[95%CI]": fmt_ci(wilson(dbl, n), 1, True),
                     "other": int((~g.final_status.isin(["credited", "refunded", "credited+refunded"])).sum())})
    e3 = cfg_sort(pd.DataFrame(rows))
    save(e3, "T4_E3_delay", "Transfer outcomes under delayed and reordered delivery")
    S["E3"] = e3.to_dict("records")
    # Figure 3
    fig, axes = plt.subplots(1, 2, figsize=(7.0, 3.0), sharey=True, layout="constrained")
    for ax, mode in zip(axes, ("burn", "lock")):
        for cfg, col, mk in (("G", BLUE, "o"), ("B", ORANGE, "s"), ("G-minus-G3", AQUA, "^")):
            g = e3[(e3["mode"] == mode) & (e3.config == cfg)].sort_values("p_late")
            y = g.credited_and_refunded / g.transfers * 100
            ax.plot(g.p_late, y, color=col, marker=mk, ms=9 if cfg == "G" else 5, lw=2, label=cfg,
                    zorder=2 if cfg == "G" else 3, mfc="none" if cfg == "G" else col, mew=1.5)
        ax.annotate("G and B: 0% at every p_late", (0.25, 0), xytext=(0.12, 8), fontsize=7.5, color=INK2)
        ax.set_title("burn-and-mint" if mode == "burn" else "lock-and-mint", fontsize=9, loc="left", color=INK)
    axes[0].set_ylabel("transfers credited AND refunded (%)")
    fig.supxlabel("share of messages delivered after the deadline (p_late)", fontsize=9, color=INK)
    axes[0].legend(frameon=False, fontsize=8, loc="upper left")
    fig.suptitle("E3  Double claims from late messages (8 transfers x 10 runs per point)", x=0.02, ha="left",
                 fontsize=9.5, color=INK)
    savefig(fig, "F3_E3_late_messages")
    plt.close(fig)

    # ---------------- E4 concurrency
    r4 = runs[runs.exp == "E4"].copy()
    r4["N"] = r4.params_d.apply(lambda p: p["N"])
    t4 = tr[tr.exp == "E4"].merge(r4[["run_id", "mode", "config", "N"]], on="run_id")
    c4 = steps[(steps.exp == "E4") & (steps.action == "Credit") & (steps.status == "ok")].merge(
        r4[["run_id", "mode", "config", "N"]], on="run_id")
    rows = []
    for (mode, cfg, N), g in t4.groupby(["mode", "config", "N"]):
        rr = r4[(r4["mode"] == mode) & (r4.config == cfg) & (r4.N == N)]
        cg = c4[(c4["mode"] == mode) & (c4.config == cfg) & (c4.N == N)].gas_used.astype(float)
        rows.append({"mode": mode, "config": cfg, "N": N, "transfers": len(g),
                     "credited_pct": round(100 * (g.final_status == "credited").mean(), 2),
                     "double_spend_probes": int(rr.n_attack.sum()), "probes_accepted": int(rr.n_attack_success.sum()),
                     "violating_runs": int(rr.any_violation.sum()),
                     "credit_gas_mean_[95%CI]": fmt_ci(boot_ci(cg), 0)})
    e4 = cfg_sort(pd.DataFrame(rows))
    save(e4, "T5_E4_concurrency", "Concurrent in-flight transfers delivered in random order")
    slopes = {}
    for (mode, cfg), g in c4.groupby(["mode", "config"]):
        lr = stats.linregress(g.N.astype(float), g.gas_used.astype(float))
        slopes[f"{mode}/{cfg}"] = {"slope_gas_per_extra_transfer": lr.slope, "stderr": lr.stderr, "p": lr.pvalue}
    S["E4_credit_gas_vs_N"] = slopes
    S["E4"] = e4.to_dict("records")

    # ---------------- E5 races
    r5 = runs[runs.exp == "E5"].copy()
    f5 = steps[steps.exp == "E5"].groupby("run_id").apply(
        lambda g: pd.Series({"reorg": (g.action == "reorg").any(),
                             "retry": (g.fault == "issuance-retry").any(),
                             "retry_ok": ((g.fault == "issuance-retry") & (g.status == "ok")).any(),
                             "race_second_ok": ((g.fault.astype(str).str.startswith("race")) & (g.status == "ok")).any()}),
        include_groups=False)
    r5 = r5.join(f5, on="run_id")
    x5 = ex[ex.exp == "E5"].groupby("run_id").final_status.apply(lambda s: (s == "settled_but_reorged").any())
    r5 = r5.join(x5.rename("settled_but_reorged"), on="run_id")
    c5 = ex[ex.exp == "E5"].groupby("run_id").final_status.apply(lambda s: (s == "unsettleable_rid_collision").any())
    r5 = r5.join(c5.rename("rid_collision"), on="run_id")
    rows = []
    for (mode, cfg), g in r5.groupby(["mode", "config"], observed=True):
        rows.append({"mode": mode, "config": cfg, "runs": len(g),
                     "runs_with_reorg": int(g.reorg.sum()),
                     "settled_but_reorged": int(g.settled_but_reorged.fillna(False).sum()),
                     "unsettleable_rid_collision": int(g.rid_collision.fillna(False).sum()),
                     "runs_with_retry": int(g.retry.sum()), "retry_accepted": int(g.retry_ok.sum()),
                     "race_second_op_accepted": int(g.race_second_ok.sum()),
                     "violating_runs": int(g.any_violation.sum()),
                     "violation_pct_[95%CI]": fmt_ci(wilson(int(g.any_violation.sum()), len(g)), 1, True)})
    e5 = cfg_sort(pd.DataFrame(rows))
    save(e5, "T6_E5_races", "Issuance retry, redemption-settlement race with reorg (depth 1..k), transfer-redemption race")
    S["E5"] = e5.to_dict("records")
    p5 = paired_vs(r5)
    save(p5, "T6b_E5_paired_tests", "Exact McNemar vs G, paired by (mode, rep)")
    S["E5_paired"] = p5.to_dict("records")

    # ---------------- E6 admin during settlement
    r6 = runs[runs.exp == "E6"].copy()
    r6["action"] = r6.params_d.apply(lambda p: p["action"])
    r6["timing"] = r6.params_d.apply(lambda p: p["timing"])
    st6 = tr[tr.exp == "E6"].set_index("run_id").final_status
    r6["transfer"] = r6.run_id.map(st6).fillna("not_initiated")
    rows = []
    for (act, tim, mode, cfg), g in r6.groupby(["action", "timing", "mode", "config"], observed=True):
        rows.append({"action": act, "timing": tim, "mode": mode, "config": cfg, "runs": len(g),
                     "violating_runs": int(g.any_violation.sum()),
                     "transfer_outcomes": "|".join(f"{k}:{v}" for k, v in g.transfer.value_counts().items())})
    e6 = pd.DataFrame(rows)
    save(e6, "T7_E6_admin", "Administrative actions before, during and after settlement")
    S["E6_violations"] = e6[e6.violating_runs > 0][["action", "timing", "mode", "config", "violating_runs"]].to_dict("records")
    # Freeze order on the recipient's destination balance while a transfer is in flight: are the
    # arriving units covered? (Stage 2, Lv4.) Compare the recipient's final free balance on B with
    # the amount credited.
    from harness.env import ADDRS
    own = d["ownership"]
    fr = r6[(r6.action == "freeze_recipient_dst") & (r6.timing == "in_flight")]
    rows = []
    for rid in fr.run_id:
        trow = tr[tr.run_id == rid].iloc[0]
        h = "h%d" % ADDRS.index(trow["to"])
        last = own[(own.run_id == rid) & (own.chain == "B") & (own.holder == h)].iloc[-1]
        rows.append({"run_id": rid, "credited": trow.final_status == "credited", "amount": trow.amount,
                     "free_after": last.bal_after - last.frz_after})
    fz = pd.DataFrame(rows, columns=["run_id", "credited", "amount", "free_after"])
    S["E6_freeze_recipient_inflight"] = {"runs": len(fz), "credited": int(fz.credited.sum()),
                                         "arriving_units_unfrozen": int((fz.free_after == fz.amount).sum())}

    # ---------------- E7 interruption and recovery
    r7 = runs[runs.exp == "E7"].copy()
    r7["kind"] = r7.params_d.apply(lambda p: p["kind"])
    r7["outage_x_dl"] = r7.params_d.apply(lambda p: p["outage_x_dl"])
    t7 = tr[tr.exp == "E7"].merge(r7[["run_id", "mode", "config", "kind", "outage_x_dl"]], on="run_id")
    t7["terminal_time"] = t7[["credit_time", "refund_time"]].min(axis=1)
    t7["time_to_terminal_s"] = t7.terminal_time - t7.debit_time
    n7 = steps[steps.exp == "E7"].merge(r7[["run_id", "mode", "config", "kind", "outage_x_dl"]], on="run_id")
    rec_gas = n7[n7.fault.isin(["recovery", "recovery-timeout"]) & (n7.status == "ok")]
    rows = []
    for (kind, ox, mode, cfg), g in t7.groupby(["kind", "outage_x_dl", "mode", "config"]):
        dbl = int((g.final_status == "credited+refunded").sum())
        rg = rec_gas[(rec_gas.kind == kind) & (rec_gas.outage_x_dl == ox) & (rec_gas["mode"] == mode) &
                     (rec_gas.config == cfg)]
        per_tr = rg.groupby(["run_id"]).gas_used.sum().sum() / max(1, ((g.final_status == "refunded") |
                                                                       (g.final_status == "credited+refunded")).sum())
        rows.append({"kind": kind, "outage_x_DL": ox, "mode": mode, "config": cfg, "transfers": len(g),
                     "credited": int((g.final_status == "credited").sum()),
                     "refunded": int((g.final_status == "refunded").sum()), "credited_and_refunded": dbl,
                     "double_claim_pct_[95%CI]": fmt_ci(wilson(dbl, len(g)), 1, True),
                     "median_time_to_first_terminal_s_[95%CI]": fmt_ci(boot_ci(g.time_to_terminal_s, np.median), 0),
                     "recovery_gas_per_refunded_transfer": round(per_tr, 0)})
    e7 = cfg_sort(pd.DataFrame(rows))
    save(e7, "T8_E7_recovery", "Time from debit to first terminal state (credit or refund), simulated chain seconds; DL = 600 s")
    S["E7"] = e7.to_dict("records")
    # Figure 4: time to terminal state
    fig, axes = plt.subplots(1, 4, figsize=(8.6, 3.0), sharey=True, layout="constrained")
    combos = [("relayer_outage", 0.5), ("relayer_outage", 1.5), ("relayer_outage", 3.0), ("destination_reject", 0.0)]
    for ax, (kind, ox) in zip(axes, combos):
        for i, (cfg, col) in enumerate((("G", BLUE), ("B", ORANGE), ("G-minus-G3", AQUA))):
            g = t7[(t7.kind == kind) & (t7.outage_x_dl == ox) & (t7.config == cfg)].time_to_terminal_s.dropna()
            jitter = RNG.uniform(-0.18, 0.18, len(g))
            ax.scatter(np.full(len(g), i) + jitter, g, s=8, color=col, alpha=0.45, linewidths=0)
            if len(g):
                ax.plot([i - 0.3, i + 0.3], [g.median()] * 2, color=INK, lw=1.5)
                dbl = (t7[(t7.kind == kind) & (t7.outage_x_dl == ox) & (t7.config == cfg)].final_status
                       == "credited+refunded").mean()
                if dbl > 0:
                    ax.annotate(f"{dbl:.0%} credited\nand refunded", (i, g.median()), xytext=(i - 0.9, g.median() + 260),
                                fontsize=7, color=INK2, arrowprops={"arrowstyle": "-", "color": INK2, "lw": 0.6})
        ax.set_xticks([0, 1, 2], ["G", "B", "G∖G3"])
        ax.set_title(f"outage {ox:g} x DL" if kind == "relayer_outage" else "destination rejects", fontsize=8.5,
                     loc="left", color=INK)
        ax.grid(axis="x", visible=False)
    axes[0].set_ylabel("debit to first terminal state (s)")
    fig.suptitle("E7  Recovery: time to credit or refund per transfer (both modes; bar = median; DL = 600 s)",
                 x=0.02, ha="left", fontsize=9.5, color=INK)
    savefig(fig, "F4_E7_recovery")
    plt.close(fig)

    # ---------------- E8 finality
    r8 = runs[runs.exp == "E8"].copy()
    for k in ("k", "d", "object"):
        r8[k] = r8.params_d.apply(lambda p, k=k: p[k])
    t8 = tr[tr.exp == "E8"].set_index("run_id").credit_src_depth
    x8 = ex[ex.exp == "E8"].set_index("run_id").settle_depth
    r8["action_depth"] = r8.run_id.map(t8).fillna(r8.run_id.map(x8))
    rows = []
    for (obj, cfg, k), g in r8.groupby(["object", "config", "k"], observed=True):
        viol_d = sorted(g[g.any_violation].d.unique().tolist())
        inm = g[g.d <= g.k]
        rows.append({"object": obj, "config": cfg, "k": k, "runs": len(g),
                     "action_depth_blocks": sorted(g.action_depth.dropna().unique().astype(int).tolist()),
                     "violating_depths_d": viol_d,
                     "in_model_runs(d<=k)": len(inm), "in_model_violations": int(inm.any_violation.sum()),
                     "consistent_across_modes": bool(g.groupby("d").any_violation.nunique().max() == 1)})
    e8 = cfg_sort(pd.DataFrame(rows))
    save(e8, "T9_E8_finality", "Reorganisation of depth d after the relayer/settler acted at the depth its configuration permits")
    S["E8"] = e8.to_dict("records")
    # Figure 2: heatmaps
    fig, axes = plt.subplots(2, 3, figsize=(8.6, 4.6), sharex=True, layout="constrained")
    cfgs = ["G", "B", "G-minus-G2", "G-minus-G4"]
    for i, obj in enumerate(("transfer", "redemption")):
        for j, k in enumerate((1, 3, 6)):
            M = np.zeros((len(cfgs), 9))
            for a, cfg in enumerate(cfgs):
                for dd in range(9):
                    g = r8[(r8.object == obj) & (r8.config == cfg) & (r8.k == k) & (r8.d == dd)]
                    M[a, dd] = g.any_violation.mean() if len(g) else np.nan
            heat(axes[i, j], M, cfgs if j == 0 else [""] * len(cfgs), list(range(9)), f"{obj}, k = {k}",
                 annotate=False)
            axes[i, j].axvline(k + 0.5, color=ORANGE, lw=1.5)
            if i == 1:
                axes[i, j].set_xlabel("reorganisation depth d (blocks)")
    fig.suptitle("E8  I1 outcome after a reorganisation of depth d (dark = every run violates I1, light = none; "
                 "both modes, identical).\nRight of the orange line: d > k, outside the finality assumption T2",
                 x=0.02, ha="left", fontsize=9, color=INK)
    savefig(fig, "F2_E8_finality")
    plt.close(fig)

    # ---------------- E9 issuance
    s9 = steps[(steps.exp == "E9") & (steps.intent == "attack")].merge(runs[["run_id", "mode", "config"]], on="run_id")
    p9 = s9.pivot_table(index="fault", columns="config", values="status",
                        aggfunc=lambda s: f"{(s == 'ok').sum()}/{len(s)}", observed=True)
    p9 = p9[[c for c in CONFIG_ORDER if c in p9.columns]].reset_index()
    ctrl = steps[(steps.exp == "E9") & (steps.action.isin(["MintAuthorised", "MintByRole"])) &
                 (steps.intent == "honest")].merge(runs[["run_id", "config"]], on="run_id")
    crow = {"fault": "CONTROL: authorised issuance (honest)"}
    for c in p9.columns[1:]:
        g = ctrl[ctrl.config == c]
        crow[c] = f"{(g.status == 'ok').sum()}/{len(g)}"
    p9 = pd.concat([p9, pd.DataFrame([crow])], ignore_index=True)
    save(p9, "T10_E9_issuance", "Accepted/attempted per attack type (both modes, 10 runs each)")
    S["E9"] = p9.to_dict("records")
    r9 = runs[runs.exp == "E9"]
    S["E9_excess"] = r9.groupby("config", observed=True).max_excess.describe()[["mean", "min", "max"]].to_dict("index")

    # ---------------- E10 randomised adversarial
    r10 = runs[runs.exp == "E10"].copy()
    rows = []
    for (mode, cfg), g in r10.groupby(["mode", "config"], observed=True):
        k, n = int(g.any_violation.sum()), len(g)
        row = {"mode": mode, "config": cfg, "runs": n, "violating_runs": k,
               "rate_pct_[95%CI]": fmt_ci(wilson(k, n), 1, True),
               "median_first_violation_step": g.first_violation_step.median() if k else "",
               "mean_max_excess": round(g.max_excess.mean(), 1),
               "attacks_accepted/attempted": f"{int(g.n_attack_success.sum())}/{int(g.n_attack.sum())}"}
        for inv in ("I1", "I1eq", "I2", "I3", "W3", "J", "frz_ok"):
            row[inv] = int(g.violated.fillna("").str.split("|").apply(lambda v, inv=inv: inv in v).sum())
        rows.append(row)
    e10 = cfg_sort(pd.DataFrame(rows))
    c10 = ex[ex.exp == "E10"].merge(runs[["run_id", "mode", "config"]], on="run_id")
    coll = c10[c10.final_status == "unsettleable_rid_collision"].groupby(["mode", "config"], observed=True).run_id.nunique()
    e10["runs_with_unsettleable_redemption"] = [int(coll.get((m, c), 0)) for m, c in zip(e10["mode"], e10.config)]
    pv = paired_vs(r10, keys=("mode", "rep"))
    # Holm-Bonferroni adjustment over the 8 comparisons with G
    order = pv.exact_mcnemar_p.sort_values().index
    m, run_max, adj = len(pv), 0.0, {}
    for i, ix in enumerate(order):
        run_max = max(run_max, min(1.0, (m - i) * pv.loc[ix, "exact_mcnemar_p"]))
        adj[ix] = run_max
    pv["holm_p"] = pd.Series(adj)
    save(pv, "T13_E10_paired_tests", "Exact McNemar vs G, paired by (mode, rep), both modes pooled; Holm-adjusted over 8 tests")
    S["E10_paired"] = pv.to_dict("records")
    e10 = e10.merge(pv[["config", "exact_mcnemar_p", "holm_p"]], on="config", how="left")
    save(e10, "T11_E10_random_adversarial", "Per-invariant counts are numbers of runs in which the invariant failed; "
         "McNemar p pools both modes (paired by mode and rep) against G")
    S["E10"] = e10.to_dict("records")
    acc10 = steps[(steps.exp == "E10") & (steps.intent == "attack")].merge(runs[["run_id", "config"]], on="run_id")
    t10 = acc10.pivot_table(index="fault", columns="config", values="status",
                            aggfunc=lambda s: f"{(s == 'ok').sum()}/{len(s)}", observed=True)
    t10 = t10[[c for c in CONFIG_ORDER if c in t10.columns]].reset_index()
    save(t10, "T12_E10_attack_acceptance", "Accepted/attempted per adversarial action and configuration (both modes)")
    # Figure 5
    invs = ["I1", "I1eq", "I2", "I3", "W3", "J"]
    fig, axes = plt.subplots(1, 2, figsize=(8.4, 3.6), sharey=True, layout="constrained")
    for ax, mode in zip(axes, ("burn", "lock")):
        M = np.array([[e10[(e10["mode"] == mode) & (e10.config == c)][i].iloc[0] / 20 for i in invs]
                      for c in CONFIG_ORDER])
        heat(ax, M, CONFIG_ORDER, invs, "burn-and-mint" if mode == "burn" else "lock-and-mint")
    fig.suptitle("E10  Share of randomised adversarial runs (20 per cell, 40 actions, p_adv = 0.3) in which each "
                 "invariant failed", x=0.02, ha="left", fontsize=9, color=INK)
    savefig(fig, "F5_E10_invariants")
    plt.close(fig)

    # ---------------- E11 clock skew (D4), block interval, propagation delay & finality model
    r11 = runs[runs.exp == "E11"].copy()
    if not r11.empty:
        for k in ("finality_model", "block_time_s", "net_delay_s", "skew_b", "reorg_d"):
            r11[k] = r11.params_d.apply(lambda p, k=k: p[k])
        t11 = tr[tr.exp == "E11"].merge(
            r11[["run_id", "mode", "config", "finality_model", "block_time_s", "net_delay_s", "skew_b", "reorg_d"]],
            on="run_id",
        )
        t11["terminal_time"] = t11[["credit_time", "refund_time"]].min(axis=1)
        t11["time_to_terminal_s"] = t11.terminal_time - t11.debit_time
        s11 = steps[steps.exp == "E11"].merge(
            r11[["run_id", "mode", "config", "finality_model", "block_time_s", "net_delay_s", "skew_b", "reorg_d"]],
            on="run_id",
        )
        rows11 = []
        for (fm, sk, mode, cfg), g in r11.groupby(["finality_model", "skew_b", "mode", "config"], observed=True):
            k_v, n_v = int(g.any_violation.sum()), len(g)
            inm = g[g.in_model]
            tg = t11[(t11.finality_model == fm) & (t11.skew_b == sk) & (t11["mode"] == mode) & (t11.config == cfg)]
            sg = s11[(s11.finality_model == fm) & (s11.skew_b == sk) & (s11["mode"] == mode) & (s11.config == cfg)]
            rows11.append({
                "finality_model": fm,
                "skew_b_s": int(sk),
                "mode": mode,
                "config": cfg,
                "runs": n_v,
                "in_model_runs": len(inm),
                "violating_runs": k_v,
                "in_model_violations": int(inm.any_violation.sum()),
                "rate_pct_[95%CI]": fmt_ci(wilson(k_v, n_v), 1, True),
                "credited": int((tg.final_status == "credited").sum()),
                "refunded": int((tg.final_status == "refunded").sum()),
                "credited_and_refunded": int((tg.final_status == "credited+refunded").sum()),
                "abort_reverts": int(((sg.action == "Abort") & (sg.status == "reverted")).sum()),
                "median_credit_src_depth": round(float(tg.credit_src_depth.median()), 1) if len(tg.credit_src_depth.dropna()) else "",
                "median_terminal_s_[95%CI]": fmt_ci(boot_ci(tg.time_to_terminal_s, np.median), 0),
                "mean_max_excess": round(float(g.max_excess.mean()), 1),
            })
        e11 = pd.DataFrame(rows11)
        e11["config"] = pd.Categorical(e11["config"], [c for c in ["G", "B", "G-minus-G3"] if c in set(e11["config"])], ordered=True)
        e11 = e11.sort_values(["finality_model", "skew_b_s", "mode", "config"]).reset_index(drop=True)
        save(e11, "T15_E11_network_finality",
             "E11 clock skew (D4) and finality model (k_conf vs casper_ffg); 60 runs per cell across block_time_s x net_delay_s x reorg_d x 5 reps")
        S["E11"] = e11.to_dict("records")

        rows11b = []
        for (fm, nd, rd, cfg), g in r11.groupby(["finality_model", "net_delay_s", "reorg_d", "config"], observed=True):
            k_v, n_v = int(g.any_violation.sum()), len(g)
            tg = t11[(t11.finality_model == fm) & (t11.net_delay_s == nd) & (t11.reorg_d == rd) & (t11.config == cfg)]
            rows11b.append({
                "finality_model": fm,
                "net_delay_s": int(nd),
                "reorg_d": int(rd),
                "config": cfg,
                "runs": n_v,
                "in_model_runs": int(g.in_model.sum()),
                "violating_runs": k_v,
                "rate_pct_[95%CI]": fmt_ci(wilson(k_v, n_v), 1, True),
                "credited_and_refunded": int((tg.final_status == "credited+refunded").sum()),
                "median_credit_src_depth": round(float(tg.credit_src_depth.median()), 1) if len(tg.credit_src_depth.dropna()) else "",
                "median_terminal_s": round(float(tg.time_to_terminal_s.median()), 1) if len(tg.time_to_terminal_s.dropna()) else "",
            })
        e11b = pd.DataFrame(rows11b)
        e11b["config"] = pd.Categorical(e11b["config"], [c for c in ["G", "B", "G-minus-G3"] if c in set(e11b["config"])], ordered=True)
        e11b = e11b.sort_values(["finality_model", "net_delay_s", "reorg_d", "config"]).reset_index(drop=True)
        save(e11b, "T15b_E11_by_delay_and_reorg",
             "E11 breakdown by finality_model x net_delay_s x reorg_d x config (both modes pooled)")

        pv11 = paired_vs(r11, keys=("mode", "scenario", "rep"))
        save(pv11, "T15c_E11_paired_tests", "E11 exact McNemar vs G, paired by (mode, scenario, rep)")
        S["E11_paired"] = pv11.to_dict("records")
        S["E11_summary"] = {
            "runs": int(len(r11)),
            "G_violations": int(r11[r11.config == "G"].any_violation.sum()),
            "G_in_model_violations": int(r11[(r11.config == "G") & r11.in_model].any_violation.sum()),
            "B_violations": int(r11[r11.config == "B"].any_violation.sum()),
            "G_minus_G3_violations": int(r11[r11.config == "G-minus-G3"].any_violation.sum()),
        }

        fig, (ax1, ax2) = plt.subplots(1, 2, figsize=(9.0, 3.3), layout="constrained")
        e11_cfgs = ["G", "B", "G-minus-G3"]
        cols11 = [("k_conf", -180, "k/-180"), ("k_conf", 0, "k/0"), ("k_conf", 180, "k/+180"),
                  ("casper_ffg", -180, "FFG/-180"), ("casper_ffg", 0, "FFG/0"), ("casper_ffg", 180, "FFG/+180")]
        M11 = np.array([[r11[(r11.config == cfg) & (r11.finality_model == fm) & (r11.skew_b == sk)].any_violation.mean()
                         for fm, sk, _ in cols11] for cfg in e11_cfgs], dtype=float)
        heat(ax1, M11, ["G", "B", "G∖G3"], [lbl for _, _, lbl in cols11],
             "Violation rate (finality model / skew_B s)")
        ax1.tick_params(axis="x", labelsize=7.5)

        combos11 = [("k_conf", 0, "k / d=0"), ("k_conf", 2, "k / d=2"), ("k_conf", 4, "k / d=4"),
                    ("casper_ffg", 0, "FFG / d=0"), ("casper_ffg", 2, "FFG / d=2"), ("casper_ffg", 4, "FFG / d=4")]
        offsets = {"G": -0.22, "B": 0.0, "G-minus-G3": 0.22}
        colors11 = {"G": BLUE, "B": ORANGE, "G-minus-G3": AQUA}
        labels11 = {"G": "G", "B": "B", "G-minus-G3": "G∖G3"}
        for x_i, (fm, rd, _) in enumerate(combos11):
            for cfg in e11_cfgs:
                sub = t11[(t11.finality_model == fm) & (t11.reorg_d == rd) & (t11.config == cfg)].credit_src_depth.dropna()
                if len(sub):
                    jitter = RNG.uniform(-0.07, 0.07, len(sub))
                    ax2.scatter(np.full(len(sub), x_i + offsets[cfg]) + jitter, sub,
                                s=7, alpha=0.35, color=colors11[cfg], linewidths=0,
                                label=labels11[cfg] if x_i == 0 else None)
                    ax2.plot([x_i + offsets[cfg] - 0.09, x_i + offsets[cfg] + 0.09], [sub.median()] * 2,
                             color=INK, lw=1.4)
        ax2.set_xticks(range(len(combos11)), [lbl for _, _, lbl in combos11])
        ax2.tick_params(axis="x", labelsize=7.5)
        ax2.set_ylim(2.5, 11.2)
        ax2.set_ylabel("source confirmations at Credit (blocks)")
        ax2.set_title("Confirmation depth by finality rule and reorg depth", fontsize=9, loc="left", color=INK)
        ax2.legend(frameon=False, fontsize=7.5, markerscale=1.8, ncol=3, loc="upper left")
        fig.suptitle("E11  Claim integrity and settlement timing under D4 clock skew and finality models",
                     x=0.02, ha="left", fontsize=9.5, color=INK)
        savefig(fig, "F6_E11_clock_skew_finality")
        plt.close(fig)

    # ---------------- RQ1/H1: I1 violations invisible to the bridge-balance identity J (lock mode only:
    # there J is the escrow identity monitored in [12]; in burn mode the check is only "bridge accounts
    # empty", which is not that monitor, so burn mode is excluded)
    rv = runs.copy()
    vv = rv.violated.fillna("").str.split("|")
    rv["I1v"], rv["Jv"] = vv.apply(lambda v: "I1" in v), vv.apply(lambda v: "J" in v)
    lk = rv[(rv["mode"] == "lock") & rv.I1v & rv.in_model]
    inv = lk.groupby("exp").apply(lambda g: pd.Series({"I1_violating_runs": len(g), "J_never_failed": int((~g.Jv).sum())}),
                                  include_groups=False).reset_index()
    tot = {"exp": "ALL", "I1_violating_runs": int(len(lk)), "J_never_failed": int((~lk.Jv).sum())}
    inv = pd.concat([inv, pd.DataFrame([tot])], ignore_index=True)
    inv["share_undetected_pct_[95%CI]"] = [fmt_ci(wilson(int(a), int(b)), 1, True) for a, b in
                                           zip(inv.J_never_failed, inv.I1_violating_runs)]
    save(inv, "T14_RQ1_undetected_by_J", "Lock-and-mint, in-model runs violating I1: how many never violated the "
         "bridge identity J at any step")
    S["RQ1_lock_undetected_by_J"] = tot

    # ---------------- RQ1/H1 across both modes using the bridge-flow monitor J_bridge
    if "J_bridge" in steps.columns or rv.violated.fillna("").str.contains("J_bridge").any():
        rv["Jbv"] = vv.apply(lambda v: "J_bridge" in v)
        both = rv[rv.I1v & rv.in_model]
        jb_rows = []
        for mode, grp in both.groupby("mode"):
            n_i1 = int(len(grp))
            n_sil = int((~grp.Jbv).sum())
            jb_rows.append({"mode": mode, "I1_violating_runs": n_i1, "J_bridge_silent": n_sil,
                            "share_undetected_pct_[95%CI]": fmt_ci(wilson(n_sil, n_i1), 1, True) if n_i1 else "—"})
        jb_df = pd.DataFrame(jb_rows)
        save(jb_df, "T14b_RQ1_undetected_by_J_bridge",
             "Both modes, in-model runs violating I1 undetected by the conventional bridge-flow monitor J_bridge")
        S["RQ1_both_modes_undetected_by_J_bridge"] = jb_rows

    # ---------------- RQ4 / H4: gas thresholds and modeled waits versus local timing differences
    cw = {}
    for mode in ("burn", "lock"):
        g_ms = float(t1[(t1["mode"] == mode) & (t1.config == "G")].credit_wall_ms.median())
        b_ms = float(t1[(t1["mode"] == mode) & (t1.config == "B")].credit_wall_ms.median())
        cw[mode] = {"G_med_ms": round(g_ms, 2), "B_med_ms": round(b_ms, 2),
                    "diff_ms": round(g_ms - b_ms, 2), "abs_diff_ms": round(abs(g_ms - b_ms), 2)}
    reference_mode = max(cw, key=lambda mode: cw[mode]["abs_diff_ms"])
    max_transfer_delta_ms = max(cw[reference_mode]["abs_diff_ms"], 0.1)

    lat_dom = []
    for mode, values in cw.items():
        test = paired_wall.get(mode, {})
        sign_p = test.get("exact_sign_p")
        sign_note = f'{test["pairs"]} matched runs, exact sign p={sign_p:.4f}' if sign_p is not None else "sign p unavailable"
        lat_dom.append({
            "experiment": "E1", "regime": f"pooled_transfer_wall_delta ({mode}, G vs B)",
            "source": "credit_wall_ms (Anvil)", "depth_blocks": 3.0,
            "added_latency_ms": values["abs_diff_ms"],
            "ratio_vs_transfer_delta": "1.0x (ref)" if mode == reference_mode else "",
            "notes": f'Pooled medians: G={values["G_med_ms"]} ms vs B={values["B_med_ms"]} ms. {sign_note}.',
        })
    for k_val in (1, 3, 6):
        for bt in (2, 12):
            ms = float(k_val * bt * 1000)
            note = "G & B wait k blocks on Credit; Settle waits k in G vs 0 in B"
            if k_val == 3 and bt == 2:
                note += " (baseline E1 fast chain)"
            lat_dom.append({
                "experiment": "E8" if k_val != 3 else "E1/E8",
                "regime": f"k_conf k={k_val} ({bt}s/block)",
                "source": f"sim_chain_ms ({bt}s block)",
                "depth_blocks": float(k_val),
                "added_latency_ms": ms,
                "ratio_vs_transfer_delta": f"{round(ms / max_transfer_delta_ms):,}x",
                "notes": note,
            })

    if not r11.empty:
        for fm in ("k_conf", "casper_ffg"):
            for bt in sorted(r11.block_time_s.unique()):
                sub = t11[(t11.finality_model == fm) & (t11.block_time_s == bt) & (t11.config == "G")]
                if len(sub):
                    med_d = float(sub.credit_src_depth.median())
                    fin_ms = round(med_d * float(bt) * 1000.0, 1)
                    lat_dom.append({
                        "experiment": "E11",
                        "regime": f"{fm} ({int(bt)}s/block, G median depth)",
                        "source": f"sim_chain_ms ({int(bt)}s block)",
                        "depth_blocks": round(med_d, 1),
                        "added_latency_ms": fin_ms,
                        "ratio_vs_transfer_delta": f"{round(fin_ms / max_transfer_delta_ms):,}x",
                        "notes": f"E11 D4 skew+net_delay pooled; terminal={round(float(sub.time_to_terminal_s.median()), 1)}s",
                    })

    r7_sub = runs[runs.exp == "E7"].copy()
    if len(r7_sub):
        r7_sub["kind"] = r7_sub.params_d.apply(lambda p: p["kind"])
        t7_sub = tr[tr.exp == "E7"].merge(r7_sub[["run_id", "kind", "config"]], on="run_id")
        dr = t7_sub[(t7_sub.kind == "destination_reject") & (t7_sub.config == "G")].copy()
        if len(dr):
            dr["tt_s"] = dr[["credit_time", "refund_time"]].min(axis=1) - dr["debit_time"]
            rec_ms = round(float(dr.tt_s.median()) * 1000.0, 1)
            lat_dom.append({
                "experiment": "E7",
                "regime": "destination_reject abort+refund (DL=600s)",
                "source": "sim_chain_ms",
                "depth_blocks": math.nan,
                "added_latency_ms": rec_ms,
                "ratio_vs_transfer_delta": f"{round(rec_ms / max_transfer_delta_ms):,}x",
                "notes": "Timeout DL dominates both G and B recovery",
            })

    rq4_df = pd.DataFrame(lat_dom)
    save(rq4_df, "T1c_RQ4_latency_dominance",
         "RQ4 / H4: modeled waits vs descriptive differences of pooled transfer medians. "
         "The E1 sign test uses matched run medians and excludes ties.")
    S["RQ4_latency_dominance"] = lat_dom
    S["RQ4_H4_summary"] = {
        "per_transfer_gas_all_pass": bool(all(
            r["H4_pass"] for r in h4_rows if r["action"] in ("Debit", "Credit", "Xfer", "Settle")
        )),
        "issuance_batch_passes": bool(all(
            r["H4_pass"] for r in h4_rows if r["action"] == "IssuanceBatchPerHolder"
        )),
        "issuance_merkle_passes": bool(all(
            r["H4_pass"] for r in h4_rows if r["action"] == "IssuanceMerkleProof"
        )),
        "pooled_transfer_wall_delta": cw,
        "max_transfer_delta_ms": max_transfer_delta_ms,
        "finality_dominance_k1_2s_ratio": round(2000.0 / max_transfer_delta_ms, 1),
        "finality_dominance_k3_2s_ratio": round(6000.0 / max_transfer_delta_ms, 1),
        "finality_dominance_k3_12s_ratio": round(36000.0 / max_transfer_delta_ms, 1),
        "latency_dominated_by_finality_depth": bool((2000.0 / max_transfer_delta_ms) >= 100.0),
    }

    # F7: Two-panel RQ4 / H4 summary (left: H4 gas overhead vs thresholds; right: log-scale latency dominance)
    fig, (ax1, ax2) = plt.subplots(1, 2, figsize=(9.4, 3.6), layout="constrained")
    h4_df = pd.DataFrame(h4_rows)
    op_order = ["Debit", "Credit", "Xfer", "Settle", "IssuanceBatchPerHolder", "IssuanceMerkleProof"]
    op_labels = ["Debit", "Credit", "Xfer\n(G5)", "Settle\n(G4)", "Issuance\nBatch (n=4)", "Issuance\nMerkle (G6)"]
    ov_vals, th_vals, bar_cols = [], [], []
    for op in op_order:
        sub = h4_df[h4_df.action == op]
        mx_ov = float(sub.overhead_pct.max()) if len(sub) else 0.0
        th = float(sub.threshold_pct.iloc[0]) if len(sub) else 0.0
        passed = bool(sub.H4_pass.all()) if len(sub) else True
        ov_vals.append(mx_ov)
        th_vals.append(th)
        bar_cols.append(BLUE if passed else ORANGE)
    ypos = np.arange(len(op_order))
    ax1.barh(ypos, ov_vals, height=0.56, color=bar_cols, alpha=0.9)
    for y_i, (ov, th, col) in enumerate(zip(ov_vals, th_vals, bar_cols)):
        ax1.plot([th, th], [y_i - 0.34, y_i + 0.34], color=INK, lw=1.6, ls="--")
        ax1.text(max(ov, th) + 1.8, y_i, f"{ov:+.2f}% (lim {th:.0f}%)", va="center", fontsize=7.2, color=INK)
    ax1.set_yticks(ypos, op_labels, fontsize=7.5)
    ax1.invert_yaxis()
    ax1.set_xlim(-2, 128)
    ax1.set_xlabel("Worst-case G vs B gas overhead (%)")
    ax1.set_title("Per-op gas overhead vs H4 thresholds", fontsize=9, loc="left", color=INK)

    lat_bars = [
        ("Transfer |G-B|\n(burn)", cw["burn"]["abs_diff_ms"], AQUA),
        ("Transfer |G-B|\n(lock)", cw["lock"]["abs_diff_ms"], AQUA),
        ("Finality k=1\n(2s block)", 2000.0, BLUE),
        ("Finality k=3\n(2s block)", 6000.0, BLUE),
        ("Finality k=3\n(12s block)", 36000.0, BLUE),
        ("Finality k=6\n(12s block)", 72000.0, BLUE),
        ("E7 Recovery\n(DL=600s)", 660000.0, ORANGE),
    ]
    if not r11.empty:
        sub_ffg = [r for r in lat_dom if str(r["regime"]).startswith("casper_ffg (12s")]
        if sub_ffg:
            lat_bars.insert(6, ("E11 Casper-FFG\n(12s block)", float(sub_ffg[0]["added_latency_ms"]), BLUE))
    ly = np.arange(len(lat_bars))
    lvals = [b[1] for b in lat_bars]
    lcols = [b[2] for b in lat_bars]
    ax2.barh(ly, lvals, height=0.58, color=lcols, alpha=0.9)
    ax2.set_xscale("log")
    ax2.set_xlim(0.4, 1.2e7)
    for y_i, (_, v_ms, _) in enumerate(lat_bars):
        lbl = f"{v_ms:.1f} ms" if v_ms < 100 else f"{int(round(v_ms)):,} ms"
        ax2.text(v_ms * 1.22, y_i, lbl, va="center", fontsize=7.2, color=INK)
    ax2.set_yticks(ly, [b[0] for b in lat_bars], fontsize=7.2)
    ax2.invert_yaxis()
    ax2.set_xlabel("Latency contribution (ms, log scale)")
    ax2.set_title("Modeled waits and local timing differences", fontsize=9, loc="left", color=INK)
    fig.suptitle("RQ4 / H4  Gas thresholds (E1) and modeled waits vs local medians (E1, E7, E8, E11)",
                 x=0.02, ha="left", fontsize=9.5, color=INK)
    savefig(fig, "F7_RQ4_latency_and_batch_cost")
    plt.close(fig)

    # ---------------- cross-experiment: wall time and dataset size
    S["wall_ms_per_tx_median"] = float(steps.wall_ms.dropna().median())
    S["campaign_wall_s"] = float(runs.wall_s.sum())
    (OUT / "summary.json").write_text(json.dumps(S, indent=2, default=lambda o: o if not isinstance(o, np.generic)
                                                  else o.item()))
    print(json.dumps({k: S[k] for k in ("n_runs", "n_steps", "n_transfers", "G_violating_runs_in_model",
                                         "G_runs_in_model", "G_attacks_accepted", "G_attacks")}, indent=1))


if __name__ == "__main__":
    main()
