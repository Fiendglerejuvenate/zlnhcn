#!/usr/bin/env python3
"""Round 3.

Part B - squeeze the USDJPY V2 Momentum set further: ATR period, SL/trail
         micro-tuning, break-even, TP+trail combos, buffer, range start and
         weekday variations. Same 70/30 IS/OOS protocol.

Part C - martingale/recovery layer on top of the two USDJPY bases
         (Momentum, Guarded):
           MULT    classic loss-multiplier martingale (mult^consecutive)
           TARGET  recovery sizing (risk += cumLoss / targetR)
           REENTRY same-day re-entry after an SL loss, multiplied
         plus a 1000-shuffle Monte-Carlo stress of every MULT/TARGET config
         re-applying the sizing rule to reshuffled base trade sequences to
         estimate tail risk (P95 drawdown, P(DD>30%), P(DD>50%)).

Outputs: results/grid3_partB.csv, results/recovery_grid.csv,
         results/recovery_stress.csv
"""
from __future__ import annotations

import itertools
import time
from concurrent.futures import ProcessPoolExecutor

import numpy as np
import pandas as pd

from engine import EngineParams, atr, simulate
from optimize import RESULTS, load
from optimize2 import SPECS2
from strategies import STRATEGIES

SYM = "USDJPY"

MOMENTUM_S = {"range_start": 0, "range_end": 7, "trade_end": 12, "close_hour": 19,
              "buffer_frac": 0.0, "trade_days": (1, 2, 3, 4)}
MOMENTUM_E = {"sl_atr": 1.5, "trail_atr": 2.5, "allow_reverse": False}
GUARDED_S = {"range_start": 0, "range_end": 7, "trade_end": 12, "close_hour": 19,
             "buffer_frac": 0.25, "max_width_atr": 4.0, "trade_days": (1, 2, 3, 4)}
GUARDED_E = {"sl_atr": 2.0, "trail_atr": 2.5, "allow_reverse": False}

_DATA = None
_ATRS: dict = {}


def _init():
    global _DATA
    _DATA = load(SYM)


def _atr_for(n):
    if n not in _ATRS:
        o, h, l, c, t, hours, dows = _DATA
        _ATRS[n] = atr(h, l, c, n)
    return _ATRS[n]


def run_one(job):
    kind, sparams, eparams, atr_n = job
    o, h, l, c, t, hours, dows = _DATA
    a = _atr_for(atr_n)
    kwargs = dict(sparams)
    kwargs["atr_arr"] = a
    kwargs["dows"] = dows
    ls, ss, lx, sx = STRATEGIES["session_breakout"](o, h, l, c, hours, **kwargs)
    n = len(c)
    split = int(n * 0.7)
    ep = EngineParams(**eparams)
    row = {"kind": kind, "atr_n": atr_n}
    row.update({f"p_{k}": (str(v) if isinstance(v, tuple) else v) for k, v in sparams.items()})
    row.update({f"e_{k}": v for k, v in eparams.items()})
    segs = [("is", 250, split), ("oos", split, n), ("full", 250, n)]
    for tag, a0, b0 in segs:
        res = simulate(o, h, l, c, t, a, ls, ss, lx, sx, SPECS2[SYM], ep, a0, b0)
        row[f"{tag}_ret"] = round(res.net_return, 2)
        row[f"{tag}_dd"] = round(res.max_dd, 2)
        row[f"{tag}_pf"] = round(res.profit_factor, 3) if np.isfinite(res.profit_factor) else 99.0
        row[f"{tag}_trades"] = res.n_trades
        row[f"{tag}_halted"] = res.halted
        row[f"{tag}_maxrisk"] = round(res.max_risk_used, 2)
        row[f"{tag}_maxconsec"] = res.max_consec_losses
    return row


def jobs_part_b():
    grid = {
        "atr_n": [10, 14, 20],
        "sl": [1.25, 1.5, 1.75, 2.0],
        "trail": [2.0, 2.5, 3.0],
        "be": [0.0, 1.0],
        "tp": [0.0, 4.0],
        "buf": [0.0, 0.1],
        "days": [None, (1, 2, 3, 4), (1, 2, 3)],
        "rstart": [0, 2],
    }
    jobs = []
    keys = list(grid)
    for combo in itertools.product(*(grid[k] for k in keys)):
        g = dict(zip(keys, combo))
        sp = dict(MOMENTUM_S)
        sp["buffer_frac"] = g["buf"]
        sp["range_start"] = g["rstart"]
        if g["days"] is None:
            sp.pop("trade_days", None)
        else:
            sp["trade_days"] = g["days"]
        ep = {"sl_atr": g["sl"], "trail_atr": g["trail"], "tp_atr": g["tp"],
              "breakeven_r": g["be"], "allow_reverse": False}
        jobs.append(("partB", sp, ep, g["atr_n"]))
    return jobs


def jobs_part_c():
    jobs = []
    bases = [("Momentum", MOMENTUM_S, MOMENTUM_E), ("Guarded", GUARDED_S, GUARDED_E)]
    for bname, bs, be in bases:
        # reference
        jobs.append((f"base:{bname}", bs, dict(be), 14))
        # classic multiplier martingale
        for mult, steps, cap in itertools.product([1.3, 1.5, 2.0], [2, 3, 4], [3.0, 5.0]):
            ep = dict(be, mart_mult=mult, mart_steps=steps, max_risk_pct=cap)
            jobs.append((f"mult:{bname}:m{mult}:s{steps}:c{cap}", bs, ep, 14))
        # recovery-target sizing
        for tr, cap in itertools.product([1.5, 2.0, 3.0], [3.0, 5.0]):
            ep = dict(be, recovery_target_r=tr, max_risk_pct=cap)
            jobs.append((f"target:{bname}:r{tr}:c{cap}", bs, ep, 14))
        # same-day re-entry after SL
        for rmax, rmult in itertools.product([1, 2], [1.0, 1.5, 2.0]):
            ep = dict(be, reentry_max=rmax, reentry_mult=rmult,
                      session_close_hour=19, max_risk_pct=5.0)
            jobs.append((f"reentry:{bname}:n{rmax}:m{rmult}", bs, ep, 14))
    return jobs


# ---------------- Monte-Carlo stress for MULT/TARGET sizing rules ----------
def base_r_multiples(sp, ep):
    o, h, l, c, t, hours, dows = _DATA
    a = _atr_for(14)
    kwargs = dict(sp, atr_arr=a, dows=dows)
    ls, ss, lx, sx = STRATEGIES["session_breakout"](o, h, l, c, hours, **kwargs)
    res = simulate(o, h, l, c, t, a, ls, ss, lx, sx, SPECS2[SYM],
                   EngineParams(**ep), 250, len(c))
    eq = 10_000.0
    rs = []
    for tr in res.trades:
        rs.append(tr.pnl / (eq * 0.01))
        eq += tr.pnl
    return np.array(rs)


def mc_stress(rs, rule, n_shuffles=1000, seed=7):
    rng = np.random.default_rng(seed)
    finals, dds = [], []
    for _ in range(n_shuffles):
        seq = rng.permutation(rs)
        eq = 1.0
        peak = 1.0
        maxdd = 0.0
        consec = 0
        cum_loss = 0.0
        for r in seq:
            risk = rule(consec, cum_loss, eq)
            pnl = eq * risk / 100.0 * r
            eq += pnl
            if eq <= 0:
                eq = 0.0
                maxdd = 1.0
                break
            if pnl < 0:
                consec += 1
                cum_loss += -pnl
            else:
                consec = 0
                cum_loss = max(0.0, cum_loss - pnl)
            peak = max(peak, eq)
            maxdd = max(maxdd, (peak - eq) / peak)
        finals.append(eq - 1.0)
        dds.append(maxdd)
    finals = np.array(finals)
    dds = np.array(dds)
    return {
        "med_ret": np.median(finals) * 100,
        "med_dd": np.median(dds) * 100,
        "p95_dd": np.percentile(dds, 95) * 100,
        "p_dd_gt30": (dds > 0.30).mean() * 100,
        "p_dd_gt50": (dds > 0.50).mean() * 100,
    }


def stress_all():
    rs = base_r_multiples(MOMENTUM_S, MOMENTUM_E)
    rows = []
    rows.append({"config": "base:Momentum(1%)",
                 **mc_stress(rs, lambda cl, cum, eq: 1.0)})
    for mult, steps, cap in itertools.product([1.3, 1.5, 2.0], [2, 3, 4], [3.0, 5.0]):
        rule = (lambda m, s, cp: lambda cl, cum, eq:
                min(1.0 * m ** min(cl, s), cp))(mult, steps, cap)
        rows.append({"config": f"mult m{mult} s{steps} cap{cap}",
                     **mc_stress(rs, rule)})
    for tr, cap in itertools.product([1.5, 2.0, 3.0], [3.0, 5.0]):
        rule = (lambda t_, cp: lambda cl, cum, eq:
                min(1.0 + (cum / eq) * 100.0 / t_, cp))(tr, cap)
        rows.append({"config": f"target r{tr} cap{cap}",
                     **mc_stress(rs, rule)})
    df = pd.DataFrame(rows).round(1)
    df.to_csv(RESULTS / "recovery_stress.csv", index=False)
    return df


def main():
    _init()
    t0 = time.time()

    jb = jobs_part_b()
    print(f"Part B runs: {len(jb)}")
    rows = []
    with ProcessPoolExecutor(max_workers=4, initializer=_init) as ex:
        for row in ex.map(run_one, jb, chunksize=16):
            rows.append(row)
    dfb = pd.DataFrame(rows)
    dfb.to_csv(RESULTS / "grid3_partB.csv", index=False)
    print(f"  done ({time.time() - t0:.0f}s)")

    dfb["worst"] = dfb[["is_ret", "oos_ret"]].min(axis=1)
    q = dfb[(dfb.is_trades >= 60) & (dfb.oos_trades >= 25)]
    cols = ["atr_n", "e_sl_atr", "e_trail_atr", "e_tp_atr", "e_breakeven_r",
            "p_buffer_frac", "p_trade_days", "p_range_start",
            "is_ret", "is_dd", "oos_ret", "oos_dd", "full_ret", "full_dd", "worst"]
    print("\n== Part B top by worst-period return ==")
    with pd.option_context("display.width", 240, "display.max_columns", 40):
        print(q.sort_values("worst", ascending=False)[cols].head(14).to_string(index=False))

    jc = jobs_part_c()
    print(f"\nPart C runs: {len(jc)}")
    rows = []
    for job in jc:                      # cheap, run serially
        rows.append(run_one(job))
    dfc = pd.DataFrame(rows)
    dfc.to_csv(RESULTS / "recovery_grid.csv", index=False)
    cols_c = ["kind", "full_ret", "full_dd", "full_pf", "full_trades",
              "full_maxrisk", "full_maxconsec", "is_ret", "oos_ret", "oos_dd"]
    print("\n== Part C recovery configs (full period) ==")
    with pd.option_context("display.width", 200):
        print(dfc.sort_values("full_ret", ascending=False)[cols_c].head(30).to_string(index=False))

    print("\n== Monte-Carlo stress (1000 shuffles of the Momentum base) ==")
    dfs = stress_all()
    with pd.option_context("display.width", 200):
        print(dfs.to_string(index=False))
    print(f"\nall done in {time.time() - t0:.0f}s")


if __name__ == "__main__":
    main()
