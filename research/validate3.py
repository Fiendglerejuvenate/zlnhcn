#!/usr/bin/env python3
# 📡 free trading signals — daily picks: https://194-242-56-10.sslip.io/m/gh
"""Round-3 validation: V3 Turbo base set + the two recovery presets."""
from __future__ import annotations

import numpy as np
import pandas as pd
import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt

from engine import EngineParams, atr, simulate
from optimize import ATR_N, RESULTS, load
from optimize2 import SPECS2
from optimize3 import GUARDED_E, GUARDED_S, MOMENTUM_E, MOMENTUM_S
from strategies import STRATEGIES

V3_S = {"range_start": 2, "range_end": 7, "trade_end": 12, "close_hour": 19,
        "buffer_frac": 0.0, "trade_days": (1, 2, 3, 4)}
V3_E = {"sl_atr": 1.25, "trail_atr": 3.0, "allow_reverse": False}

RUNS = [
    ("V2 Momentum (reference)", MOMENTUM_S, MOMENTUM_E),
    ("V3 Turbo (new base set)", V3_S, V3_E),
    ("Recovery Steady: Guarded + mult 1.5x3 cap3",
     GUARDED_S, dict(GUARDED_E, mart_mult=1.5, mart_steps=3, max_risk_pct=3.0)),
    ("Recovery Aggressive: Momentum + target r2 cap3",
     MOMENTUM_S, dict(MOMENTUM_E, recovery_target_r=2.0, max_risk_pct=3.0)),
]


def main():
    o, h, l, c, t, hours, dows = load("USDJPY")
    a = atr(h, l, c, ATR_N)
    n = len(c)
    split = int(n * 0.7)
    idx = pd.to_datetime(t, unit="s", utc=True)

    fig, axes = plt.subplots(len(RUNS), 1, figsize=(11, 2.9 * len(RUNS)))
    for ax, (tag, sp, ep) in zip(np.atleast_1d(axes), RUNS):
        kw = dict(sp, atr_arr=a, dows=dows)
        ls, ss, lx, sx = STRATEGIES["session_breakout"](o, h, l, c, hours, **kw)
        res = simulate(o, h, l, c, t, a, ls, ss, lx, sx, SPECS2["USDJPY"],
                       EngineParams(**ep), 250, n)
        eq = pd.Series(res.equity, index=idx).dropna()
        eq.plot(ax=ax, lw=1.2, color="#0a6")
        ax.axvline(idx[split], color="#c33", ls="--", lw=1)
        ax.set_title(f"{tag}  |  net {res.net_return:+.1f}%  maxDD {res.max_dd:.1f}%  "
                     f"PF {res.profit_factor:.2f}  trades {res.n_trades}  "
                     f"maxRisk {res.max_risk_used:.1f}%  maxConsecLoss {res.max_consec_losses}",
                     fontsize=9.5)
        ax.grid(alpha=0.3)

        yr = eq.resample("YE").last()
        prev = eq.iloc[0]
        yearly = "  ".join(f"{ts.year}:{(v / prev - 1) * 100:+.1f}%"
                           for ts, v in yr.items()
                           for prev in [prev]
                           ) if False else None
        # yearly, computed plainly
        parts = []
        prev = eq.iloc[0]
        for ts, v in yr.items():
            parts.append(f"{ts.year}:{(v / prev - 1) * 100:+.1f}%")
            prev = v
        print(f"{tag}: net {res.net_return:+.1f}%  DD {res.max_dd:.1f}%  "
              f"PF {res.profit_factor:.2f}  Sharpe {res.sharpe:.2f}  trades {res.n_trades}  "
              f"win {res.win_rate:.0f}%  maxRisk {res.max_risk_used:.1f}%")
        print("   yearly: " + "  ".join(parts))

    plt.tight_layout()
    plt.savefig(RESULTS / "equity_round3.png", dpi=130)
    print(f"\nchart -> {RESULTS / 'equity_round3.png'}")


if __name__ == "__main__":
    main()
