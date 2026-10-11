"""Data fetcher for stock data from Yahoo Finance."""

from concurrent.futures import ThreadPoolExecutor, TimeoutError as FutureTimeoutError
import json
import logging
import math
import time
from datetime import datetime, timedelta
from pathlib import Path
from typing import Any, Optional

import pandas as pd
import requests
import yfinance as yf

from config import (
    BETA_ASSETCLASS,
    BETA_BENCHMARK,
    BETA_PERIOD_DAYS,
    DATA_CACHE_DIR,
    DEMO_MODE,
    LOOKBACK_DAYS,
    YAHOO_CACHE_HOURS,
    YAHOO_TIMEOUT,
)

LOGGER = logging.getLogger(__name__)


class DataFetcher:
    """Fetch and cache stock data from Yahoo Finance."""

    def __init__(self):
        self.cache_dir = DATA_CACHE_DIR
        self.lookback_days = LOOKBACK_DAYS
        self.cache_hours = YAHOO_CACHE_HOURS
        self.timeout = YAHOO_TIMEOUT
        self.demo_mode = DEMO_MODE
        self.last_data_source = "unknown"
        self.last_fetch_at: Optional[str] = None
        self.last_fetch_error: Optional[str] = None
        # Memoized daily close series (used for beta) to avoid per-ticker refetches.
        self._closes_cache: dict[str, tuple[datetime, pd.Series]] = {}
        self.beta_benchmark = BETA_BENCHMARK
        self.beta_period_days = BETA_PERIOD_DAYS
        self.beta_assetclass = BETA_ASSETCLASS

    # Fundamentals fields exposed to the API/UI (see static/index.html [04]).
    FUNDAMENTALS_FIELDS = (
        "pe_ratio",
        "market_cap",
        "dividend_yield",
        "earnings_growth",
        "roe",
        "debt_to_equity",
        "profit_margin",
        "fifty_two_week_high",
        "fifty_two_week_low",
        "beta",
        "sector",
        "industry",
    )

    def _get_cache_path(self, ticker: str) -> Path:
        """Get cache file path for a ticker."""
        return self.cache_dir / f"{ticker.upper()}_history.json"

    def _is_cache_valid(self, ticker: str) -> bool:
        """Check if cached data is still valid."""
        cache_path = self._get_cache_path(ticker)
        if not cache_path.exists():
            return False

        cache_age = datetime.now() - datetime.fromtimestamp(cache_path.stat().st_mtime)
        return cache_age < timedelta(hours=self.cache_hours)

    def _normalize_history(self, data: pd.DataFrame) -> pd.DataFrame:
        """Normalize yfinance output so downstream code always sees standard OHLCV columns."""
        if isinstance(data.columns, pd.MultiIndex):
            data = data.copy()
            data.columns = data.columns.get_level_values(-1)

        if "Adj Close" in data.columns and "Close" not in data.columns:
            data = data.rename(columns={"Adj Close": "Close"})

        return data

    def _http_get_json(self, url: str, headers: dict[str, str] | None = None) -> dict[str, Any]:
        """Fetch JSON with browser-like headers."""
        default_headers = {
            "Accept": "application/json, text/plain, */*",
            "User-Agent": "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36",
            "Origin": "https://www.nasdaq.com",
            "Referer": "https://www.nasdaq.com/",
        }
        if headers:
            default_headers.update(headers)
        response = requests.get(url, headers=default_headers, timeout=self.timeout)
        response.raise_for_status()
        return response.json()

    def _download_nasdaq_history(
        self,
        ticker: str,
        start_date: datetime,
        end_date: datetime,
        assetclass: str = "stocks",
    ) -> pd.DataFrame:
        """Download history from Nasdaq's free public JSON API."""
        url = (
            f"https://api.nasdaq.com/api/quote/{ticker.upper()}/historical"
            f"?assetclass={assetclass}&fromdate={start_date:%Y-%m-%d}&todate={end_date:%Y-%m-%d}&limit=9999"
        )
        payload = self._http_get_json(url)
        rows = (((payload or {}).get("data") or {}).get("tradesTable") or {}).get("rows") or []
        if not rows:
            return pd.DataFrame()

        records: list[dict[str, Any]] = []
        for row in rows:
            try:
                records.append(
                    {
                        "Date": pd.to_datetime(row.get("date")),
                        "Open": self._parse_nasdaq_number(row.get("open")),
                        "High": self._parse_nasdaq_number(row.get("high")),
                        "Low": self._parse_nasdaq_number(row.get("low")),
                        "Close": self._parse_nasdaq_number(row.get("close")),
                        "Volume": self._parse_nasdaq_number(row.get("volume")),
                    }
                )
            except Exception:
                continue

        if not records:
            return pd.DataFrame()

        df = pd.DataFrame.from_records(records).dropna(subset=["Date"]).set_index("Date").sort_index()
        return df[[column for column in ["Open", "High", "Low", "Close", "Volume"] if column in df.columns]]

    @staticmethod
    def _parse_nasdaq_number(value: Any) -> float:
        """Parse Nasdaq numeric values such as '$298.01' or '85,962,200'."""
        if value in (None, "", "N/A", "na", "NA"):
            return float("nan")
        text = str(value).replace("$", "").replace(",", "").strip()
        if not text or text == "-":
            return float("nan")
        try:
            return float(text)
        except ValueError:
            return float("nan")

    @classmethod
    def _parse_nasdaq_float(cls, value: Any) -> Optional[float]:
        """Parse a Nasdaq numeric value into a float, or None when unavailable."""
        number = cls._parse_nasdaq_number(value)
        if number is None or math.isnan(number) or math.isinf(number):
            return None
        return float(number)

    @classmethod
    def _parse_nasdaq_percent(cls, value: Any) -> Optional[float]:
        """Parse Nasdaq percentage strings such as '0.32%' into a 0-1 fraction."""
        if value in (None, "", "N/A", "na", "NA", "--"):
            return None
        text = str(value).replace(",", "").replace("%", "").strip()
        if not text or text == "-":
            return None
        try:
            return float(text) / 100.0
        except ValueError:
            return None

    @classmethod
    def _parse_nasdaq_range_low_high(cls, value: Any) -> tuple[Optional[float], Optional[float]]:
        """Parse a Nasdaq 'low - high' range string (e.g. '243.42 - 345.34')."""
        text = str(value or "")
        if "-" not in text:
            return None, None
        low_text, high_text = text.split("-", 1)
        return cls._parse_nasdaq_float(low_text), cls._parse_nasdaq_float(high_text)

    @classmethod
    def _parse_nasdaq_range_high_low(cls, value: Any) -> tuple[Optional[float], Optional[float]]:
        """Parse a Nasdaq 'high / low' range string (e.g. '$345.34/$243.42')."""
        text = str(value or "")
        if "/" not in text:
            return None, None
        high_text, low_text = text.split("/", 1)
        return cls._parse_nasdaq_float(high_text), cls._parse_nasdaq_float(low_text)

    @staticmethod
    def _nasdaq_summary_value(summary_data: dict[str, Any], key: str) -> Any:
        """Read a value from Nasdaq's quote summary payload."""
        entry = (summary_data or {}).get(key) or {}
        return entry.get("value")

    @staticmethod
    def _nasdaq_table_rows(table: dict[str, Any]) -> dict[str, dict[str, Any]]:
        """Index a Nasdaq statement table by its row label (value1)."""
        rows = (table or {}).get("rows") or []
        return {row.get("value1"): row for row in rows if row.get("value1")}

    def _download_nasdaq_fundamentals(self, ticker: str) -> dict[str, Any]:
        """Aggregate free fundamental data from Nasdaq's public JSON API.

        Nasdaq's ``/info`` endpoint only exposes the 52-week range, so the
        remaining metrics are pulled from ``/summary``, ``/dividends`` and the
        annual ``/financials`` statement tables.
        """
        symbol = ticker.upper()
        fundamentals: dict[str, Any] = {
            "ticker": symbol,
            "pe_ratio": None,
            "market_cap": None,
            "dividend_yield": None,
            "earnings_growth": None,
            "roe": None,
            "debt_to_equity": None,
            "profit_margin": None,
            "fifty_two_week_high": None,
            "fifty_two_week_low": None,
            "beta": None,
            "sector": None,
            "industry": None,
            "long_name": None,
            "currency": None,
            "fetch_time": datetime.now().isoformat(),
        }
        for section in (
            self._nasdaq_quote_profile,
            self._nasdaq_dividend_profile,
            self._nasdaq_statement_profile,
        ):
            try:
                for key, value in section(symbol).items():
                    if value is not None:
                        fundamentals[key] = value
            except Exception as exc:  # noqa: BLE001
                LOGGER.debug(
                    "Nasdaq %s failed for %s: %s",
                    getattr(section, "__name__", section),
                    symbol,
                    exc,
                )
        return fundamentals

    def _nasdaq_quote_profile(self, symbol: str) -> dict[str, Any]:
        """Nasdaq quote info/summary -> name, sector, market cap, yield, 52w range."""
        profile: dict[str, Any] = {}
        try:
            payload = self._http_get_json(
                f"https://api.nasdaq.com/api/quote/{symbol}/info?assetclass=stocks"
            )
            data = (payload or {}).get("data") or {}
            profile["long_name"] = data.get("companyName") or None
            profile["currency"] = ((data.get("primaryData") or {}).get("currency")) or None
            range_text = ((data.get("keyStats") or {}).get("fiftyTwoWeekHighLow") or {}).get("value")
            low, high = self._parse_nasdaq_range_low_high(range_text)
            profile["fifty_two_week_low"] = low
            profile["fifty_two_week_high"] = high
        except Exception as exc:  # noqa: BLE001
            LOGGER.debug("Nasdaq quote info failed for %s: %s", symbol, exc)

        try:
            payload = self._http_get_json(
                f"https://api.nasdaq.com/api/quote/{symbol}/summary?assetclass=stocks"
            )
            summary_data = ((payload or {}).get("data") or {}).get("summaryData") or {}
            profile["sector"] = self._nasdaq_summary_value(summary_data, "Sector") or None
            profile["industry"] = self._nasdaq_summary_value(summary_data, "Industry") or None
            profile["market_cap"] = self._parse_nasdaq_float(
                self._nasdaq_summary_value(summary_data, "MarketCap")
            )
            profile["dividend_yield"] = self._parse_nasdaq_percent(
                self._nasdaq_summary_value(summary_data, "Yield")
            )
            if profile.get("fifty_two_week_high") is None:
                high, low = self._parse_nasdaq_range_high_low(
                    self._nasdaq_summary_value(summary_data, "FiftTwoWeekHighLow")
                )
                profile["fifty_two_week_high"] = high
                profile["fifty_two_week_low"] = low
        except Exception as exc:  # noqa: BLE001
            LOGGER.debug("Nasdaq quote summary failed for %s: %s", symbol, exc)

        return profile

    def _nasdaq_dividend_profile(self, symbol: str) -> dict[str, Any]:
        """Nasdaq dividends -> trailing P/E ratio and dividend yield."""
        profile: dict[str, Any] = {}
        try:
            payload = self._http_get_json(
                f"https://api.nasdaq.com/api/quote/{symbol}/dividends?assetclass=stocks"
            )
            data = (payload or {}).get("data") or {}
            for header in data.get("dividendHeaderValues") or []:
                if "p/e" in str(header.get("label") or "").lower():
                    profile["pe_ratio"] = self._parse_nasdaq_float(header.get("value"))
            profile["dividend_yield"] = self._parse_nasdaq_percent(data.get("yield"))
        except Exception as exc:  # noqa: BLE001
            LOGGER.debug("Nasdaq dividends failed for %s: %s", symbol, exc)
        return profile

    def _nasdaq_statement_profile(self, symbol: str) -> dict[str, Any]:
        """Nasdaq annual financials -> margins, ROE, debt/equity and earnings growth."""
        profile: dict[str, Any] = {}
        try:
            payload = self._http_get_json(
                f"https://api.nasdaq.com/api/company/{symbol}/financials?frequency=1"
            )
            data = (payload or {}).get("data") or {}

            ratios = self._nasdaq_table_rows(data.get("financialRatiosTable"))
            profile["profit_margin"] = self._parse_nasdaq_percent(
                (ratios.get("Profit Margin") or {}).get("value2")
            )
            roe_row = ratios.get("After Tax ROE") or ratios.get("Return on Equity") or {}
            profile["roe"] = self._parse_nasdaq_percent(roe_row.get("value2"))

            income = self._nasdaq_table_rows(data.get("incomeStatementTable"))
            net_income = income.get("Net Income") or {}
            latest = self._parse_nasdaq_float(net_income.get("value2"))
            prior = self._parse_nasdaq_float(net_income.get("value3"))
            if latest is not None and prior not in (None, 0):
                profile["earnings_growth"] = (latest - prior) / abs(prior)

            balance = self._nasdaq_table_rows(data.get("balanceSheetTable"))
            short_term_debt = self._parse_nasdaq_float(
                (balance.get("Short-Term Debt / Current Portion of Long-Term Debt") or {}).get("value2")
            )
            long_term_debt = self._parse_nasdaq_float(
                (balance.get("Long-Term Debt") or {}).get("value2")
            )
            equity = self._parse_nasdaq_float((balance.get("Total Equity") or {}).get("value2"))
            total_debt = (short_term_debt or 0.0) + (long_term_debt or 0.0)
            if equity is not None and equity > 0 and total_debt > 0:
                profile["debt_to_equity"] = round(total_debt / equity * 100, 2)
        except Exception as exc:  # noqa: BLE001
            LOGGER.debug("Nasdaq financials failed for %s: %s", symbol, exc)
        return profile

    def _fetch_price_closes(self, symbol: str, days: int) -> pd.Series:
        """Return daily closes for a symbol over `days`, memoized for a few hours."""
        cached = self._closes_cache.get(symbol)
        if cached is not None:
            fetched_at, series = cached
            if (datetime.now() - fetched_at) < timedelta(hours=6):
                return series

        if self.demo_mode:
            return pd.Series(dtype=float)

        end_date = datetime.now()
        start_date = end_date - timedelta(days=int(days) + 15)
        frame = pd.DataFrame()
        for assetclass in (self.beta_assetclass, "etf"):
            try:
                frame = self._download_nasdaq_history(symbol, start_date, end_date, assetclass=assetclass)
            except Exception as exc:  # noqa: BLE001
                LOGGER.debug("Price history failed for %s (%s): %s", symbol, assetclass, exc)
                frame = pd.DataFrame()
            if frame is not None and not frame.empty:
                break

        if frame is None or frame.empty or "Close" not in frame:
            return pd.Series(dtype=float)

        series = frame["Close"].dropna().sort_index()
        self._closes_cache[symbol] = (datetime.now(), series)
        return series

    @staticmethod
    def _calculate_beta(asset_closes: pd.Series, benchmark_closes: pd.Series) -> Optional[float]:
        """Compute beta of an asset against a benchmark from daily close series."""
        try:
            asset = pd.Series(asset_closes).dropna().astype(float)
            benchmark = pd.Series(benchmark_closes).dropna().astype(float)
            asset.index = pd.to_datetime(asset.index)
            benchmark.index = pd.to_datetime(benchmark.index)
            asset = asset[~asset.index.duplicated(keep="last")].sort_index()
            benchmark = benchmark[~benchmark.index.duplicated(keep="last")].sort_index()

            aligned = pd.concat(
                [asset.rename("asset"), benchmark.rename("benchmark")], axis=1, join="inner"
            ).dropna()
            if len(aligned) < 60:
                return None

            asset_returns = aligned["asset"].pct_change().dropna()
            benchmark_returns = aligned["benchmark"].pct_change().dropna()
            variance = float(benchmark_returns.var())
            if not math.isfinite(variance) or variance <= 0:
                return None

            covariance = float(asset_returns.cov(benchmark_returns))
            if not math.isfinite(covariance):
                return None
            return round(covariance / variance, 2)
        except Exception as exc:  # noqa: BLE001
            LOGGER.debug("Beta calculation failed: %s", exc)
            return None

    def _add_beta(self, ticker: str, fields: dict[str, Any]) -> None:
        """Fill the beta field from daily returns versus the benchmark ETF."""
        symbol = ticker.upper()
        try:
            benchmark = self._fetch_price_closes(self.beta_benchmark, self.beta_period_days)
            if benchmark.empty:
                return
            asset_closes = self._fetch_price_closes(symbol, self.beta_period_days)
            if asset_closes.empty:
                asset_closes = self.fetch_historical_data(ticker, use_cache=True)
                if asset_closes is None or asset_closes.empty or "Close" not in asset_closes:
                    return
                asset_closes = asset_closes["Close"]
            beta = self._calculate_beta(asset_closes, benchmark)
            if beta is not None:
                fields["beta"] = beta
        except Exception as exc:  # noqa: BLE001
            LOGGER.debug("Beta enrichment failed for %s: %s", ticker, exc)


    def _download_yahoo_history(self, ticker: str, start_date: datetime, end_date: datetime, lookback_days: int | None = None) -> pd.DataFrame:
        """Download history with a timeout and a fallback strategy."""
        stock = yf.Ticker(ticker)
        history = None
        period_days = max(int(lookback_days or self.lookback_days), 1)

        attempts: list[tuple[str, dict[str, Any]]] = [
            (
                "download",
                {
                    "tickers": ticker,
                    "period": f"{period_days}d",
                    "interval": "1d",
                    "auto_adjust": False,
                    "actions": True,
                    "progress": False,
                    "threads": False,
                },
            ),
            (
                "history",
                {
                    "start": start_date,
                    "end": end_date,
                    "auto_adjust": False,
                    "actions": True,
                },
            ),
        ]

        for method_name, kwargs in attempts:
            for attempt in range(3):
                try:
                    with ThreadPoolExecutor(max_workers=1) as executor:
                        if method_name == "download":
                            future = executor.submit(yf.download, **kwargs)
                        else:
                            future = executor.submit(stock.history, **kwargs)
                        history = future.result(timeout=self.timeout)

                    if history is not None and not history.empty:
                        history = self._normalize_history(history)
                        return history

                    LOGGER.debug("Yahoo returned empty %s data for %s on attempt %s", method_name, ticker, attempt + 1)
                    time.sleep(1)
                except FutureTimeoutError:
                    LOGGER.warning("Yahoo fetch timed out for %s via %s (attempt %s/3)", ticker, method_name, attempt + 1)
                    if attempt < 2:
                        time.sleep(2)
                        continue
                    raise TimeoutError(f"Yahoo Finance request timed out after {self.timeout}s")
                except Exception:
                    if attempt < 2:
                        time.sleep(2)
                        continue
                    raise

        return history if history is not None else pd.DataFrame()

    def fetch_historical_data(self, ticker: str, use_cache: bool = True, min_points: int = 0) -> Optional[pd.DataFrame]:
        """Fetch historical price and volume data.

        min_points: when > 0, extend the lookback window (and treat a cached
        frame that is too short as invalid) so the result covers at least that
        many trading days — used by the dashboard chart for long horizons.
        """
        lookback_days = self.lookback_days
        if min_points:
            # Trading days → calendar days (~1.45x) plus slack for holidays.
            lookback_days = max(lookback_days, int(min_points * 1.6) + 10)

        if use_cache and self._is_cache_valid(ticker):
            try:
                cached = self._load_from_cache(ticker)
                if cached is not None and (not min_points or len(cached) >= min_points):
                    return cached
            except Exception as exc:
                LOGGER.warning("Cache load failed for %s: %s", ticker, exc)

        end_date = datetime.now()
        start_date = end_date - timedelta(days=lookback_days)

        if self.demo_mode:
            data = self._generate_mock_data(ticker, start_date, end_date)
            if data is not None:
                self.last_data_source = "demo"
                self.last_fetch_at = datetime.now().isoformat()
                self.last_fetch_error = None
                if use_cache:
                    self._save_to_cache(ticker, data, source="demo")
            return data

        try:
            data = self._download_yahoo_history(ticker, start_date, end_date, lookback_days=lookback_days)

            if data is None or data.empty:
                try:
                    data = self._download_nasdaq_history(ticker, start_date, end_date)
                except Exception as nasdaq_exc:
                    LOGGER.warning("Nasdaq fetch failed for %s: %s", ticker, nasdaq_exc)
                    data = pd.DataFrame()

                if data is None or data.empty:
                    self.last_data_source = "demo"
                    self.last_fetch_at = datetime.now().isoformat()
                    self.last_fetch_error = "Yahoo returned empty/invalid history"
                    return self._generate_mock_data(ticker, start_date, end_date)

                self.last_data_source = "nasdaq"
                self.last_fetch_at = datetime.now().isoformat()
                self.last_fetch_error = None
                if use_cache:
                    self._save_to_cache(ticker, data, source="nasdaq")
                return data

            required_cols = ["Open", "High", "Low", "Close", "Volume"]
            missing_cols = [column for column in required_cols if column not in data.columns]
            if missing_cols:
                try:
                    data = self._download_nasdaq_history(ticker, start_date, end_date)
                except Exception as nasdaq_exc:
                    LOGGER.warning("Nasdaq fetch failed for %s: %s", ticker, nasdaq_exc)
                    data = pd.DataFrame()

                if data is None or data.empty:
                    self.last_data_source = "demo"
                    self.last_fetch_at = datetime.now().isoformat()
                    self.last_fetch_error = f"Yahoo missing required columns: {missing_cols}"
                    return self._generate_mock_data(ticker, start_date, end_date)

                self.last_data_source = "nasdaq"
                self.last_fetch_at = datetime.now().isoformat()
                self.last_fetch_error = None
                if use_cache:
                    self._save_to_cache(ticker, data, source="nasdaq")
                return data

            data = data.sort_index()
            if use_cache:
                self._save_to_cache(ticker, data, source="yahoo")

            self.last_data_source = "yahoo"
            self.last_fetch_at = datetime.now().isoformat()
            self.last_fetch_error = None
            return data
        except Exception as exc:
            LOGGER.warning("Error fetching data for %s: %s", ticker, exc)
            self.last_data_source = "demo"
            self.last_fetch_at = datetime.now().isoformat()
            self.last_fetch_error = str(exc)
            return self._generate_mock_data(ticker, start_date, end_date)

    def _generate_mock_data(self, ticker: str, start_date, end_date) -> Optional[pd.DataFrame]:
        """Generate mock OHLCV data for demonstration purposes."""
        try:
            dates = pd.date_range(start=start_date, end=end_date, freq="D")
            base_price = 150.0
            return pd.DataFrame(
                {
                    "Open": [base_price + (i % 10) - 5 for i in range(len(dates))],
                    "High": [base_price + 5 + (i % 10) - 5 for i in range(len(dates))],
                    "Low": [base_price - 5 + (i % 10) - 5 for i in range(len(dates))],
                    "Close": [base_price + 2 + (i % 10) - 5 for i in range(len(dates))],
                    "Volume": [1_000_000 + (i * 10_000) % 5_000_000 for i in range(len(dates))],
                    "Dividends": [0.0] * len(dates),
                    "Stock Splits": [0.0] * len(dates),
                },
                index=dates,
            )
        except Exception as exc:
            LOGGER.error("Failed to generate mock data for %s: %s", ticker, exc)
            return None

    def _safe_fast_info(self, stock: yf.Ticker) -> dict[str, Any]:
        """Read yfinance fast_info without letting transient failures escape."""
        try:
            fast_info = getattr(stock, "fast_info", None)
            return dict(fast_info) if fast_info is not None else {}
        except Exception:
            return {}

    def _safe_info(self, stock: yf.Ticker) -> dict[str, Any]:
        """Read yfinance info without letting transient failures escape."""
        try:
            info = stock.info or {}
            return dict(info)
        except Exception:
            try:
                getter = getattr(stock, "get_info", None)
                return dict(getter()) if callable(getter) else {}
            except Exception:
                return {}

    def fetch_fundamentals(self, ticker: str) -> dict:
        """Fetch fundamental data (P/E, Market Cap, Dividend Yield, etc.)."""
        stock = yf.Ticker(ticker)
        fast_info = self._safe_fast_info(stock)
        info = self._safe_info(stock)

        fundamentals = {
            "ticker": ticker.upper(),
            "pe_ratio": info.get("trailingPE") or info.get("forwardPE"),
            "market_cap": info.get("marketCap") or fast_info.get("market_cap") or fast_info.get("marketCap"),
            "dividend_yield": info.get("dividendYield") or fast_info.get("dividendYield"),
            "earnings_growth": info.get("earningsGrowth"),
            "roe": info.get("returnOnEquity"),
            "debt_to_equity": info.get("debtToEquity"),
            "profit_margin": info.get("profitMargins"),
            "fifty_two_week_high": info.get("fiftyTwoWeekHigh") or fast_info.get("yearHigh"),
            "fifty_two_week_low": info.get("fiftyTwoWeekLow") or fast_info.get("yearLow"),
            "beta": info.get("beta"),
            "sector": info.get("sector"),
            "industry": info.get("industry"),
            "long_name": info.get("longName") or info.get("shortName") or ticker.upper(),
            "currency": info.get("currency") or fast_info.get("currency") or "USD",
            "fetch_time": datetime.now().isoformat(),
        }

        # Yahoo frequently rate-limits `info`/`quoteSummary`; fill any remaining
        # gap from Nasdaq's free public JSON API so the UI never shows blank rows.
        if any(fundamentals.get(key) is None for key in self.FUNDAMENTALS_FIELDS):
            try:
                nasdaq = self._download_nasdaq_fundamentals(ticker)
            except Exception as exc:
                LOGGER.warning("Nasdaq fundamentals failed for %s: %s", ticker, exc)
                nasdaq = {}
            for field in self.FUNDAMENTALS_FIELDS:
                if fundamentals.get(field) is None and nasdaq.get(field) is not None:
                    fundamentals[field] = nasdaq[field]
            if nasdaq.get("long_name"):
                fundamentals["long_name"] = nasdaq["long_name"]
            if nasdaq.get("currency"):
                fundamentals["currency"] = nasdaq["currency"]

        if fundamentals.get("beta") is None:
            self._add_beta(ticker, fundamentals)

        fundamentals["fetch_time"] = datetime.now().isoformat()
        if all(fundamentals.get(key) is None for key in self.FUNDAMENTALS_FIELDS):
            # The UI shows a warning banner when this 'note' field is present.
            fundamentals["note"] = "demo / fallback data — fundamental fetch failed"
            self.last_fetch_error = self.last_fetch_error or (
                "Fundamentals unavailable from Yahoo and Nasdaq"
            )
        return fundamentals

    def _save_to_cache(self, ticker: str, data: pd.DataFrame, source: str = "yahoo") -> None:
        """Save data to cache."""
        cache_path = self._get_cache_path(ticker)
        payload = {
            "source": source,
            "saved_at": datetime.now().isoformat(),
            "fetch_error": self.last_fetch_error,
            "data": json.loads(data.to_json(date_format="iso", orient="split")),
        }
        with cache_path.open("w", encoding="utf-8") as file_handle:
            json.dump(payload, file_handle)

    def _load_from_cache(self, ticker: str) -> pd.DataFrame:
        """Load data from cache."""
        cache_path = self._get_cache_path(ticker)

        with cache_path.open("r", encoding="utf-8") as file_handle:
            payload = json.load(file_handle)

        if isinstance(payload, dict) and "data" in payload and "source" in payload:
            split = payload["data"]
            df = pd.DataFrame(split["data"], columns=split["columns"])
            df.index = pd.to_datetime(split["index"])
            self.last_data_source = str(payload.get("source") or "unknown")
            self.last_fetch_at = payload.get("saved_at")
            self.last_fetch_error = payload.get("fetch_error")
            return df

        self.last_data_source = "unknown"
        self.last_fetch_at = datetime.fromtimestamp(cache_path.stat().st_mtime).isoformat()
        self.last_fetch_error = None
        return pd.read_json(cache_path)

    def get_last_data_source(self) -> str:
        """Return the source used by the latest successful historical fetch."""
        return self.last_data_source

    def get_last_fetch_at(self) -> Optional[str]:
        """Return ISO timestamp for the latest successful historical fetch."""
        return self.last_fetch_at

    def get_last_fetch_error(self) -> Optional[str]:
        """Return the latest historical fetch error message, if any."""
        return self.last_fetch_error