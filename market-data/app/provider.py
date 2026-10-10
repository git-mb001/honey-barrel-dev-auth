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
        # Full five-year history requires a plan that grants outputsize=full.
        payload = self.query("TIME_SERIES_DAILY", symbol, outputsize="full")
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
