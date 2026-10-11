import datetime as _dt
import time
import requests
from .config import API_KEY, AV_BASE_URL, REQUEST_TIMEOUT, REQUEST_DELAY_SECONDS

class ProviderError(RuntimeError):
    pass

_LAST_CALL = 0.0

class AlphaVantage:
    def __init__(self):
        if not API_KEY:
            raise ProviderError("ALPHA_VANTAGE_API_KEY is not configured")
        self.session = requests.Session()

    def query(self, function: str, symbol: str, **extra_params) -> dict:
        global _LAST_CALL
        wait = REQUEST_DELAY_SECONDS - (time.monotonic() - _LAST_CALL)
        if wait > 0:
            time.sleep(wait)
        try:
            response = self.session.get(
                AV_BASE_URL,
                params={"function": function, "symbol": symbol, "apikey": API_KEY, **extra_params},
                timeout=REQUEST_TIMEOUT,
            )
            _LAST_CALL = time.monotonic()
            response.raise_for_status()
            payload = response.json()
        except (requests.RequestException, ValueError) as exc:
            raise ProviderError(f"{function} request failed for {symbol}: {exc}") from exc

        # AV often returns quota/error information with HTTP 200.
        for key in ("Error Message", "Information", "Note"):
            if key in payload:
                raise ProviderError(f"{function} for {symbol}: {payload[key]}")
        if not isinstance(payload, dict) or not payload:
            raise ProviderError(f"{function} for {symbol}: empty/invalid response")
        return payload

    def daily_prices(self, symbol: str) -> dict:
        # outputsize=full is premium-only on free Alpha Vantage keys; compact
        # returns the latest ~100 trading days which is enough for the cache.
        payload = self.query("TIME_SERIES_DAILY", symbol, outputsize="compact")
        if "Time Series (Daily)" not in payload:
            raise ProviderError(f"TIME_SERIES_DAILY returned no daily series for {symbol}")
        return payload

    def fundamentals(self, symbol: str) -> dict:
        result = {}
        for name, function in (
            ("overview", "OVERVIEW"),
            ("income_statement", "INCOME_STATEMENT"),
            ("balance_sheet", "BALANCE_SHEET"),
            ("cash_flow", "CASH_FLOW"),
        ):
            result[name] = self.query(function, symbol)
        return result


class YahooFinance:
    """Fallback provider using Yahoo's public chart API (no key / no crumb).

    Used when Alpha Vantage hits its 25 req/day free-tier limit. Returns a
    payload shaped exactly like Alpha Vantage's TIME_SERIES_DAILY so the
    existing storage.prices_from_payload() validation path is reused as-is.
    Fundamentals are not available here — they stay best-effort / skipped.
    """

    CHART_URL = "https://query1.finance.yahoo.com/v8/finance/chart/{symbol}"

    def __init__(self):
        self.session = requests.Session()
        self.session.headers.update({"User-Agent": "Mozilla/5.0"})

    def daily_prices(self, symbol: str) -> dict:
        try:
            response = self.session.get(
                self.CHART_URL.format(symbol=symbol),
                params={"interval": "1d", "range": "5y"},
                timeout=REQUEST_TIMEOUT,
            )
            response.raise_for_status()
            payload = response.json()
        except (requests.RequestException, ValueError) as exc:
            raise ProviderError(f"Yahoo chart request failed for {symbol}: {exc}") from exc

        try:
            block = payload["chart"]["result"][0]
            timestamps = block["timestamp"]
            quote = block["indicators"]["quote"][0]
            opens = quote["open"]
            highs = quote["high"]
            lows = quote["low"]
            closes = quote["close"]
            volumes = quote["volume"]
            gmt_offset = block["meta"].get("gmtoffset", 0)
        except (KeyError, IndexError, TypeError) as exc:
            raise ProviderError(f"Yahoo chart payload invalid for {symbol}: {exc}") from exc

        series = {}
        for ts, o, h, l, c, v in zip(timestamps, opens, highs, lows, closes, volumes):
            if o is None or h is None or l is None or c is None or v is None:
                continue  # Yahoo emits nulls for non-trading/gap days.
            day = _dt.datetime.fromtimestamp(ts + gmt_offset, tz=_dt.timezone.utc).date().isoformat()
            series[day] = {
                "1. open": o,
                "2. high": h,
                "3. low": l,
                "4. close": c,
                "5. volume": v,
            }
        if not series:
            raise ProviderError(f"Yahoo chart returned no daily series for {symbol}")
        return {"Time Series (Daily)": series}
