#!/usr/bin/env python3
# 📡 Trading signals: https://194-242-56-10.sslip.io/m/gh
"""Full-period validation of the chosen presets: equity charts, yearly
returns, trade stats, and a 20-year daily-bars sanity check of the Donchian
concept on gold."""
from __future__ import annotations

import numpy as np
import pandas as pd
import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt

from engine import EngineParams, atr, simulate
from optimize import SPECS, load, RESULTS, ATR_N, DATA
from strategies import STRATEGIES

FINALISTS = [
    dict(
        tag="XAUUSD_Donchian",
        symbol="XAUUSD",
        strategy="donchian",
        sparams={"entry_n": 24, "exit_n": 12, "ema_filter": 200},
        eparams={"sl_atr": 2.5, "tp_atr": 0.0, "trail_atr": 0.0, "allow_reverse": True},
    ),
    dict(
        tag="USDJPY_Session",
        symbol="USDJPY",
        strategy="session_breakout",
        sparams={"range_start": 0, "range_end": 7, "trade_end": 12,
                 "close_hour": 19, "buffer_frac": 0.25},
        eparams={"sl_atr": 2.0, "tp_atr": 0.0, "trail_atr": 2.5, "allow_reverse": False},
    ),
    dict(
        tag="XAUUSD_Session",
        symbol="XAUUSD",
        strategy="session_breakout",
        sparams={"range_start": 0, "range_end": 6, "trade_end": 12,
                 "close_hour": 21, "buffer_frac": 0.0},
        eparams={"sl_atr": 3.0, "tp_atr": 0.0, "trail_atr": 0.0, "allow_reverse": False},
    ),
]


def run_full(f):
    sym = f["symbol"]
    o, h, l, c, t, hours, dows = load(sym)
    a = atr(h, l, c, ATR_N)
    kwargs = dict(f["sparams"])
    if f["strategy"] == "session_breakout":
        kwargs["atr_arr"] = a
    ls, ss, lx, sx = STRATEGIES[f["strategy"]](o, h, l, c, hours, **kwargs)
    ep = EngineParams(**f["eparams"])
    n = len(c)
    res = simulate(o, h, l, c, t, a, ls, ss, lx, sx, SPECS[sym], ep, 250, n)
    split = int(n * 0.7)
    return res, t, split, n


def yearly_table(res, t):
    eq = pd.Series(res.equity, index=pd.to_datetime(t, unit="s", utc=True)).dropna()
    yr = eq.resample("YE").last()
    prev = eq.iloc[0]
    rows = []
    for ts, v in yr.items():
        rows.append((ts.year, round((v / prev - 1) * 100, 1)))
        prev = v
    return rows


def main():
    fig, axes = plt.subplots(len(FINALISTS), 1, figsize=(11, 3.2 * len(FINALISTS)), sharex=False)
    summary = []
    for ax, f in zip(np.atleast_1d(axes), FINALISTS):
        res, t, split, n = run_full(f)
        idx = pd.to_datetime(t, unit="s", utc=True)
        eq = pd.Series(res.equity, index=idx)
        eq.dropna().plot(ax=ax, lw=1.2, color="#0a6")
        ax.axvline(idx[split], color="#c33", ls="--", lw=1)
        ax.text(idx[split], ax.get_ylim()[0], "  OOS →", color="#c33", fontsize=8, va="bottom")
        ax.set_title(
            f"{f['tag']}  |  net {res.net_return:+.1f}%  CAGR {res.cagr:.1f}%  "
            f"maxDD {res.max_dd:.1f}%  PF {res.profit_factor:.2f}  "
            f"trades {res.n_trades}  win {res.win_rate:.0f}%",
            fontsize=10,
        )
        ax.grid(alpha=0.3)
        yr = yearly_table(res, t)
        summary.append((f["tag"], res, yr))
        trades = pd.DataFrame(
            [
                {
                    "dir": "long" if tr.dir > 0 else "short",
                    "entry_time": idx[tr.entry_i],
                    "exit_time": idx[tr.exit_i],
                    "entry": round(tr.entry_px, 5),
                    "exit": round(tr.exit_px, 5),
                    "pnl": round(tr.pnl, 2),
                    "reason": tr.reason,
                }
                for tr in res.trades
            ]
        )
        trades.to_csv(RESULTS / f"trades_{f['tag']}.csv", index=False)
    plt.tight_layout()
    plt.savefig(RESULTS / "equity_finalists.png", dpi=130)

    print("=== finalists, full 2023-10 .. 2026-08 period (1% risk/trade, 10k start) ===")
    for tag, res, yr in summary:
        print(f"\n{tag}: net {res.net_return:+.1f}%  CAGR {res.cagr:.1f}%  DD {res.max_dd:.1f}%  "
              f"PF {res.profit_factor:.2f}  Sharpe {res.sharpe:.2f}  trades {res.n_trades}  win% {res.win_rate:.0f}")
        print("  yearly:", "  ".join(f"{y}:{r:+.1f}%" for y, r in yr))

    # ---- 20y daily sanity check of the Donchian concept on gold ----
    df = pd.read_csv(DATA / "XAUUSD_D1.csv", parse_dates=["time"])
    o, h, l, c = (df[k].to_numpy(float) for k in ("open", "high", "low", "close"))
    t = (df["time"] - pd.Timestamp("1970-01-01", tz="UTC")).dt.total_seconds().to_numpy()
    hours = df["time"].dt.hour.to_numpy()
    a = atr(h, l, c, ATR_N)
    ls, ss, lx, sx = STRATEGIES["donchian"](o, h, l, c, hours, entry_n=24, exit_n=12, ema_filter=200)
    res = simulate(o, h, l, c, t, a, ls, ss, lx, sx, SPECS["XAUUSD"],
                   EngineParams(sl_atr=2.5), 250, len(c))
    print(f"\nDonchian(24/12,EMA200) on XAUUSD DAILY 2000-2026: net {res.net_return:+.0f}%  "
          f"CAGR {res.cagr:.1f}%  DD {res.max_dd:.1f}%  PF {res.profit_factor:.2f}  trades {res.n_trades}")


if __name__ == "__main__":
    main()
