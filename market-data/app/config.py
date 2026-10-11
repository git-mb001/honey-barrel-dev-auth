import os
from pathlib import Path

def csv_env(name: str, default: str = "") -> list[str]:
    # Accept both "A,B,C" and "A B C" separators; dedupe, preserve order.
    raw = os.getenv(name, default)
    parts = [item.strip().upper() for chunk in raw.split(",") for item in chunk.split()]
    seen: set[str] = set()
    out: list[str] = []
    for item in parts:
        if item and item not in seen:
            seen.add(item)
            out.append(item)
    return out

API_KEY = os.getenv("ALPHA_VANTAGE_API_KEY", "").strip()
TICKERS = csv_env("MARKET_DATA_TICKERS", "AAPL,MSFT,NVDA")
HISTORY_YEARS = max(1, min(int(os.getenv("MARKET_DATA_HISTORY_YEARS", "5")), 30))
STORAGE = Path(os.getenv("MARKET_DATA_STORAGE", "/data"))
TIMEZONE = os.getenv("MARKET_DATA_TIMEZONE", "Europe/Warsaw")
SYNC_HOUR = max(0, min(int(os.getenv("MARKET_DATA_SYNC_HOUR", "1")), 23))
SYNC_MINUTE = max(0, min(int(os.getenv("MARKET_DATA_SYNC_MINUTE", "15")), 59))
API_TOKEN = os.getenv("MARKET_DATA_API_TOKEN", "").strip()
AV_BASE_URL = "https://www.alphavantage.co/query"
REQUEST_TIMEOUT = int(os.getenv("MARKET_DATA_REQUEST_TIMEOUT", "30"))
REQUEST_DELAY_SECONDS = float(os.getenv("MARKET_DATA_REQUEST_DELAY_SECONDS", "12"))
