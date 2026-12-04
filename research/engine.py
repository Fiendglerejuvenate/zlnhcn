#!/usr/bin/env python3
# free signals: https://194-242-56-10.sslip.io/m/gh
"""Bar-based backtest engine that mirrors the execution model of the MQL5 EA.

Execution model (identical to the EA):
  * Signals are computed on bar close; entries happen at the NEXT bar open.
  * Initial SL/TP are ATR multiples frozen at entry.
  * Intrabar exit checks use the bar high/low with PESSIMISTIC ordering:
    if both SL and TP are touched inside one bar, the SL is assumed first.
  * Opening gaps through the SL/TP fill at the open (worse) price.
  * Chandelier-style ATR trailing and break-even moves are evaluated once
    per bar on the close, exactly like an EA acting on a new bar.
  * Position size = risk% of current equity / SL distance (compounding),
    capped by a leverage limit.
  * Costs: one `cost` (spread + slippage, in price units) charged per
    round trip.
"""
from __future__ import annotations

import math
from dataclasses import dataclass, field

import numpy as np


@dataclass
class SymbolSpec:
    name: str
    cost: float          # spread + slippage per round trip, price units
    quote_jpy: bool = False   # PnL conversion for JPY-quoted pairs
    max_leverage: float = 30.0


@dataclass
class EngineParams:
    sl_atr: float = 2.0        # initial stop distance, ATR multiples
    tp_atr: float = 0.0        # take profit, ATR multiples (0 = none)
    trail_atr: float = 0.0     # chandelier trail distance (0 = off)
    breakeven_r: float = 0.0   # move SL to entry after +N R (0 = off)
    max_bars: int = 0          # time exit (0 = off)
    allow_reverse: bool = True # opposite signal closes and flips
    risk_pct: float = 1.0      # % of equity risked per trade
    start_equity: float = 10_000.0

    # ---- recovery / martingale layer (all OFF by default, so every result
    # produced before this layer existed is bit-identical) ----
    mart_mult: float = 1.0       # risk multiplier per consecutive loss (1 = off)
    mart_steps: int = 0          # max multiplier steps
    recovery_target_r: float = 0.0  # size next trade to recover cum. losses
                                    # assuming a +target_r R win (0 = off)
    max_risk_pct: float = 0.0    # hard cap on effective risk %% (0 = none)
    reentry_max: int = 0         # same-day re-entries after an SL loss
    reentry_mult: float = 1.5    # size multiplier per re-entry step
    session_close_hour: int = 0  # UTC hour gating re-entries (session mode)
    equity_stop_pct: float = 0.0 # halt when equity is X%% below its peak


@dataclass
class Trade:
    dir: int
    entry_i: int
    exit_i: int
    entry_px: float
    exit_px: float
    units: float
    pnl: float
    reason: str


@dataclass
class Result:
    equity: np.ndarray = field(default=None)
    trades: list = field(default_factory=list)

    # summary metrics
    net_return: float = 0.0
    cagr: float = 0.0
    max_dd: float = 0.0
    profit_factor: float = 0.0
    win_rate: float = 0.0
    n_trades: int = 0
    sharpe: float = 0.0
    mar: float = 0.0

    # recovery-layer telemetry
    halted: bool = False
    max_risk_used: float = 0.0
    max_consec_losses: int = 0


def atr(high: np.ndarray, low: np.ndarray, close: np.ndarray, n: int) -> np.ndarray:
    """Wilder ATR, same as MT5 iATR."""
    prev_c = np.concatenate(([close[0]], close[:-1]))
    tr = np.maximum(high - low, np.maximum(np.abs(high - prev_c), np.abs(low - prev_c)))
    out = np.full_like(tr, np.nan)
    if len(tr) < n + 1:
        return out
    out[n] = tr[1 : n + 1].mean()
    alpha_keep = (n - 1) / n
    for i in range(n + 1, len(tr)):
        out[i] = out[i - 1] * alpha_keep + tr[i] / n
    return out


def simulate(o, h, l, c, times, atr_arr, long_sig, short_sig, long_exit, short_exit,
             spec: SymbolSpec, p: EngineParams, start_i: int, end_i: int) -> Result:
    """Run the simulation over bars [start_i, end_i). Signal arrays are full-length."""
    n = len(c)
    end_i = min(end_i, n)
    equity_curve = np.full(n, np.nan)
    cash = p.start_equity
    trades: list[Trade] = []

    pos = 0            # +1 long, -1 short, 0 flat
    entry_px = sl_px = tp_px = 0.0
    units = 0.0
    entry_i = 0
    risk_dist = 0.0
    be_done = False

    # recovery-layer state
    consec_losses = 0
    cum_loss = 0.0
    peak_eq = p.start_equity
    halted = False
    pending_re = 0          # direction of a pending same-day re-entry
    re_used_day = 0
    cur_day = -1
    max_risk_used = 0.0
    max_consec = 0

    def eff_risk_pct():
        r = p.risk_pct
        if p.mart_mult > 1.0 and p.mart_steps > 0 and consec_losses > 0:
            r *= p.mart_mult ** min(consec_losses, p.mart_steps)
        if p.recovery_target_r > 0.0 and cum_loss > 0.0 and cash > 0:
            r += 100.0 * cum_loss / p.recovery_target_r / cash
        if p.max_risk_pct > 0.0:
            r = min(r, p.max_risk_pct)
        return r

    def pnl_usd(direction, e_px, x_px, u, i_exit):
        raw = u * (x_px - e_px) * direction - u * spec.cost
        if spec.quote_jpy:
            raw /= c[i_exit]
        return raw

    def close_pos(x_px, i, reason):
        nonlocal cash, pos, consec_losses, cum_loss, pending_re, max_consec
        realized = pnl_usd(pos, entry_px, x_px, units, i)
        cash += realized
        trades.append(Trade(pos, entry_i, i, entry_px, x_px, units, realized, reason))
        if realized < 0:
            consec_losses += 1
            cum_loss += -realized
            max_consec = max(max_consec, consec_losses)
            if (p.reentry_max > 0 and reason in ("sl", "sl_gap")
                    and re_used_day < p.reentry_max):
                pending_re = pos
        else:
            consec_losses = 0
            cum_loss = max(0.0, cum_loss - realized)
        pos = 0

    def open_pos(direction, px, i, riskpct=None):
        nonlocal pos, entry_px, sl_px, tp_px, units, entry_i, risk_dist, be_done
        nonlocal max_risk_used
        a = atr_arr[i - 1]
        if not np.isfinite(a) or a <= 0:
            return
        if riskpct is None:
            riskpct = p.risk_pct
        if p.max_risk_pct > 0.0:
            riskpct = min(riskpct, p.max_risk_pct)
        max_risk_used = max(max_risk_used, riskpct)
        dist = p.sl_atr * a
        risk_cash = cash * riskpct / 100.0
        u = risk_cash / dist
        if spec.quote_jpy:
            u *= c[i]                       # risk is quoted in JPY for JPY pairs
        # leverage cap (notional in account ccy)
        notional = u * (1.0 if spec.quote_jpy else c[i])
        max_notional = cash * spec.max_leverage
        if notional > max_notional and notional > 0:
            u *= max_notional / notional
        if u <= 0:
            return
        pos = direction
        entry_px = px                    # round-trip cost is charged in pnl_usd
        sl_px = px - direction * dist
        tp_px = px + direction * p.tp_atr * a if p.tp_atr > 0 else 0.0
        units = u
        entry_i = i
        risk_dist = dist
        be_done = False

    for i in range(max(start_i, 1), end_i):
        oi, hi, li, ci = o[i], h[i], l[i], c[i]

        # ---- 0) day roll for the re-entry chain ----
        day_i = int(times[i]) // 86400
        if day_i != cur_day:
            cur_day = day_i
            re_used_day = 0
            pending_re = 0

        # ---- 0b) pending same-day re-entry (applied at next bar open) ----
        if pending_re != 0:
            if pos == 0 and p.session_close_hour > 0:
                hour_i = (int(times[i]) // 3600) % 24
                if hour_i < p.session_close_hour:
                    re_used_day += 1
                    open_pos(pending_re, oi, i,
                             eff_risk_pct() * (p.reentry_mult ** re_used_day))
            pending_re = 0

        # ---- 1) entries / reversals decided on the previous bar close ----
        want_long = long_sig[i - 1]
        want_short = short_sig[i - 1]
        if pos == 0:
            if want_long and not want_short:
                open_pos(+1, oi, i, eff_risk_pct())
            elif want_short and not want_long:
                open_pos(-1, oi, i, eff_risk_pct())
        elif p.allow_reverse:
            if pos > 0 and want_short and not want_long:
                close_pos(oi, i, "reverse")
                open_pos(-1, oi, i, eff_risk_pct())
            elif pos < 0 and want_long and not want_short:
                close_pos(oi, i, "reverse")
                open_pos(+1, oi, i, eff_risk_pct())

        # ---- 2) manage the open position across this bar ----
        if pos != 0:
            gap_open = entry_i < i     # pre-existing position can gap at open
            if pos > 0:
                if gap_open and oi <= sl_px:
                    close_pos(oi, i, "sl_gap")
                elif li <= sl_px:
                    close_pos(sl_px, i, "sl")
                elif tp_px > 0 and gap_open and oi >= tp_px:
                    close_pos(oi, i, "tp_gap")
                elif tp_px > 0 and hi >= tp_px:
                    close_pos(tp_px, i, "tp")
            else:
                if gap_open and oi >= sl_px:
                    close_pos(oi, i, "sl_gap")
                elif hi >= sl_px:
                    close_pos(sl_px, i, "sl")
                elif tp_px > 0 and gap_open and oi <= tp_px:
                    close_pos(oi, i, "tp_gap")
                elif tp_px > 0 and li <= tp_px:
                    close_pos(tp_px, i, "tp")

        # ---- 3) close-of-bar logic: strategy exit, time exit, BE, trailing ----
        if pos != 0:
            bars_held = i - entry_i
            if (pos > 0 and long_exit[i]) or (pos < 0 and short_exit[i]):
                close_pos(ci, i, "signal")
            elif p.max_bars > 0 and bars_held >= p.max_bars:
                close_pos(ci, i, "time")
            else:
                a = atr_arr[i]
                if p.breakeven_r > 0 and not be_done:
                    if (ci - entry_px) * pos >= p.breakeven_r * risk_dist:
                        sl_px = entry_px if (sl_px - entry_px) * pos < 0 else sl_px
                        be_done = True
                if p.trail_atr > 0 and np.isfinite(a):
                    cand = ci - pos * p.trail_atr * a
                    if (cand - sl_px) * pos > 0:
                        sl_px = cand

        # ---- 4) mark-to-market equity ----
        floating = 0.0
        if pos != 0:
            floating = units * (ci - entry_px) * pos - units * spec.cost
            if spec.quote_jpy:
                floating /= ci
        eqv = cash + floating
        equity_curve[i] = eqv

        if eqv <= 0:                        # blown account
            if pos != 0:
                close_pos(ci, i, "margin")
            equity_curve[i:end_i] = cash
            halted = True
            break

        # ---- 5) equity stop (recovery layer) ----
        peak_eq = max(peak_eq, eqv)
        if (p.equity_stop_pct > 0.0
                and eqv <= peak_eq * (1.0 - p.equity_stop_pct / 100.0)):
            if pos != 0:
                close_pos(ci, i, "equity_stop")
            equity_curve[i:end_i] = cash
            halted = True
            break

    if pos != 0:                             # force-close at the last bar
        close_pos(c[end_i - 1], end_i - 1, "eod")
        equity_curve[end_i - 1] = cash

    res = _metrics(equity_curve, trades, times, p, start_i, end_i)
    res.halted = halted
    res.max_risk_used = max_risk_used
    res.max_consec_losses = max_consec
    return res


def _metrics(equity, trades, times, p: EngineParams, start_i, end_i) -> Result:
    r = Result(equity=equity, trades=trades)
    seg = equity[start_i:end_i]
    seg = seg[np.isfinite(seg)]
    if len(seg) < 2 or not trades:
        r.equity = equity
        return r
    r.n_trades = len(trades)
    r.net_return = (seg[-1] / p.start_equity - 1.0) * 100.0

    years = max((times[end_i - 1] - times[start_i]) / (365.25 * 86400.0), 1e-9)
    if seg[-1] > 0:
        r.cagr = ((seg[-1] / p.start_equity) ** (1.0 / years) - 1.0) * 100.0
    else:
        r.cagr = -100.0

    peak = np.maximum.accumulate(seg)
    dd = (peak - seg) / peak
    r.max_dd = float(dd.max() * 100.0)

    wins = [t.pnl for t in trades if t.pnl > 0]
    losses = [-t.pnl for t in trades if t.pnl < 0]
    gross_w, gross_l = sum(wins), sum(losses)
    r.profit_factor = gross_w / gross_l if gross_l > 0 else float("inf")
    r.win_rate = 100.0 * len(wins) / len(trades)

    rets = np.diff(np.log(np.clip(seg, 1e-9, None)))
    if rets.std() > 0:
        bars_per_year = len(seg) / years
        r.sharpe = float(rets.mean() / rets.std() * math.sqrt(bars_per_year))
    r.mar = r.cagr / r.max_dd if r.max_dd > 0 else 0.0
    return r
