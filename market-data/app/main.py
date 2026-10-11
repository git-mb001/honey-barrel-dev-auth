from contextlib import asynccontextmanager
from datetime import date
from pathlib import Path
import hmac
import io
import pandas as pd
from fastapi import FastAPI, Header, HTTPException, Query, Response
from apscheduler.schedulers.background import BackgroundScheduler
from .config import API_TOKEN, STORAGE, TIMEZONE, SYNC_HOUR, SYNC_MINUTE, TICKERS
from .storage import load_prices, load_fundamentals, read_json
from .service import sync_all

scheduler = BackgroundScheduler(timezone=TIMEZONE)

def require_token(x_api_key: str | None):
    if not API_TOKEN:
        raise HTTPException(status_code=503, detail="MARKET_DATA_API_TOKEN is not configured")
    if not x_api_key or not hmac.compare_digest(x_api_key, API_TOKEN):
        raise HTTPException(status_code=401, detail="Invalid or missing X-API-Key")

@asynccontextmanager
async def lifespan(app: FastAPI):
    scheduler.add_job(
        sync_all, "cron", hour=SYNC_HOUR, minute=SYNC_MINUTE,
        id="daily-market-data-sync", replace_existing=True, max_instances=1,
        coalesce=True,
    )
    scheduler.start()
    yield
    scheduler.shutdown(wait=False)

app = FastAPI(title="Honey Barrel Market Data", version="0.1.0", lifespan=lifespan)

@app.get("/health")
def health():
    return {"status": "ok", "service": "market-data"}

@app.get("/v1/tickers")
def tickers(x_api_key: str | None = Header(default=None)):
    require_token(x_api_key)
    statuses = {}
    for symbol in TICKERS:
        statuses[symbol] = read_json(STORAGE / "metadata" / f"{symbol}.json", {})
        statuses[symbol]["sync"] = read_json(STORAGE / "metadata" / f"{symbol}.sync.json", {})
    return {"tickers": TICKERS, "status": statuses}

@app.post("/v1/sync")
def trigger_sync(x_api_key: str | None = Header(default=None)):
    require_token(x_api_key)
    return sync_all()

def _get_frame(symbol: str, start: date | None, end: date | None, limit: int | None):
    symbol = symbol.upper()
    if not symbol.replace(".", "").replace("-", "").isalnum():
        raise HTTPException(status_code=400, detail="Invalid ticker format")
    try:
        frame = load_prices(symbol)
    except FileNotFoundError as exc:
        raise HTTPException(status_code=404, detail=str(exc)) from exc
    if start:
        frame = frame[frame["date"].astype(str) >= start.isoformat()]
    if end:
        frame = frame[frame["date"].astype(str) <= end.isoformat()]
    if limit:
        frame = frame.tail(limit)
    return frame

@app.get("/v1/prices/{symbol}")
def prices(
    symbol: str,
    start: date | None = None,
    end: date | None = None,
    limit: int | None = Query(default=None, ge=1, le=10000),
    x_api_key: str | None = Header(default=None),
):
    require_token(x_api_key)
    frame = _get_frame(symbol, start, end, limit)
    frame["date"] = frame["date"].astype(str)
    return {"symbol": symbol.upper(), "count": len(frame), "data": frame.to_dict(orient="records")}

@app.get("/v1/prices/{symbol}/csv")
def prices_csv(symbol: str, x_api_key: str | None = Header(default=None)):
    require_token(x_api_key)
    frame = _get_frame(symbol, None, None, None)
    csv = frame.to_csv(index=False)
    return Response(content=csv, media_type="text/csv",
                    headers={"Content-Disposition": f'attachment; filename="{symbol.upper()}-daily.csv"'})

@app.get("/v1/bundle/manifest")
def bundle_manifest(x_api_key: str | None = Header(default=None)):
    """List every cached daily.csv so forecast jobs can plan downloads."""
    require_token(x_api_key)
    items = []
    prices_root = STORAGE / "prices"
    if prices_root.is_dir():
        for csv_path in sorted(prices_root.glob("*/daily.csv")):
            symbol = csv_path.parent.name.upper()
            meta = read_json(STORAGE / "metadata" / f"{symbol}.json", {})
            try:
                size = csv_path.stat().st_size
                mtime = csv_path.stat().st_mtime
            except OSError:
                size, mtime = 0, 0.0
            items.append({
                "symbol": symbol,
                "csv": f"/v1/prices/{symbol}/csv",
                "rows": meta.get("price_rows"),
                "first_date": meta.get("first_date"),
                "last_date": meta.get("last_date"),
                "bytes": size,
                "mtime": mtime,
            })
    return {"count": len(items), "items": items}


@app.get("/v1/bundle/csv")
def bundle_csv(x_api_key: str | None = Header(default=None)):
    """Download all cached daily.csv files as one zip (long-term forecast input)."""
    require_token(x_api_key)
    import zipfile
    buf = io.BytesIO()
    names: list[str] = []
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as zf:
        prices_root = STORAGE / "prices"
        if prices_root.is_dir():
            for csv_path in sorted(prices_root.glob("*/daily.csv")):
                symbol = csv_path.parent.name.upper()
                try:
                    zf.write(csv_path, arcname=f"{symbol}-daily.csv")
                    names.append(symbol)
                except OSError:
                    continue
    if not names:
        raise HTTPException(status_code=404, detail="No cached CSV files; run sync first")
    buf.seek(0)
    return Response(content=buf.read(), media_type="application/zip",
                    headers={"Content-Disposition": 'attachment; filename="market-data-daily-csv.zip"'})

@app.get("/v1/prices/{symbol}/parquet")
def prices_parquet(symbol: str, x_api_key: str | None = Header(default=None)):
    require_token(x_api_key)
    path = STORAGE / "prices" / symbol.upper() / "daily.parquet"
    if not path.exists():
        raise HTTPException(status_code=404, detail="No cached Parquet file")
    return Response(content=path.read_bytes(), media_type="application/vnd.apache.parquet",
                    headers={"Content-Disposition": f'attachment; filename="{symbol.upper()}-daily.parquet"'})

@app.get("/v1/fundamentals/{symbol}")
def fundamentals(symbol: str, x_api_key: str | None = Header(default=None)):
    require_token(x_api_key)
    try:
        data = load_fundamentals(symbol.upper())
    except FileNotFoundError as exc:
        raise HTTPException(status_code=404, detail=str(exc)) from exc
    return {"symbol": symbol.upper(), "data": data}
