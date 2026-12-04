#!/usr/bin/env python3
# free signals: https://194-242-56-10.sslip.io/m/gh
"""Download historical OHLC data from the Yahoo Finance chart API.

Fetches ~2 years of H1 bars (the Yahoo maximum for hourly) and full daily
history for a basket of FX majors and gold, then stores them as CSV in
research/data/.  Timestamps are stored as UTC.

Gold uses COMEX futures (GC=F) as a proxy for spot XAUUSD — the two track
each other within a small basis, which is irrelevant for strategy ranking.
"""
import json
import time
import urllib.request
from pathlib import Path

import pandas as pd

DATA_DIR = Path(__file__).resolve().parent / "data"
DATA_DIR.mkdir(parents=True, exist_ok=True)

# yahoo symbol -> friendly name used in filenames / results
SYMBOLS = {
    "EURUSD=X": "EURUSD",
    "GBPUSD=X": "GBPUSD",
    "USDJPY=X": "USDJPY",
    "AUDUSD=X": "AUDUSD",
    "GC=F": "XAUUSD",   # gold futures as spot-gold proxy
    "EURJPY=X": "EURJPY",
    "GBPJPY=X": "GBPJPY",
    "AUDJPY=X": "AUDJPY",
    "USDCHF=X": "USDCHF",
    "USDCAD=X": "USDCAD",
    "NZDUSD=X": "NZDUSD",
    "EURGBP=X": "EURGBP",
}

UA = {"User-Agent": "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36"}


def fetch_chart(symbol: str, interval: str, rng: str) -> pd.DataFrame:
    if rng == "max":
        # range=max silently degrades to monthly bars; explicit epochs keep 1d
        span = f"period1=345427200&period2={int(time.time())}"
    else:
        span = f"range={rng}"
    url = (
        "https://query1.finance.yahoo.com/v8/finance/chart/"
        f"{urllib.parse.quote(symbol)}?interval={interval}&{span}"
    )
    req = urllib.request.Request(url, headers=UA)
    with urllib.request.urlopen(req, timeout=60) as resp:
        payload = json.loads(resp.read().decode())
    result = payload["chart"]["result"][0]
    ts = result["timestamp"]
    quote = result["indicators"]["quote"][0]
    df = pd.DataFrame(
        {
            "time": pd.to_datetime(ts, unit="s", utc=True),
            "open": quote["open"],
            "high": quote["high"],
            "low": quote["low"],
            "close": quote["close"],
            "volume": quote["volume"],
        }
    )
    df = df.dropna(subset=["open", "high", "low", "close"]).reset_index(drop=True)
    # Guard against corrupt bars (zero/negative prices, inverted high/low)
    df = df[(df[["open", "high", "low", "close"]] > 0).all(axis=1)]
    df = df[df["high"] >= df["low"]].reset_index(drop=True)
    return df


def main() -> None:
    for ysym, name in SYMBOLS.items():
        for interval, rng, tag in (("1h", "730d", "H1"), ("1d", "max", "D1")):
            out = DATA_DIR / f"{name}_{tag}.csv"
            for attempt in range(4):
                try:
                    df = fetch_chart(ysym, interval, rng)
                    break
                except Exception as exc:  # noqa: BLE001
                    wait = 2 ** (attempt + 1)
                    print(f"  retry {ysym} {tag} in {wait}s: {exc}")
                    time.sleep(wait)
            else:
                raise SystemExit(f"failed to download {ysym} {tag}")
            df.to_csv(out, index=False)
            print(
                f"{name:8s} {tag}: {len(df):6d} bars  "
                f"{df['time'].iloc[0]:%Y-%m-%d} .. {df['time'].iloc[-1]:%Y-%m-%d}"
            )
            time.sleep(1.0)


if __name__ == "__main__":
    main()
