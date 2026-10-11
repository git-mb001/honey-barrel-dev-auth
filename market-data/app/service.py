from datetime import datetime, timezone
from .config import TICKERS, STORAGE
from .provider import AlphaVantage, YahooFinance, ProviderError
from .storage import prices_from_payload, persist_symbol, write_json

def sync_one(symbol: str) -> dict:
    started = datetime.now(timezone.utc).isoformat()
    try:
        # Primary: Alpha Vantage (also supplies fundamentals).
        # Fallback: Yahoo chart API when AV hits its 25 req/day free limit or
        # otherwise fails, so price sync still succeeds for every ticker.
        provider = AlphaVantage()
        provider_name = "alpha_vantage"
        try:
            raw = provider.daily_prices(symbol)
        except ProviderError as av_exc:
            yahoo = YahooFinance()
            raw = yahoo.daily_prices(symbol)
            provider_name = "yahoo_finance"
            provider = None  # no fundamentals on the Yahoo fallback
            av_note = f"alpha_vantage failed, used yahoo_finance: {av_exc}"
        frame = prices_from_payload(raw, symbol)
        # Fundamentals are best-effort: several AV endpoints are premium-only
        # on free keys. Persist prices first so /v1/prices works regardless.
        metadata = persist_symbol(symbol, raw, frame, {})
        fundamentals: dict = {}
        fund_errors: list[str] = []
        if provider_name == "yahoo_finance":
            fund_errors.append(av_note)
        else:
            try:
                fundamentals = provider.fundamentals(symbol)
            except Exception as exc:
                fund_errors.append(f"{type(exc).__name__}: {exc}")
            if fundamentals:
                try:
                    metadata = persist_symbol(symbol, raw, frame, fundamentals)
                except Exception as exc:
                    fund_errors.append(f"persist fundamentals: {type(exc).__name__}: {exc}")
        result = {"symbol": symbol, "status": "ok", "provider": provider_name,
                  "started_at_utc": started, **metadata}
        if fund_errors:
            result["fundamentals_warning"] = "; ".join(fund_errors)
            result["fundamentals"] = "skipped (premium endpoint on free key)" if not fundamentals else "partial"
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
