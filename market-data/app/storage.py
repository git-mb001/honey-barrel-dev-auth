import json
import os
import tempfile
from datetime import date
from pathlib import Path
import pandas as pd
from .config import STORAGE, HISTORY_YEARS

PRICE_COLUMNS = ["date", "open", "high", "low", "close", "volume"]

def _atomic_bytes(path: Path, content: bytes):
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temp_name = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(content)
            handle.flush()
            os.fsync(handle.fileno())
        # mkstemp creates 0600; relax to 0644 so host users (e.g. git) can read.
        os.chmod(temp_name, 0o644)
        os.replace(temp_name, path)
    finally:
        if os.path.exists(temp_name):
            os.unlink(temp_name)

def write_json(path: Path, obj):
    _atomic_bytes(path, (json.dumps(obj, indent=2, ensure_ascii=False, default=str) + "\n").encode())

def read_json(path: Path, default=None):
    if not path.exists():
        return default
    with path.open(encoding="utf-8") as handle:
        return json.load(handle)

def prices_from_payload(payload: dict, symbol: str) -> pd.DataFrame:
    series = payload["Time Series (Daily)"]
    rows = []
    for day, values in series.items():
        rows.append({
            "date": day,
            "open": values.get("1. open"),
            "high": values.get("2. high"),
            "low": values.get("3. low"),
            "close": values.get("4. close"),
            "volume": values.get("5. volume"),
        })
    frame = pd.DataFrame(rows, columns=PRICE_COLUMNS)
    if frame.empty:
        raise ValueError(f"{symbol}: provider returned zero price rows")
    frame["date"] = pd.to_datetime(frame["date"], errors="coerce").dt.date
    for col in ["open", "high", "low", "close", "volume"]:
        frame[col] = pd.to_numeric(frame[col], errors="coerce")
    if frame.isna().any().any():
        raise ValueError(f"{symbol}: null/invalid values detected")
    if frame["date"].duplicated().any():
        raise ValueError(f"{symbol}: duplicate trading dates detected")
    if (frame[["open", "high", "low", "close"]] <= 0).any().any():
        raise ValueError(f"{symbol}: non-positive price detected")
    if (frame["volume"] < 0).any():
        raise ValueError(f"{symbol}: negative volume detected")
    if (frame["high"] < frame[["open", "close", "low"]].max(axis=1)).any():
        raise ValueError(f"{symbol}: high violates OHLC constraints")
    if (frame["low"] > frame[["open", "close", "high"]].min(axis=1)).any():
        raise ValueError(f"{symbol}: low violates OHLC constraints")
    cutoff = date.today().replace(year=date.today().year - HISTORY_YEARS)
    frame = frame[frame["date"] >= cutoff].sort_values("date").reset_index(drop=True)
    if frame.empty:
        raise ValueError(f"{symbol}: no rows remain inside {HISTORY_YEARS}-year window")
    return frame

def persist_symbol(symbol: str, raw_prices: dict, frame: pd.DataFrame, fundamentals: dict):
    root = STORAGE
    raw_dir = root / "raw" / "alpha_vantage" / symbol
    prices_dir = root / "prices" / symbol
    fundamentals_dir = root / "fundamentals" / symbol
    write_json(raw_dir / "daily.json", raw_prices)
    prices_dir.mkdir(parents=True, exist_ok=True)

    csv_path = prices_dir / "daily.csv"
    parquet_path = prices_dir / "daily.parquet"
    # Write temp files then atomic replace so readers never see a partial file.
    for target, writer in (
        (csv_path, lambda p: frame.to_csv(p, index=False)),
        (parquet_path, lambda p: frame.to_parquet(p, index=False)),
    ):
        temp = target.with_suffix(target.suffix + ".tmp")
        writer(temp)
        os.replace(temp, target)

    for key, payload in fundamentals.items():
        write_json(fundamentals_dir / f"{key}.json", payload)

    metadata = {
        "symbol": symbol,
        "provider": "alpha_vantage",
        "price_rows": int(len(frame)),
        "first_date": str(frame["date"].min()),
        "last_date": str(frame["date"].max()),
        "updated_at_utc": pd.Timestamp.now(tz="UTC").isoformat(),
        "history_years": HISTORY_YEARS,
        "formats": ["csv", "parquet"],
    }
    write_json(root / "metadata" / f"{symbol}.json", metadata)
    return metadata

def load_prices(symbol: str) -> pd.DataFrame:
    path = STORAGE / "prices" / symbol / "daily.parquet"
    if not path.exists():
        raise FileNotFoundError(f"No cached prices for {symbol}; run sync first")
    return pd.read_parquet(path)

def load_fundamentals(symbol: str) -> dict:
    root = STORAGE / "fundamentals" / symbol
    if not root.exists():
        raise FileNotFoundError(f"No cached fundamentals for {symbol}; run sync first")
    return {p.stem: read_json(p) for p in sorted(root.glob("*.json"))}
