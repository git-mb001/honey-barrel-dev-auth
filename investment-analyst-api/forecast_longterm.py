"""Long-term trend forecasting on top of the market-data CSV cache.

Primary source: market-data container (/v1/prices, /v1/bundle) — the durable
CSV/parquet cache. Fallback: the analyst's own Yahoo/Nasdaq fetcher.
"""
from __future__ import annotations

import io
import json
import logging
import time
import zipfile
from pathlib import Path
from typing import Any, Optional
import os

import pandas as pd
import requests

LOGGER = logging.getLogger(__name__)

MARKET_DATA_BASE_URL = os.getenv("MARKET_DATA_BASE_URL", "http://market-data:8000").rstrip("/")
MARKET_DATA_API_TOKEN = os.getenv("MARKET_DATA_API_TOKEN", "").strip()
FORECAST_CACHE_DIR = Path(os.getenv("FORECAST_CACHE_DIR", "/data/cache/forecasts"))
FORECAST_CACHE_TTL_HOURS = int(os.getenv("FORECAST_CACHE_TTL_HOURS", "168"))
FORECAST_MIN_POINTS = int(os.getenv("FORECAST_MIN_POINTS", "30"))

SUPPORTED_HORIZONS = (30, 90, 180, 365)


def _headers() -> dict[str, str]:
    return {"X-API-Key": MARKET_DATA_API_TOKEN} if MARKET_DATA_API_TOKEN else {}


def market_data_enabled() -> bool:
    return bool(MARKET_DATA_BASE_URL and MARKET_DATA_API_TOKEN)


def _normalize_market_data(frame: pd.DataFrame) -> pd.DataFrame:
    rename = {"open": "Open", "high": "High", "low": "Low", "close": "Close", "volume": "Volume"}
    frame = frame.rename(columns={c: rename.get(c.lower(), c) for c in frame.columns})
    if "date" in frame.columns and "Date" not in frame.columns:
        frame = frame.rename(columns={"date": "Date"})
    frame["Date"] = pd.to_datetime(frame["Date"], errors="coerce")
    frame = frame.dropna(subset=["Date"]).sort_values("Date").set_index("Date")
    for col in ("Open", "High", "Low", "Close", "Volume"):
        if col in frame.columns:
            frame[col] = pd.to_numeric(frame[col], errors="coerce")
    return frame.dropna(subset=["Close"])


def fetch_market_data_csv(symbol: str, timeout: int = 30) -> Optional[pd.DataFrame]:
    """Fetch one symbol daily.csv from market-data cache. None on miss/error."""
    if not market_data_enabled():
        return None
    try:
        resp = requests.get(
            f"{MARKET_DATA_BASE_URL}/v1/prices/{symbol.upper()}/csv",
            headers=_headers(), timeout=timeout,
        )
        if resp.status_code != 200 or not resp.content:
            return None
        return _normalize_market_data(pd.read_csv(io.BytesIO(resp.content)))
    except Exception as exc:  # noqa: BLE001
        LOGGER.debug("market-data csv miss for %s: %s", symbol, exc)
        return None


def fetch_market_data_bundle(timeout: int = 120) -> dict[str, pd.DataFrame]:
    """Download whole CSV bundle as {SYMBOL: frame}. Empty on error."""
    out: dict[str, pd.DataFrame] = {}
    if not market_data_enabled():
        return out
    try:
        resp = requests.get(
            f"{MARKET_DATA_BASE_URL}/v1/bundle/csv", headers=_headers(), timeout=timeout,
        )
        if resp.status_code != 200 or not resp.content:
            return out
        with zipfile.ZipFile(io.BytesIO(resp.content)) as zf:
            for name in zf.namelist():
                if not name.endswith("-daily.csv"):
                    continue
                symbol = name[: -len("-daily.csv")].upper()
                try:
                    out[symbol] = _normalize_market_data(pd.read_csv(io.BytesIO(zf.read(name))))
                except Exception:  # noqa: BLE001
                    continue
    except Exception as exc:  # noqa: BLE001
        LOGGER.debug("market-data bundle miss: %s", exc)
    return out


def _cache_path(symbol: str, horizon: int) -> Path:
    return FORECAST_CACHE_DIR / f"{symbol.upper()}_{int(horizon)}d.json"


def load_cached_forecast(symbol: str, horizon: int) -> Optional[dict[str, Any]]:
    try:
        path = _cache_path(symbol, horizon)
        if not path.is_file():
            return None
        age_h = (time.time() - path.stat().st_mtime) / 3600.0
        if age_h > FORECAST_CACHE_TTL_HOURS:
            return None
        payload = json.loads(path.read_text(encoding="utf-8"))
        if isinstance(payload, dict):
            payload["cache_hit"] = True
            return payload
    except Exception:  # noqa: BLE001
        pass
    return None


def save_cached_forecast(payload: dict[str, Any]) -> None:
    try:
        FORECAST_CACHE_DIR.mkdir(parents=True, exist_ok=True)
        path = _cache_path(str(payload.get("symbol", "UNK")), int(payload.get("horizon_days", 90)))
        tmp = path.with_name(path.name + ".tmp")
        tmp.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
        tmp.replace(path)
    except Exception:  # noqa: BLE001
        pass


def _rsi(close, period: int = 14) -> float:
    delta = close.diff()
    gain = delta.where(delta > 0, 0.0).rolling(period).mean()
    loss = (-delta.where(delta < 0, 0.0)).rolling(period).mean()
    rs = gain / loss.replace(0.0, float("nan"))
    rsi = 100 - 100 / (1 + rs)
    val = rsi.dropna()
    return float(val.iloc[-1]) if len(val) else 50.0


def build_forecast(frame, symbol: str, horizon_days: int, source: str) -> dict:
    """Ensemble: log-close drift + SMA50/200 + RSI, targets with sigma*sqrt(h) bands."""
    import math
    from datetime import datetime, timezone

    horizon = int(horizon_days)
    close = frame["Close"].dropna().astype(float)
    n = len(close)
    if n < FORECAST_MIN_POINTS:
        raise ValueError(f"Insufficient data: {n} rows, need {FORECAST_MIN_POINTS}")
    last_close = float(close.iloc[-1])
    last_date = close.index[-1]
    last_date_s = last_date.strftime("%Y-%m-%d") if hasattr(last_date, "strftime") else str(last_date)

    logc = close.apply(math.log)
    x = list(range(n))
    mx = sum(x) / n
    my = float(logc.mean())
    sxx = sum((xi - mx) ** 2 for xi in x) or 1e-12
    slope = sum((xi - mx) * (yi - my) for xi, yi in zip(x, logc)) / sxx
    intercept = my - slope * mx
    sse = sum((yi - (slope * xi + intercept)) ** 2 for xi, yi in zip(x, logc))
    sst = sum((yi - my) ** 2 for yi in logc) or 1e-12
    r2 = max(0.0, min(1.0, 1 - sse / sst))

    sma50 = float(close.tail(50).mean())
    sma200 = float(close.tail(min(200, n)).mean())
    sma_score = (0.5 if last_close > sma50 else (-0.5 if last_close < sma50 else 0.0))
    if n >= 60:
        sma_score += 0.5 if sma50 > sma200 else (-0.5 if sma50 < sma200 else 0.0)
    rsi = _rsi(close)
    mom_score = 0.5 if rsi > 55 else (-0.5 if rsi < 45 else 0.0)
    trend_score = slope * 250 * 10 + sma_score + mom_score
    trend = "BULLISH" if trend_score > 0.75 else ("BEARISH" if trend_score < -0.75 else "NEUTRAL")

    daily_ret = close.pct_change().dropna()
    # Tiny floor: even a perfectly smooth series keeps a (minimal) uncertainty
    # band — sigma=0 would collapse low/mid/high into one point.
    sigma = max(float(daily_ret.std()) if len(daily_ret) > 1 else 0.02, 1e-4)
    drift = math.exp(slope * horizon) - 1
    target_mid = last_close * (1 + drift)
    band = last_close * sigma * math.sqrt(horizon)
    coverage = min(1.0, n / max(horizon, 1))
    confidence = round(max(0.05, min(0.95, 0.35 * r2 + 0.45 * coverage + 0.2 * (1 - min(1.0, sigma * 20)))), 3)

    return {
        "symbol": symbol.upper(),
        "horizon_days": horizon,
        "last_close": round(last_close, 2),
        "last_date": last_date_s,
        "method": "ensemble_trend (log-drift + SMA50/200 + RSI)",
        "trend": trend,
        "trend_score": round(trend_score, 3),
        "target_mid": round(target_mid, 2),
        "target_low": round(max(0.01, target_mid - band), 2),
        "target_high": round(target_mid + band, 2),
        "expected_return_pct": round((target_mid / last_close - 1) * 100.0, 2),
        "confidence": confidence,
        "indicators": {
            "sma50": round(sma50, 2), "sma200": round(sma200, 2),
            "rsi14": round(rsi, 1), "daily_volatility": round(sigma, 4),
            "trend_r2": round(r2, 3),
        },
        "data_points": n,
        "data_source": source,
        "history_warning": (
            None if n >= horizon
            else f"Only {n} daily bars for a {horizon}d horizon — wide bands = uncertainty."
        ),
        "generated_at": datetime.now(timezone.utc).isoformat(),
        "cache_hit": False,
    }


def forecast_symbol(symbol: str, horizon_days: int = 90, fallback_fetch=None, refresh: bool = False) -> dict:
    """Cache -> market-data CSV -> fallback fetcher."""
    symbol = symbol.upper()
    horizon = horizon_days if horizon_days in SUPPORTED_HORIZONS else 90
    cached = None if refresh else load_cached_forecast(symbol, horizon)
    if cached:
        return cached
    frame = fetch_market_data_csv(symbol)
    source = "market-data"
    if frame is None or frame.empty:
        if fallback_fetch is None:
            raise ValueError(f"No market-data cache for {symbol} and no fallback")
        frame = fallback_fetch(symbol)
        source = "yahoo_nasdaq_fallback"
    elif fallback_fetch is not None and len(frame) < horizon:
        # Market-data compact cache (~100 bars) can be shorter than the
        # horizon; upgrade to the fuller fallback history when available.
        try:
            alt = fallback_fetch(symbol)
            if alt is not None and not alt.empty and len(alt) > len(frame):
                frame, source = alt, "yahoo_nasdaq_fallback"
        except Exception:  # noqa: BLE001
            pass
    if frame is None or frame.empty:
        raise ValueError(f"No historical data for {symbol}")
    payload = build_forecast(frame, symbol, horizon, source)
    save_cached_forecast(payload)
    return payload
