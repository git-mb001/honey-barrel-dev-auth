"""Regression tests for Nasdaq fundamentals enrichment and beta calculation."""

import os
import sys
import tempfile
from pathlib import Path

import pandas as pd

# Patch config side-effects (directory creation) before importing
_test_tmp = tempfile.mkdtemp()
os.environ["DATA_CACHE_DIR"] = os.path.join(_test_tmp, "cache")
os.environ["MODEL_DIR"] = os.path.join(_test_tmp, "models")
os.environ["DEMO_MODE"] = "false"

# Allow imports from the investment-analyst-api package root.
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from data_fetcher import DataFetcher

# Trimmed copies of real api.nasdaq.com payloads (AAPL).
INFO_PAYLOAD = {
    "data": {
        "symbol": "AAPL",
        "companyName": "Apple Inc. Common Stock",
        "primaryData": {"lastSalePrice": "$337.02", "currency": None},
        "keyStats": {
            "fiftyTwoWeekHighLow": {"label": "52 Week Range:", "value": "243.42 - 345.34"},
            "dayrange": {"label": "High/Low:", "value": "NA"},
        },
    }
}

SUMMARY_PAYLOAD = {
    "data": {
        "symbol": "AAPL",
        "summaryData": {
            "Sector": {"label": "Sector", "value": "Technology"},
            "Industry": {"label": "Industry", "value": "Computer Manufacturing"},
            "FiftTwoWeekHighLow": {"label": "52 Week High/Low", "value": "$345.34/$243.42"},
            "MarketCap": {"label": "Market Cap", "value": "4,918,530,543,600"},
            "Yield": {"label": "Current Yield", "value": "0.32%"},
        },
    }
}

DIVIDENDS_PAYLOAD = {
    "data": {
        "dividendHeaderValues": [
            {"label": "Ex-Dividend Date", "value": "08/10/2026"},
            {"label": "Dividend Yield", "value": "0.32%"},
            {"label": "Annual Dividend", "value": "$1.08"},
            {"label": "P/E Ratio", "value": "55.07"},
        ],
        "yield": "0.32%",
    }
}

FINANCIALS_PAYLOAD = {
    "data": {
        "symbol": "AAPL",
        "incomeStatementTable": {
            "rows": [
                {"value1": "Total Revenue", "value2": "$416,161,000", "value3": "$391,035,000"},
                {"value1": "Net Income", "value2": "$112,010,000", "value3": "$93,736,000"},
            ]
        },
        "balanceSheetTable": {
            "rows": [
                {
                    "value1": "Short-Term Debt / Current Portion of Long-Term Debt",
                    "value2": "$20,329,000",
                },
                {"value1": "Long-Term Debt", "value2": "$78,328,000"},
                {"value1": "Total Equity", "value2": "$73,733,000"},
            ]
        },
        "financialRatiosTable": {
            "rows": [
                {"value1": "Profit Margin", "value2": "26.91506%"},
                {"value1": "After Tax ROE", "value2": "151.91298%"},
            ]
        },
    }
}


def _fetcher() -> DataFetcher:
    fetcher = DataFetcher()
    fetcher.demo_mode = False
    return fetcher


def _patch_endpoints(fetcher: DataFetcher, monkeypatch) -> None:
    """Route Nasdaq HTTP calls to the canned payloads above."""

    def fake_get_json(url, *args, **kwargs):
        if "/summary" in url:
            return SUMMARY_PAYLOAD
        if "/dividends" in url:
            return DIVIDENDS_PAYLOAD
        if "/financials" in url:
            return FINANCIALS_PAYLOAD
        if "/info" in url:
            return INFO_PAYLOAD
        raise AssertionError(f"unexpected URL: {url}")

    monkeypatch.setattr(fetcher, "_http_get_json", fake_get_json)


def test_nasdaq_fundamentals_populates_all_market_outlook_fields(monkeypatch):
    fetcher = _fetcher()
    _patch_endpoints(fetcher, monkeypatch)

    fundamentals = fetcher._download_nasdaq_fundamentals("AAPL")

    assert fundamentals["sector"] == "Technology"
    assert fundamentals["industry"] == "Computer Manufacturing"
    assert fundamentals["market_cap"] == 4_918_530_543_600
    assert fundamentals["dividend_yield"] == 0.0032
    assert fundamentals["pe_ratio"] == 55.07
    assert fundamentals["fifty_two_week_high"] == 345.34
    assert fundamentals["fifty_two_week_low"] == 243.42

    # Profit Margin / After Tax ROE come back as percentages in the payload.
    assert round(fundamentals["profit_margin"], 5) == 0.26915
    assert round(fundamentals["roe"], 5) == 1.51913

    # (20,329,000 + 78,328,000) / 73,733,000 * 100
    assert fundamentals["debt_to_equity"] == 133.8

    # (112,010,000 - 93,736,000) / 93,736,000
    assert round(fundamentals["earnings_growth"], 4) == 0.195

    # Beta is not published by Nasdaq; it comes from the historical returns.
    assert fundamentals["beta"] is None
    assert "note" not in fundamentals


def test_nasdaq_fundamentals_leaves_fields_empty_when_every_endpoint_fails(monkeypatch):
    fetcher = _fetcher()

    def failing_get_json(url, *args, **kwargs):
        raise RuntimeError("network down")

    monkeypatch.setattr(fetcher, "_http_get_json", failing_get_json)

    fundamentals = fetcher._download_nasdaq_fundamentals("AAPL")

    assert all(fundamentals.get(key) is None for key in fetcher.FUNDAMENTALS_FIELDS)
    assert fundamentals["ticker"] == "AAPL"
    assert "note" not in fundamentals


def test_fetch_fundamentals_flags_fallback_when_nothing_is_available(monkeypatch):
    """The UI banner depends on fetch_fundamentals adding a 'note' field."""
    fetcher = _fetcher()
    monkeypatch.setattr(fetcher, "_safe_fast_info", lambda stock: {})
    monkeypatch.setattr(fetcher, "_safe_info", lambda stock: {})
    monkeypatch.setattr(fetcher, "_download_nasdaq_fundamentals", lambda ticker: {})
    monkeypatch.setattr(fetcher, "_add_beta", lambda ticker, fields: None)

    fundamentals = fetcher.fetch_fundamentals("AAPL")

    assert fundamentals["note"].startswith("demo / fallback data")
    assert all(fundamentals.get(key) is None for key in fetcher.FUNDAMENTALS_FIELDS)


def test_fetch_fundamentals_fills_gaps_from_nasdaq(monkeypatch):
    """Values not returned by Yahoo are backfilled from Nasdaq."""
    fetcher = _fetcher()
    monkeypatch.setattr(fetcher, "_safe_fast_info", lambda stock: {})
    monkeypatch.setattr(fetcher, "_safe_info", lambda stock: {"trailingPE": 30.0})
    monkeypatch.setattr(fetcher, "_add_beta", lambda ticker, fields: fields.update({"beta": 1.23}))
    _patch_endpoints(fetcher, monkeypatch)

    fundamentals = fetcher.fetch_fundamentals("AAPL")

    # Yahoo value wins, Nasdaq fills the blanks.
    assert fundamentals["pe_ratio"] == 30.0
    assert fundamentals["market_cap"] == 4_918_530_543_600
    assert fundamentals["sector"] == "Technology"
    assert fundamentals["beta"] == 1.23
    assert "note" not in fundamentals


def test_nasdaq_value_parsers_handle_market_formats():
    fetcher = _fetcher()

    assert fetcher._parse_nasdaq_float("$298.01") == 298.01
    assert fetcher._parse_nasdaq_float("4,918,530,543,600") == 4_918_530_543_600
    assert fetcher._parse_nasdaq_float("N/A") is None
    assert fetcher._parse_nasdaq_float("--") is None

    assert fetcher._parse_nasdaq_percent("0.32%") == 0.0032
    assert fetcher._parse_nasdaq_percent("151.91298%") == 1.5191298
    assert fetcher._parse_nasdaq_percent("--") is None

    assert fetcher._parse_nasdaq_range_low_high("243.42 - 345.34") == (243.42, 345.34)
    assert fetcher._parse_nasdaq_range_low_high("N/A") == (None, None)
    assert fetcher._parse_nasdaq_range_high_low("$345.34/$243.42") == (345.34, 243.42)
    assert fetcher._parse_nasdaq_range_high_low("N/A") == (None, None)


def test_calculate_beta_matches_manual_covariance():
    fetcher = _fetcher()
    index = pd.date_range("2026-01-01", periods=80, freq="D")
    bench_returns = pd.Series([0.01 if i % 2 == 0 else -0.005 for i in range(80)], index=index)
    bench_prices = (1 + bench_returns).cumprod()
    stock_prices = (1 + bench_returns * 2).cumprod()

    beta = fetcher._calculate_beta(stock_prices, bench_prices)

    # the stock's daily returns are exactly 2x the benchmark's
    assert beta == 2.0


def test_calculate_beta_zero_for_uncorrelated_asset():
    fetcher = _fetcher()
    index = pd.date_range("2026-01-01", periods=80, freq="D")
    bench = pd.Series([1 + 0.01 if i % 2 == 0 else 1 - 0.005 for i in range(80)], index=index).cumprod()
    steps = pd.Series([1.0] * 80, index=index)

    beta = fetcher._calculate_beta(steps, bench)

    assert beta == 0.0


def test_calculate_beta_returns_none_for_flat_or_short_series():
    fetcher = _fetcher()
    index = pd.date_range("2026-01-01", periods=80, freq="D")
    series = pd.Series([0.01 if i % 2 == 0 else -0.005 for i in range(80)], index=index)

    assert fetcher._calculate_beta(None, series) is None
    assert fetcher._calculate_beta(series, None) is None

    flat = pd.Series([0.0] * 80, index=index)
    assert fetcher._calculate_beta(flat, flat) is None

    # Fewer than 60 overlapping observations is not enough for a stable beta.
    short_index = pd.date_range("2026-01-01", periods=10, freq="D")
    short = pd.Series([0.01 if i % 2 == 0 else -0.005 for i in range(10)], index=short_index)
    assert fetcher._calculate_beta(short, short) is None
