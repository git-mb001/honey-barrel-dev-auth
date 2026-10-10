# honey-barrel-stack: market-data

A drop-in starter service for daily equity prices and company fundamentals, designed for Docker Compose on Ubuntu.

## What it does

- Downloads daily OHLCV history from Alpha Vantage and retains a rolling/configurable history window (default 5 years).
- Downloads `OVERVIEW`, `INCOME_STATEMENT`, `BALANCE_SHEET`, and `CASH_FLOW` fundamentals.
- Persists provider responses, normalized CSV and Parquet files, and per-symbol sync status.
- Exposes a small FastAPI HTTP API for the Investment Analyst service.
- Schedules a daily sync at 01:15 in `Europe/Warsaw`, after the US session has closed (weekends/holidays are harmless no-op attempts).
- Validates price columns, duplicates, dates, OHLC relationships, non-negative volume, and empty/error provider responses.
- Keeps API credentials in `.env`; do not commit `.env`.

## Important provider / licensing notes

The provider is Alpha Vantage. The `TIME_SERIES_DAILY` full-history endpoint requires a plan that permits full output; adjusted daily data is a separate premium endpoint. Fundamental endpoint entitlements and request limits vary by plan. Check the current Alpha Vantage documentation and your account entitlement before syncing a watchlist.

Alpha Vantage is a data provider, not a blanket grant to redistribute market data. Review the current provider terms and plan terms for local caching, internal use, commercial use, and any redistribution before using this service beyond personal/internal testing. The service is configured for internal use; do not expose it publicly or redistribute its cache without checking the licence.

## 1. Install into the repository

Copy the `market-data/` directory into the root of `honey-barrel-dev` and merge the service from `compose.market-data.yaml` into your existing Compose file, or run it as a separate Compose project for initial testing.

Expected layout:

```text
honey-barrel-dev/
├── compose.yaml                 # your existing stack
├── compose.market-data.yaml     # provided here
├── .env                         # existing local env file; append market-data vars
└── market-data/
    ├── Dockerfile
    ├── requirements.txt
    └── app/
```

Do not replace your existing Compose file wholesale. Merge the `market-data` service and its named volume into the existing file if you want it on the existing backend network.

## 2. Configure

Append to the root `.env` file:

```dotenv
ALPHA_VANTAGE_API_KEY=replace_me
MARKET_DATA_TICKERS=AAPL,MSFT,NVDA,AMZN,GOOGL
MARKET_DATA_HISTORY_YEARS=5
MARKET_DATA_STORAGE=/data
MARKET_DATA_TIMEZONE=Europe/Warsaw
MARKET_DATA_SYNC_HOUR=1
MARKET_DATA_SYNC_MINUTE=15
MARKET_DATA_API_TOKEN=replace_with_a_long_random_secret
```

Generate a token with `openssl rand -hex 32`. Keep `.env` out of Git (`chmod 600 .env`). In production, prefer Docker secrets or your existing secrets manager.

## 3. Start

```bash
docker compose -f compose.market-data.yaml up -d --build
docker compose -f compose.market-data.yaml logs -f market-data
```

If merging into your existing Compose project, use your existing compose command/file instead. Verify health:

```bash
curl -fsS http://127.0.0.1:18002/health
```

## 4. API examples

Protected endpoints require `X-API-Key`:

```bash
TOKEN="$(grep '^MARKET_DATA_API_TOKEN=' .env | cut -d= -f2-)"
curl -fsS -H "X-API-Key: $TOKEN" http://127.0.0.1:18002/v1/tickers
curl -fsS -H "X-API-Key: $TOKEN" http://127.0.0.1:18002/v1/prices/NVDA
curl -fsS -H "X-API-Key: $TOKEN" http://127.0.0.1:18002/v1/fundamentals/NVDA
curl -fsS -X POST -H "X-API-Key: $TOKEN" http://127.0.0.1:18002/v1/sync
```

Optional query parameters: `start=YYYY-MM-DD`, `end=YYYY-MM-DD`, `limit=1000`.
`GET /v1/prices/{symbol}` returns JSON rows; `/v1/prices/{symbol}/csv` and `/v1/prices/{symbol}/parquet` return file downloads.

## 5. Storage layout

```text
/data/
├── raw/alpha_vantage/{SYMBOL}/...json
├── prices/{SYMBOL}/daily.csv
├── prices/{SYMBOL}/daily.parquet
├── fundamentals/{SYMBOL}/overview.json
├── fundamentals/{SYMBOL}/income_statement.json
├── fundamentals/{SYMBOL}/balance_sheet.json
├── fundamentals/{SYMBOL}/cash_flow.json
└── metadata/{SYMBOL}.json
```

The provider's raw price series is retained as JSON for auditability. Normalized CSV and Parquet files are generated from validated data. Fundamental JSON is retained as provider-shaped data to avoid silently losing fields.

## 6. Connect Investment Analyst API

Inside the same Docker network, set:

```dotenv
MARKET_DATA_BASE_URL=http://market-data:8000
MARKET_DATA_API_TOKEN=the_same_long_random_secret
```

Example Python client:

```python
import os
import requests

base = os.environ["MARKET_DATA_BASE_URL"].rstrip("/")
headers = {"X-API-Key": os.environ["MARKET_DATA_API_TOKEN"]}

def get_prices(symbol: str, start: str | None = None, end: str | None = None):
    params = {k: v for k, v in {"start": start, "end": end}.items() if v}
    response = requests.get(
        f"{base}/v1/prices/{symbol.upper()}",
        headers=headers, params=params, timeout=30,
    )
    response.raise_for_status()
    return response.json()["data"]

def get_fundamentals(symbol: str):
    response = requests.get(
        f"{base}/v1/fundamentals/{symbol.upper()}",
        headers=headers, timeout=30,
    )
    response.raise_for_status()
    return response.json()["data"]
```

Make sure `investment-analyst` and `market-data` share a Docker network. Do not use `localhost:18002` from inside another container; `localhost` refers to that container itself.

## Operational notes

- Initial full-history downloads may fail if the provider plan does not allow `outputsize=full`; errors are recorded and the process continues to the next ticker.
- Alpha Vantage may return a JSON `Note`, `Information`, or `Error Message` instead of market data when a limit is reached or a symbol is unsupported. These are treated as errors, not valid datasets.
- A single ticker sync can require five API calls (prices + four fundamental endpoints). Plan quota accordingly. The scheduler attempts all configured tickers and records per-ticker results.
- Fundamentals are latest available snapshots, not point-in-time historical fundamentals. For rigorous backtesting, use point-in-time fundamentals and avoid look-ahead bias.
- This is a starter implementation, not an execution/trading system. Add metrics, alerting, backup policy, and provider failover before production use.
