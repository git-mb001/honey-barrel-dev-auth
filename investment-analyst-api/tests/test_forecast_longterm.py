import json
import sys
from pathlib import Path

import pandas as pd
import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import api
import forecast_longterm as fl


def _frame(n=120, start=100.0, drift=0.001):
    dates = pd.date_range("2025-01-01", periods=n, freq="B")
    closes = [start * ((1 + drift) ** i) for i in range(n)]
    return pd.DataFrame(
        {"Open": closes, "High": [c * 1.01 for c in closes],
         "Low": [c * 0.99 for c in closes], "Close": closes,
         "Volume": [1_000_000] * n},
        index=dates,
    )


def test_build_forecast_bullish_uptrend():
    payload = fl.build_forecast(_frame(drift=0.002), "TST", 90, "market-data")
    assert payload["trend"] == "BULLISH"
    assert payload["target_mid"] > payload["last_close"]
    assert payload["target_low"] < payload["target_mid"] < payload["target_high"]
    assert 0.05 <= payload["confidence"] <= 0.95
    assert payload["data_source"] == "market-data"


def test_build_forecast_bearish_downtrend():
    payload = fl.build_forecast(_frame(drift=-0.002), "TST", 90, "market-data")
    assert payload["trend"] == "BEARISH"
    assert payload["target_mid"] < payload["last_close"]


def test_forecast_symbol_uses_cache(tmp_path, monkeypatch):
    monkeypatch.setattr(fl, "FORECAST_CACHE_DIR", tmp_path)
    payload = fl.build_forecast(_frame(), "CCH", 30, "market-data")
    fl.save_cached_forecast(payload)
    loaded = fl.load_cached_forecast("CCH", 30)
    assert loaded and loaded["cache_hit"] is True
    assert loaded["symbol"] == "CCH"


# ---------------------------------------------------------------------------
# Global horizon endpoint (/api/horizon) — shared by UI header + cron runner
# ---------------------------------------------------------------------------


def _run(coro):
    import asyncio
    return asyncio.run(coro)


def test_global_horizon_roundtrip_and_normalization(tmp_path, monkeypatch):
    monkeypatch.setattr(api, "GLOBAL_HORIZON_FILE", tmp_path / "global_horizon.json")

    # Fresh state falls back to the default "short" (Price Series 90D · 1D ML).
    got = _run(api.get_global_horizon())
    assert got["success"] is True
    assert got["horizon"] == "short"
    assert got["horizon_days"] is None
    assert got["locked"] is False

    # UI value is persisted verbatim (validated).
    set_ = _run(api.set_global_horizon(api.HorizonRequest(horizon="180")))
    assert set_["horizon"] == "180"
    assert set_["horizon_days"] == 180
    assert (tmp_path / "global_horizon.json").exists()

    got = _run(api.get_global_horizon())
    assert got["horizon"] == "180"

    # "short" means the 1D ML mode: horizon_days is null.
    _run(api.set_global_horizon(api.HorizonRequest(horizon="short")))
    got = _run(api.get_global_horizon())
    assert got["horizon"] == "short"
    assert got["horizon_days"] is None

    # Garbage falls back to the default instead of crashing the runner.
    assert api._normalize_global_horizon("bogus") == "short"
    assert api._normalize_global_horizon("LONG 365D") == "365"
    assert api._normalize_global_horizon(30) == "30"


def test_global_horizon_lock_persists_and_blocks_change(tmp_path, monkeypatch):
    monkeypatch.setattr(api, "GLOBAL_HORIZON_FILE", tmp_path / "global_horizon.json")

    # Lock at 365 — the state is persisted in the file (survives restarts).
    got = _run(api.set_global_horizon(api.HorizonRequest(horizon="365", locked=True)))
    assert got["horizon"] == "365"
    assert got["locked"] is True

    # Any value change while locked is rejected — even one that also asks to unlock.
    with pytest.raises(api.HTTPException) as excinfo:
        _run(api.set_global_horizon(api.HorizonRequest(horizon="90")))
    assert excinfo.value.status_code == 409
    with pytest.raises(api.HTTPException) as excinfo:
        _run(api.set_global_horizon(api.HorizonRequest(horizon="90", locked=False)))
    assert excinfo.value.status_code == 409

    # Still locked at 365 after the failed attempts (as after a restart).
    got = _run(api.get_global_horizon())
    assert got["horizon"] == "365"
    assert got["locked"] is True

    # Lock-only toggle keeps the value untouched.
    got = _run(api.set_global_horizon(api.HorizonRequest(locked=False)))
    assert got["horizon"] == "365"
    assert got["locked"] is False

    # Unlocked again → value can change.
    got = _run(api.set_global_horizon(api.HorizonRequest(horizon="90")))
    assert got["horizon"] == "90"
    assert got["locked"] is False
