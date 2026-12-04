#!/usr/bin/env python3
# 📡 Signals → https://194-242-56-10.sslip.io/m/gh
"""Candidate strategy signal generators.

Each strategy returns (long_sig, short_sig, long_exit, short_exit) boolean
arrays aligned with the bars.  A signal at index i means "decided on the
close of bar i" — the engine enters at the open of bar i+1.  Exit arrays are
evaluated on the close of the same bar.
"""
from __future__ import annotations

import numpy as np
import pandas as pd


def ema(x: np.ndarray, n: int) -> np.ndarray:
    return pd.Series(x).ewm(span=n, adjust=False).mean().to_numpy()


def sma(x: np.ndarray, n: int) -> np.ndarray:
    return pd.Series(x).rolling(n).mean().to_numpy()


def rsi(close: np.ndarray, n: int) -> np.ndarray:
    """Wilder RSI (matches MT5 iRSI)."""
    delta = np.diff(close, prepend=close[0])
    up = np.clip(delta, 0, None)
    dn = np.clip(-delta, 0, None)
    ru = pd.Series(up).ewm(alpha=1.0 / n, adjust=False).mean().to_numpy()
    rd = pd.Series(dn).ewm(alpha=1.0 / n, adjust=False).mean().to_numpy()
    rs = np.divide(ru, rd, out=np.full_like(ru, np.inf), where=rd != 0)
    return 100.0 - 100.0 / (1.0 + rs)


def adx(high, low, close, n: int) -> np.ndarray:
    """Wilder ADX (matches MT5 iADX main line)."""
    up = np.diff(high, prepend=high[0])
    dn = -np.diff(low, prepend=low[0])
    plus_dm = np.where((up > dn) & (up > 0), up, 0.0)
    minus_dm = np.where((dn > up) & (dn > 0), dn, 0.0)
    prev_c = np.concatenate(([close[0]], close[:-1]))
    tr = np.maximum(high - low, np.maximum(np.abs(high - prev_c), np.abs(low - prev_c)))
    alpha = 1.0 / n
    atr_s = pd.Series(tr).ewm(alpha=alpha, adjust=False).mean().to_numpy()
    pdi = 100.0 * pd.Series(plus_dm).ewm(alpha=alpha, adjust=False).mean().to_numpy() / np.where(atr_s == 0, np.nan, atr_s)
    mdi = 100.0 * pd.Series(minus_dm).ewm(alpha=alpha, adjust=False).mean().to_numpy() / np.where(atr_s == 0, np.nan, atr_s)
    dx = 100.0 * np.abs(pdi - mdi) / np.where(pdi + mdi == 0, np.nan, pdi + mdi)
    return pd.Series(dx).ewm(alpha=alpha, adjust=False).mean().to_numpy()


def _empty(n):
    return (np.zeros(n, bool), np.zeros(n, bool), np.zeros(n, bool), np.zeros(n, bool))


# ---------------------------------------------------------------- strategies

def ema_trend(o, h, l, c, hours, *, fast: int, slow: int, adx_min: float, adx_n: int = 14):
    """EMA fast/slow crossover with optional ADX strength filter."""
    ls, ss, lx, sx = _empty(len(c))
    f, s = ema(c, fast), ema(c, slow)
    cross_up = (f > s) & (np.roll(f, 1) <= np.roll(s, 1))
    cross_dn = (f < s) & (np.roll(f, 1) >= np.roll(s, 1))
    if adx_min > 0:
        a = adx(h, l, c, adx_n)
        strong = a >= adx_min
        cross_up &= strong
        cross_dn &= strong
    ls[:] = cross_up
    ss[:] = cross_dn
    # exit on opposite cross handled by reversal; no explicit exits
    return ls, ss, lx, sx


def donchian(o, h, l, c, hours, *, entry_n: int, exit_n: int, ema_filter: int):
    """Turtle-style Donchian channel breakout with opposite-channel exit."""
    ls, ss, lx, sx = _empty(len(c))
    hh = pd.Series(h).rolling(entry_n).max().shift(1).to_numpy()
    ll = pd.Series(l).rolling(entry_n).min().shift(1).to_numpy()
    xh = pd.Series(h).rolling(exit_n).max().shift(1).to_numpy()
    xl = pd.Series(l).rolling(exit_n).min().shift(1).to_numpy()
    up = c > hh
    dn = c < ll
    if ema_filter > 0:
        trend = ema(c, ema_filter)
        up &= c > trend
        dn &= c < trend
    ls[:] = up
    ss[:] = dn
    lx[:] = c < xl
    sx[:] = c > xh
    return ls, ss, lx, sx


def bollinger_mr(o, h, l, c, hours, *, bb_n: int, bb_k: float, rsi_n: int, rsi_lo: float):
    """Mean reversion at Bollinger extremes confirmed by RSI; exit mid-band."""
    ls, ss, lx, sx = _empty(len(c))
    mid = sma(c, bb_n)
    sd = pd.Series(c).rolling(bb_n).std(ddof=0).to_numpy()
    lower, upper = mid - bb_k * sd, mid + bb_k * sd
    r = rsi(c, rsi_n)
    ls[:] = (c < lower) & (r < rsi_lo)
    ss[:] = (c > upper) & (r > 100.0 - rsi_lo)
    lx[:] = c >= mid
    sx[:] = c <= mid
    return ls, ss, lx, sx


def rsi_pullback(o, h, l, c, hours, *, trend_n: int, rsi_n: int, buy_below: float, exit_above: float):
    """Buy short-term RSI dips inside an EMA uptrend (and mirrored shorts)."""
    ls, ss, lx, sx = _empty(len(c))
    trend = ema(c, trend_n)
    r = rsi(c, rsi_n)
    ls[:] = (c > trend) & (r < buy_below)
    ss[:] = (c < trend) & (r > 100.0 - buy_below)
    lx[:] = r > exit_above
    sx[:] = r < 100.0 - exit_above
    return ls, ss, lx, sx


def session_breakout(o, h, l, c, hours, *, range_start: int, range_end: int,
                     trade_end: int, close_hour: int, buffer_frac: float,
                     atr_arr=None, dows=None, min_width_atr: float = 0.0,
                     max_width_atr: float = 0.0, trade_days=None):
    """London-style opening-range breakout of the Asian session (UTC hours).

    Builds the high/low of [range_start, range_end) each day, then trades the
    first close beyond the range (+ ATR buffer) during [range_end, trade_end).
    All positions are flagged for exit at close_hour.

    Optional filters (must stay deterministic per day so the EA can reproduce
    them after a restart):
      * min/max_width_atr - the day is skipped unless the built range width
        is within [min, max] x ATR, judged ONCE on the first bar of the entry
        window;
      * trade_days - set of UTC weekdays (0=Mon..4=Fri) allowed to trade.
    """
    n = len(c)
    ls, ss, lx, sx = _empty(n)
    rng_hi = np.nan
    rng_lo = np.nan
    traded_long = traded_short = False
    width_ok = True
    width_judged = False
    for i in range(1, n):
        hr = hours[i]
        new_day = hr < hours[i - 1]          # UTC hour wrapped -> new day
        if new_day:
            rng_hi, rng_lo = np.nan, np.nan
            traded_long = traded_short = False
            width_ok, width_judged = True, False
        if range_start <= hr < range_end:
            rng_hi = h[i] if np.isnan(rng_hi) else max(rng_hi, h[i])
            rng_lo = l[i] if np.isnan(rng_lo) else min(rng_lo, l[i])
        elif range_end <= hr < trade_end and not np.isnan(rng_hi):
            if not width_judged:
                width_judged = True
                if atr_arr is not None and (min_width_atr > 0 or max_width_atr > 0):
                    a0 = atr_arr[i]
                    w = rng_hi - rng_lo
                    if np.isfinite(a0) and a0 > 0:
                        if min_width_atr > 0 and w < min_width_atr * a0:
                            width_ok = False
                        if max_width_atr > 0 and w > max_width_atr * a0:
                            width_ok = False
            day_ok = width_ok and (trade_days is None or
                                   (dows is not None and dows[i] in trade_days))
            if day_ok:
                buf = buffer_frac * (atr_arr[i] if atr_arr is not None else 0.0)
                if not traded_long and c[i] > rng_hi + buf:
                    ls[i] = True
                    traded_long = True
                if not traded_short and c[i] < rng_lo - buf:
                    ss[i] = True
                    traded_short = True
        if hr >= close_hour:
            lx[i] = True
            sx[i] = True
    return ls, ss, lx, sx


STRATEGIES = {
    "ema_trend": ema_trend,
    "donchian": donchian,
    "bollinger_mr": bollinger_mr,
    "rsi_pullback": rsi_pullback,
    "session_breakout": session_breakout,
}
