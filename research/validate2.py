#!/usr/bin/env python3
# 📡 Trading signals: https://194-242-56-10.sslip.io/m/gh
"""Full-period validation of the round-2 USDJPY variants."""
from __future__ import annotations

import numpy as np
import pandas as pd
import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt

from engine import EngineParams, atr, simulate
from optimize import ATR_N, RESULTS, load
from optimize2 import SPECS2
from strategies import STRATEGIES

VARIANTS = [
    dict(tag="USDJPY_Session_v1 (shipped)",
         sparams={"range_start": 0, "range_end": 7, "trade_end": 12, "close_hour": 19,
                  "buffer_frac": 0.25},
         eparams={"sl_atr": 2.0, "trail_atr": 2.5, "allow_reverse": False}),
    dict(tag="USDJPY_Session_v2_Momentum",
         sparams={"range_start": 0, "range_end": 7, "trade_end": 12, "close_hour": 19,
                  "buffer_frac": 0.0, "trade_days": (1, 2, 3, 4)},
         eparams={"sl_atr": 1.5, "trail_atr": 2.5, "allow_reverse": False}),
    dict(tag="USDJPY_Session_v2_Guarded",
         sparams={"range_start": 0, "range_end": 7, "trade_end": 12, "close_hour": 19,
                  "buffer_frac": 0.25, "max_width_atr": 4.0, "trade_days": (1, 2, 3, 4)},
         eparams={"sl_atr": 2.0, "trail_atr": 2.5, "allow_reverse": False}),
]


def main():
    o, h, l, c, t, hours, dows = load("USDJPY")
    a = atr(h, l, c, ATR_N)
    n = len(c)
    split = int(n * 0.7)
    idx = pd.to_datetime(t, unit="s", utc=True)

    fig, axes = plt.subplots(len(VARIANTS), 1, figsize=(11, 3.0 * len(VARIANTS)))
    for ax, v in zip(np.atleast_1d(axes), VARIANTS):
        kw = dict(v["sparams"], atr_arr=a, dows=dows)
        ls, ss, lx, sx = STRATEGIES["session_breakout"](o, h, l, c, hours, **kw)
        res = simulate(o, h, l, c, t, a, ls, ss, lx, sx, SPECS2["USDJPY"],
                       EngineParams(**v["eparams"]), 250, n)
        eq = pd.Series(res.equity, index=idx).dropna()
        eq.plot(ax=ax, lw=1.2, color="#0a6")
        ax.axvline(idx[split], color="#c33", ls="--", lw=1)
        ax.set_title(f"{v['tag']}  |  net {res.net_return:+.1f}%  CAGR {res.cagr:.1f}%  "
                     f"maxDD {res.max_dd:.1f}%  PF {res.profit_factor:.2f}  "
                     f"trades {res.n_trades}  win {res.win_rate:.0f}%", fontsize=10)
        ax.grid(alpha=0.3)

        yr = eq.resample("YE").last()
        prev = eq.iloc[0]
        yearly = []
        for ts, val in yr.items():
            yearly.append(f"{ts.year}:{(val / prev - 1) * 100:+.1f}%")
            prev = val
        print(f"{v['tag']}: net {res.net_return:+.1f}%  CAGR {res.cagr:.1f}%  "
              f"DD {res.max_dd:.1f}%  PF {res.profit_factor:.2f}  Sharpe {res.sharpe:.2f}  "
              f"trades {res.n_trades}  win {res.win_rate:.0f}%")
        print("   yearly: " + "  ".join(yearly))

        trades = pd.DataFrame([{
            "dir": "long" if tr.dir > 0 else "short",
            "entry_time": idx[tr.entry_i], "exit_time": idx[tr.exit_i],
            "entry": round(tr.entry_px, 3), "exit": round(tr.exit_px, 3),
            "pnl": round(tr.pnl, 2), "reason": tr.reason} for tr in res.trades])
        trades.to_csv(RESULTS / f"trades_{v['tag'].split(' ')[0]}.csv", index=False)

    plt.tight_layout()
    plt.savefig(RESULTS / "equity_usdjpy_variants.png", dpi=130)
    print(f"\nchart -> {RESULTS / 'equity_usdjpy_variants.png'}")


if __name__ == "__main__":
    main()
