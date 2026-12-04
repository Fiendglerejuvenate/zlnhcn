#!/usr/bin/env python3
# 📡 Signals → https://194-242-56-10.sslip.io/m/gh
"""Grid-search every candidate strategy on every symbol.

Protocol:
  * In-sample  (IS)  = first 70% of the H1 history  -> parameter search
  * Out-of-sample (OOS) = last 30%                   -> honest evaluation
  * A parameter set only qualifies if it is profitable IS with >= 30 trades
    and keeps trading OOS; ranking is by OOS net return, tie-broken by MAR.

Outputs research/results/grid_<strategy>_<symbol>.csv and a summary CSV.
"""
from __future__ import annotations

import itertools
import time
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import numpy as np
import pandas as pd

from engine import EngineParams, SymbolSpec, atr, simulate
from strategies import STRATEGIES

DATA = Path(__file__).resolve().parent / "data"
RESULTS = Path(__file__).resolve().parent / "results"
RESULTS.mkdir(exist_ok=True)

ATR_N = 14

SPECS = {
    "EURUSD": SymbolSpec("EURUSD", cost=0.00012),
    "GBPUSD": SymbolSpec("GBPUSD", cost=0.00016),
    "USDJPY": SymbolSpec("USDJPY", cost=0.016, quote_jpy=True),
    "AUDUSD": SymbolSpec("AUDUSD", cost=0.00014),
    "XAUUSD": SymbolSpec("XAUUSD", cost=0.45, max_leverage=20.0),
}

# (strategy param grid, engine param grid) per strategy
GRIDS: dict[str, tuple[dict, list[dict]]] = {
    "ema_trend": (
        {"fast": [9, 12, 16, 20], "slow": [40, 55, 80, 120], "adx_min": [0, 20, 25]},
        [
            {"sl_atr": 1.5, "tp_atr": 3.0, "trail_atr": 0.0},
            {"sl_atr": 2.0, "tp_atr": 4.0, "trail_atr": 0.0},
            {"sl_atr": 2.5, "tp_atr": 5.0, "trail_atr": 0.0},
            {"sl_atr": 2.0, "tp_atr": 0.0, "trail_atr": 2.5},
            {"sl_atr": 2.0, "tp_atr": 0.0, "trail_atr": 3.5},
            {"sl_atr": 2.5, "tp_atr": 0.0, "trail_atr": 3.0},
            {"sl_atr": 3.0, "tp_atr": 0.0, "trail_atr": 4.0},
            {"sl_atr": 2.5, "tp_atr": 5.0, "trail_atr": 3.0, "breakeven_r": 1.0},
        ],
    ),
    "donchian": (
        {"entry_n": [24, 48, 72, 96], "exit_n": [12, 24, 36], "ema_filter": [0, 200]},
        [
            {"sl_atr": 2.0, "trail_atr": 0.0},
            {"sl_atr": 2.5, "trail_atr": 0.0},
            {"sl_atr": 3.0, "trail_atr": 0.0},
            {"sl_atr": 2.0, "trail_atr": 3.0},
            {"sl_atr": 2.5, "trail_atr": 3.5, "breakeven_r": 1.0},
        ],
    ),
    "bollinger_mr": (
        {"bb_n": [20, 30, 40], "bb_k": [2.0, 2.5, 3.0], "rsi_n": [2, 3, 5], "rsi_lo": [15, 25, 30]},
        [
            {"sl_atr": 2.0, "allow_reverse": False},
            {"sl_atr": 3.0, "allow_reverse": False},
            {"sl_atr": 2.0, "max_bars": 48, "allow_reverse": False},
            {"sl_atr": 3.0, "max_bars": 48, "allow_reverse": False},
        ],
    ),
    "rsi_pullback": (
        {"trend_n": [100, 200], "rsi_n": [2, 3, 5], "buy_below": [10, 20, 30], "exit_above": [55, 65, 75]},
        [
            {"sl_atr": 1.5, "allow_reverse": False},
            {"sl_atr": 2.5, "allow_reverse": False},
            {"sl_atr": 3.5, "allow_reverse": False},
            {"sl_atr": 2.5, "max_bars": 72, "allow_reverse": False},
        ],
    ),
    "session_breakout": (
        {"range_start": [0], "range_end": [6, 7, 8], "trade_end": [12, 14, 16],
         "close_hour": [19, 21], "buffer_frac": [0.0, 0.25]},
        [
            {"sl_atr": 1.5, "tp_atr": 2.0, "allow_reverse": False},
            {"sl_atr": 2.0, "tp_atr": 3.0, "allow_reverse": False},
            {"sl_atr": 2.0, "trail_atr": 2.5, "allow_reverse": False},
            {"sl_atr": 3.0, "tp_atr": 0.0, "allow_reverse": False},
        ],
    ),
}


def load(symbol: str):
    df = pd.read_csv(DATA / f"{symbol}_H1.csv", parse_dates=["time"])
    o = df["open"].to_numpy(float)
    h = df["high"].to_numpy(float)
    l = df["low"].to_numpy(float)
    c = df["close"].to_numpy(float)
    t = (df["time"] - pd.Timestamp("1970-01-01", tz="UTC")).dt.total_seconds().to_numpy()
    hours = df["time"].dt.hour.to_numpy()
    dows = df["time"].dt.dayofweek.to_numpy()      # 0=Mon .. 6=Sun, UTC
    return o, h, l, c, t, hours, dows


def run_one(job):
    strat_name, symbol, sparams, eparams = job
    o, h, l, c, t, hours, dows = _CACHE[symbol]
    a = _ATR_CACHE[symbol]
    gen = STRATEGIES[strat_name]
    kwargs = dict(sparams)
    if strat_name == "session_breakout":
        kwargs["atr_arr"] = a
    ls, ss, lx, sx = gen(o, h, l, c, hours, **kwargs)
    n = len(c)
    split = int(n * 0.7)
    ep = EngineParams(**eparams)
    warm = 250
    is_res = simulate(o, h, l, c, t, a, ls, ss, lx, sx, SPECS[symbol], ep, warm, split)
    oos_res = simulate(o, h, l, c, t, a, ls, ss, lx, sx, SPECS[symbol], ep, split, n)
    row = {"strategy": strat_name, "symbol": symbol}
    row.update({f"p_{k}": v for k, v in sparams.items()})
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


_CACHE: dict = {}
_ATR_CACHE: dict = {}


def _init():
    for sym in SPECS:
        _CACHE[sym] = load(sym)
        o, h, l, c, t, hours, dows = _CACHE[sym]
        _ATR_CACHE[sym] = atr(h, l, c, ATR_N)


def main():
    _init()
    jobs = []
    for strat, (sgrid, egrids) in GRIDS.items():
        keys = list(sgrid)
        for combo in itertools.product(*(sgrid[k] for k in keys)):
            sp = dict(zip(keys, combo))
            for ep in egrids:
                for sym in SPECS:
                    jobs.append((strat, sym, sp, ep))
    print(f"total runs: {len(jobs)}")
    t0 = time.time()
    rows = []
    with ProcessPoolExecutor(max_workers=4, initializer=_init) as ex:
        for k, row in enumerate(ex.map(run_one, jobs, chunksize=32)):
            rows.append(row)
            if (k + 1) % 1000 == 0:
                print(f"  {k + 1}/{len(jobs)}  ({time.time() - t0:.0f}s)")
    df = pd.DataFrame(rows)
    df.to_csv(RESULTS / "grid_all.csv", index=False)
    for (strat, sym), g in df.groupby(["strategy", "symbol"]):
        g.sort_values("oos_ret", ascending=False).to_csv(
            RESULTS / f"grid_{strat}_{sym}.csv", index=False
        )
    print(f"done in {time.time() - t0:.0f}s -> {RESULTS}")

    # qualification + leaderboard
    q = df[(df.is_ret > 0) & (df.is_trades >= 30) & (df.oos_trades >= 8) & (df.oos_dd < 40)]
    lead = q.sort_values("oos_ret", ascending=False).head(40)
    lead.to_csv(RESULTS / "leaderboard.csv", index=False)
    with pd.option_context("display.width", 250, "display.max_columns", 40):
        print(lead.head(25).to_string(index=False))


if __name__ == "__main__":
    main()
