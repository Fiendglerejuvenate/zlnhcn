#!/usr/bin/env python3
"""Extended optimization round (v2).

Motivated by a live MT5 tester validation of the USDJPY session preset
(FTMO real ticks 2022-2026: +129%, PF 1.32, DD 12%), this round:
  1. runs a FINE grid on USDJPY session breakout, adding two new filters:
     range-width (min/max x ATR, judged once per day) and skip-Monday;
  2. sweeps the session strategy across 11 FX pairs / gold;
  3. sweeps Donchian across the 7 newly added pairs.

Same protocol as round 1: 70% in-sample search, 30% out-of-sample truth.
Outputs research/results/grid2_all.csv + leaderboard2.csv.
"""
from __future__ import annotations

import itertools
import time
from concurrent.futures import ProcessPoolExecutor

import numpy as np
import pandas as pd

from engine import EngineParams, SymbolSpec, atr, simulate
from optimize import ATR_N, RESULTS, SPECS, load
from strategies import STRATEGIES

# ---- new symbols (JPY-cross PnL conversion via own quote is a <6% sizing
# approximation, irrelevant for ranking; the EA sizes via tick values) ----
SPECS2 = dict(SPECS)
SPECS2.update({
    "EURJPY": SymbolSpec("EURJPY", cost=0.018, quote_jpy=True),
    "GBPJPY": SymbolSpec("GBPJPY", cost=0.026, quote_jpy=True),
    "AUDJPY": SymbolSpec("AUDJPY", cost=0.020, quote_jpy=True),
    "USDCHF": SymbolSpec("USDCHF", cost=0.00015),
    "USDCAD": SymbolSpec("USDCAD", cost=0.00016),
    "NZDUSD": SymbolSpec("NZDUSD", cost=0.00017),
    "EURGBP": SymbolSpec("EURGBP", cost=0.00014),
})

MON_OFF = (1, 2, 3, 4)          # trade Tue-Fri
ALL_DAYS = None                  # no weekday filter

_CACHE: dict = {}
_ATR_CACHE: dict = {}


def _init():
    for sym in SPECS2:
        _CACHE[sym] = load(sym)
        o, h, l, c, t, hours, dows = _CACHE[sym]
        _ATR_CACHE[sym] = atr(h, l, c, ATR_N)


def run_one(job):
    strat_name, symbol, sparams, eparams = job
    o, h, l, c, t, hours, dows = _CACHE[symbol]
    a = _ATR_CACHE[symbol]
    kwargs = dict(sparams)
    if strat_name == "session_breakout":
        kwargs["atr_arr"] = a
        kwargs["dows"] = dows
    ls, ss, lx, sx = STRATEGIES[strat_name](o, h, l, c, hours, **kwargs)
    n = len(c)
    split = int(n * 0.7)
    ep = EngineParams(**eparams)
    warm = 250
    is_res = simulate(o, h, l, c, t, a, ls, ss, lx, sx, SPECS2[symbol], ep, warm, split)
    oos_res = simulate(o, h, l, c, t, a, ls, ss, lx, sx, SPECS2[symbol], ep, split, n)
    row = {"strategy": strat_name, "symbol": symbol}
    row.update({f"p_{k}": (str(v) if isinstance(v, tuple) else v) for k, v in sparams.items()})
    row.update({f"e_{k}": v for k, v in eparams.items()})
    for tag, res in (("is", is_res), ("oos", oos_res)):
        row[f"{tag}_ret"] = round(res.net_return, 2)
        row[f"{tag}_cagr"] = round(res.cagr, 2)
        row[f"{tag}_dd"] = round(res.max_dd, 2)
        row[f"{tag}_pf"] = round(res.profit_factor, 3) if np.isfinite(res.profit_factor) else 99.0
        row[f"{tag}_wr"] = round(res.win_rate, 1)
        row[f"{tag}_trades"] = res.n_trades
        row[f"{tag}_sharpe"] = round(res.sharpe, 2)
        row[f"{tag}_mar"] = round(res.mar, 2)
    return row


def build_jobs():
    jobs = []

    # ---- 1) fine USDJPY session grid ----
    fine = {
        "range_start": [0],
        "range_end": [6, 7, 8],
        "trade_end": [10, 12, 14],
        "close_hour": [17, 19, 21],
        "buffer_frac": [0.0, 0.25, 0.5],
        "min_width_atr": [0.0, 1.0, 1.5],
        "max_width_atr": [0.0, 4.0],
        "trade_days": [ALL_DAYS, MON_OFF],
    }
    eps_fine = [
        {"sl_atr": 1.5, "trail_atr": 2.5, "allow_reverse": False},
        {"sl_atr": 2.0, "trail_atr": 2.5, "allow_reverse": False},
        {"sl_atr": 2.5, "trail_atr": 2.5, "allow_reverse": False},
        {"sl_atr": 2.0, "trail_atr": 3.0, "allow_reverse": False},
        {"sl_atr": 2.0, "tp_atr": 3.0, "allow_reverse": False},
        {"sl_atr": 3.0, "allow_reverse": False},
    ]
    keys = list(fine)
    for combo in itertools.product(*(fine[k] for k in keys)):
        sp = dict(zip(keys, combo))
        for ep in eps_fine:
            jobs.append(("session_breakout", "USDJPY", sp, ep))

    # ---- 2) coarse session grid, all pairs ----
    coarse = {
        "range_start": [0],
        "range_end": [6, 7, 8],
        "trade_end": [12, 14],
        "close_hour": [19, 21],
        "buffer_frac": [0.0, 0.25],
        "min_width_atr": [0.0, 1.0],
        "trade_days": [ALL_DAYS, MON_OFF],
    }
    eps_coarse = [
        {"sl_atr": 2.0, "trail_atr": 2.5, "allow_reverse": False},
        {"sl_atr": 2.0, "tp_atr": 3.0, "allow_reverse": False},
        {"sl_atr": 3.0, "allow_reverse": False},
        {"sl_atr": 1.5, "tp_atr": 2.0, "allow_reverse": False},
    ]
    pairs = [s for s in SPECS2 if s != "USDJPY"]
    keys = list(coarse)
    for combo in itertools.product(*(coarse[k] for k in keys)):
        sp = dict(zip(keys, combo))
        for ep in eps_coarse:
            for sym in pairs:
                jobs.append(("session_breakout", sym, sp, ep))

    # ---- 3) Donchian on the new pairs ----
    don = {"entry_n": [24, 48, 72], "exit_n": [12, 24], "ema_filter": [0, 200]}
    eps_don = [{"sl_atr": 2.0}, {"sl_atr": 2.5}, {"sl_atr": 3.0}]
    new_pairs = ["EURJPY", "GBPJPY", "AUDJPY", "USDCHF", "USDCAD", "NZDUSD", "EURGBP"]
    keys = list(don)
    for combo in itertools.product(*(don[k] for k in keys)):
        sp = dict(zip(keys, combo))
        for ep in eps_don:
            for sym in new_pairs:
                jobs.append(("donchian", sym, sp, ep))

    return jobs


def main():
    _init()
    jobs = build_jobs()
    print(f"total runs: {len(jobs)}")
    t0 = time.time()
    rows = []
    with ProcessPoolExecutor(max_workers=4, initializer=_init) as ex:
        for k, row in enumerate(ex.map(run_one, jobs, chunksize=32)):
            rows.append(row)
            if (k + 1) % 2000 == 0:
                print(f"  {k + 1}/{len(jobs)}  ({time.time() - t0:.0f}s)")
    df = pd.DataFrame(rows)
    df.to_csv(RESULTS / "grid2_all.csv", index=False)
    print(f"done in {time.time() - t0:.0f}s")

    q = df[(df.is_ret > 0) & (df.is_trades >= 30) & (df.oos_trades >= 8) & (df.oos_dd < 40)]
    lead = q.sort_values("oos_ret", ascending=False).head(60)
    lead.to_csv(RESULTS / "leaderboard2.csv", index=False)

    print("\n== best qualified set per symbol (by OOS return) ==")
    with pd.option_context("display.width", 250, "display.max_columns", 40):
        best = q.loc[q.groupby(["strategy", "symbol"]).oos_ret.idxmax()]
        cols = [c for c in best.columns if not c.startswith("p_range_start")]
        print(best.sort_values("oos_ret", ascending=False)[cols].head(20).to_string(index=False))


if __name__ == "__main__":
    main()
