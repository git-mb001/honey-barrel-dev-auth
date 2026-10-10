from datetime import datetime, timezone
from .config import TICKERS, STORAGE
from .provider import AlphaVantage
from .storage import prices_from_payload, persist_symbol, write_json

def sync_one(symbol: str) -> dict:
    started = datetime.now(timezone.utc).isoformat()
    try:
        provider = AlphaVantage()
        raw = provider.daily_prices(symbol)
        frame = prices_from_payload(raw, symbol)
        fundamentals = provider.fundamentals(symbol)
        metadata = persist_symbol(symbol, raw, frame, fundamentals)
        result = {"symbol": symbol, "status": "ok", "started_at_utc": started, **metadata}
    except Exception as exc:
        result = {
            "symbol": symbol, "status": "error", "started_at_utc": started,
            "error": f"{type(exc).__name__}: {exc}",
        }
    write_json(STORAGE / "metadata" / f"{symbol}.sync.json", result)
    return result

def sync_all() -> dict:
    results = [sync_one(symbol) for symbol in TICKERS]
    summary = {
        "started_at_utc": datetime.now(timezone.utc).isoformat(),
        "configured_tickers": TICKERS,
        "successes": sum(1 for r in results if r["status"] == "ok"),
        "failures": sum(1 for r in results if r["status"] != "ok"),
        "results": results,
    }
    write_json(STORAGE / "metadata" / "last_sync.json", summary)
    return summary
