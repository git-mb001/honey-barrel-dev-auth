import asyncio
import json
import sys
import tempfile
from datetime import date
from pathlib import Path

import pytest
from fastapi.responses import HTMLResponse

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import api
from live_watchlist import build_html_page, build_snapshot


def test_build_snapshot_uses_latest_reports_for_each_ticker(tmp_path):
    cron_snapshot = tmp_path / "crontab.txt"
    cron_snapshot.write_text("WATCHLIST_TICKERS='AAPL,MSFT'\n", encoding="utf-8")

    reports_dir = tmp_path / "reports"
    reports_dir.mkdir()

    aapl_report = {
        "symbol": "AAPL",
        "action": "BUY",
        "order_status": "ACCEPTED",
        "submitted_at": "2026-01-01T00:00:00Z",
    }
    (reports_dir / "investment_analysis_cycle_20260101_000001.json").write_text(
        json.dumps(aapl_report),
        encoding="utf-8",
    )

    msft_report = {
        "symbol": "MSFT",
        "action": "HOLD",
        "order_status": "",
        "current_price": 321.1234,
        "final_qty": 0,
        "submitted_at": "2026-01-01T00:05:00Z",
    }
    (reports_dir / "investment_analysis_cycle_20260101_000002.json").write_text(
        json.dumps(msft_report),
        encoding="utf-8",
    )

    payload = build_snapshot(str(cron_snapshot), str(reports_dir), "all", str(tmp_path))

    assert payload["total_tickers"] == 2
    assert payload["counts"]["BUY"] == 1
    assert payload["counts"]["HOLD"] == 1
    assert payload["counts"]["NO_DATA"] == 0
    signals = {row["ticker"]: row["signal"] for row in payload["rows"]}
    assert signals == {"AAPL": "BUY", "MSFT": "HOLD"}
    row_by_ticker = {row["ticker"]: row for row in payload["rows"]}
    assert row_by_ticker["MSFT"]["price"] == 321.1234
    assert "qty" not in row_by_ticker["MSFT"]


def test_build_snapshot_includes_recent_non_watchlist_transactions(tmp_path):
    cron_snapshot = tmp_path / "crontab.txt"
    cron_snapshot.write_text("WATCHLIST_TICKERS='AAPL'\n", encoding="utf-8")

    reports_dir = tmp_path / "reports"
    reports_dir.mkdir()

    (reports_dir / "investment_analysis_cycle_20260101_000001.json").write_text(
        json.dumps({
            "symbol": "AAPL",
            "action": "BUY",
            "order_status": "ACCEPTED",
            "submitted_at": "2026-01-01T00:00:00Z",
            "current_price": 10.50,
        }),
        encoding="utf-8",
    )
    (reports_dir / "investment_analysis_cycle_20260101_000002.json").write_text(
        json.dumps({
            "symbol": "FFAI",
            "action": "SELL",
            "order_status": "FILLED",
            "submitted_at": "2026-01-01T00:01:00Z",
            "execution_price": 5.01,
        }),
        encoding="utf-8",
    )

    payload = build_snapshot(str(cron_snapshot), str(reports_dir), "all", str(tmp_path))

    rows = {row["ticker"]: row for row in payload["rows"]}
    assert rows["AAPL"]["signal"] == "BUY"
    assert rows["FFAI"]["signal"] == "SELL"
    assert rows["FFAI"]["price"] == 5.01


def test_build_snapshot_includes_historical_alpaca_orders_file(tmp_path):
    cron_snapshot = tmp_path / "crontab.txt"
    cron_snapshot.write_text("WATCHLIST_TICKERS='AAPL'\n", encoding="utf-8")

    reports_dir = tmp_path / "reports"
    reports_dir.mkdir()

    history_path = reports_dir / "alpaca_orders_history.jsonl"
    history_path.write_text(
        json.dumps({
            "symbol": "FFAI",
            "side": "buy",
            "status": "filled",
            "submitted_at": "2026-08-17T14:02:03+01:00",
            "filled_avg_price": 5.01,
            "qty": 1.0,
        }) + "\n",
        encoding="utf-8",
    )

    payload = build_snapshot(str(cron_snapshot), str(reports_dir), "all", str(tmp_path))

    rows = {row["ticker"]: row for row in payload["rows"]}
    assert rows["FFAI"]["signal"] == "BUY"
    assert rows["FFAI"]["price"] == 5.01
    assert rows["FFAI"]["status"] == "FILLED"


def test_build_snapshot_keeps_transaction_when_latest_signal_is_hold(tmp_path):
    cron_snapshot = tmp_path / "crontab.txt"
    cron_snapshot.write_text("WATCHLIST_TICKERS='AAPL'\n", encoding="utf-8")

    reports_dir = tmp_path / "reports"
    reports_dir.mkdir()

    (reports_dir / "investment_analysis_cycle_20260101_000001.json").write_text(
        json.dumps({
            "symbol": "AAPL",
            "action": "BUY",
            "order_status": "FILLED",
            "submitted_at": "2026-01-01T00:00:00Z",
            "execution_price": 10.25,
        }),
        encoding="utf-8",
    )
    (reports_dir / "investment_analysis_cycle_20260101_000002.json").write_text(
        json.dumps({
            "symbol": "AAPL",
            "action": "HOLD",
            "order_status": "HOLD",
            "submitted_at": "2026-01-01T00:05:00Z",
            "current_price": 10.55,
        }),
        encoding="utf-8",
    )

    payload = build_snapshot(str(cron_snapshot), str(reports_dir), "all", str(tmp_path))

    buy_rows = [row for row in payload["rows"] if row["ticker"] == "AAPL" and row["signal"] == "BUY"]
    hold_rows = [row for row in payload["rows"] if row["ticker"] == "AAPL" and row["signal"] == "HOLD"]
    assert buy_rows
    assert hold_rows


def test_build_html_page_contains_internal_api_endpoints():
    html = build_html_page()

    assert "Live Watchlist Dashboard" in html
    assert "/api/snapshot" in html
    assert "/report" in html
    assert "<th>Qty</th>" not in html


def test_parse_report_session_summary_normalizes_strategy_to_filename(tmp_path):
    report_path = tmp_path / "investment_analysis_cycle_20260101_000001.json"
    report_path.write_text(
        json.dumps(
            {
                "symbol": "AAPL",
                "action": "BUY",
                "order_status": "FILLED",
                "submitted_at": "2026-01-01T00:00:00Z",
                "financial_strategy_file": "strategies/OPENING_RANGE_BREAKOUT_STRATEGY.md",
            }
        ),
        encoding="utf-8",
    )

    summary = api._parse_report_session_summary(report_path)

    assert summary is not None
    assert summary["financial_strategy"] == "OPENING_RANGE_BREAKOUT_STRATEGY.md"


def test_parse_report_session_summary_uses_first_strategy_filename_from_list(tmp_path):
    report_path = tmp_path / "investment_analysis_cycle_20260101_000002.json"
    report_path.write_text(
        json.dumps(
            {
                "symbol": "MSFT",
                "action": "SELL",
                "order_status": "FILLED",
                "submitted_at": "2026-01-01T00:10:00Z",
                "financial_strategy_files": [
                    "docs/strategies/OPENING_RANGE_BREAKOUT_STRATEGY.md",
                    "docs/strategies/SECONDARY_RULESET.md",
                ],
            }
        ),
        encoding="utf-8",
    )

    summary = api._parse_report_session_summary(report_path)

    assert summary is not None
    assert summary["financial_strategy"] == "OPENING_RANGE_BREAKOUT_STRATEGY.md"


def test_comment_out_watchlist_cron_jobs_marks_manual_stop():
    cron_content = """SHELL=/bin/bash
# Honey Barrel watchlist cron schedule for user: me
*/5 15-22 * * 1-5 sudo env WATCHLIST_TICKERS='NVDA' /path/to/script.sh --run-now >> /tmp/cron_NVDA.log 2>&1
*/5 15-22 * * 1-5 sudo env WATCHLIST_TICKERS='AAPL' /path/to/script.sh --run-now >> /tmp/cron_AAPL.log 2>&1
"""

    updated = api._comment_out_watchlist_cron_jobs(cron_content, user="me")

    assert "# MANUAL STOP: all watchlist cron jobs for user me are disabled." in updated
    assert "# */5 15-22 * * 1-5 sudo env WATCHLIST_TICKERS='NVDA'" in updated
    assert "# */5 15-22 * * 1-5 sudo env WATCHLIST_TICKERS='AAPL'" in updated
    assert "WATCHLIST_TICKERS='NVDA'" in updated


def test_live_watchlist_route_serves_internal_html():
    response = asyncio.run(api.live_watchlist())

    assert isinstance(response, HTMLResponse)
    assert response.status_code == 200
    body = response.body.decode("utf-8")
    assert "Live Watchlist Dashboard" in body
    assert "/api/snapshot" in body


def test_build_portfolio_historical_trends_returns_previous_five_days():
    today = date(2026, 9, 24)
    records = [
        {
            "date": "2026-09-23",
            "submitted_at": "2026-09-23T10:00:00Z",
            "symbol": "AAPL",
            "action": "BUY",
            "status": "FILLED",
            "notional": 100.0,
            "financial_strategy": "strategies/STRATEGY_A.md",
        },
        {
            "date": "2026-09-22",
            "submitted_at": "2026-09-22T10:00:00Z",
            "symbol": "MSFT",
            "action": "SELL",
            "status": "FILLED",
            "notional": 50.0,
            "financial_strategy": "STRATEGY_B.md",
        },
        {
            "date": "2026-09-19",
            "submitted_at": "2026-09-19T10:00:00Z",
            "symbol": "AMD",
            "action": "BUY",
            "status": "FILLED",
            "notional": 25.0,
            "financial_strategy": "STRATEGY_C.md",
        },
        {
            "date": "2026-09-24",
            "submitted_at": "2026-09-24T10:00:00Z",
            "symbol": "NVDA",
            "action": "BUY",
            "status": "FILLED",
            "notional": 999.0,
        },
    ]

    rows = api._build_portfolio_historical_trends(
        records,
        today=today,
        fallback_strategy="strategies/FALLBACK.md",
    )

    assert len(rows) == 5
    assert [row["date"] for row in rows] == [
        "2026-09-23", "2026-09-22", "2026-09-21", "2026-09-20", "2026-09-19",
    ]
    assert rows[0]["buy_notional"] == 100.0
    assert rows[0]["net_notional"] == -100.0
    assert rows[0]["trend"] == "DOWN"
    assert rows[0]["strategy"] == "STRATEGY_A.md"
    assert rows[1]["sell_notional"] == 50.0
    assert rows[1]["trend"] == "UP"
    assert rows[1]["strategy"] == "STRATEGY_B.md"
    assert rows[2]["strategy"] == "STRATEGY_C.md"
    assert rows[3]["strategy"] == "STRATEGY_C.md"
    assert rows[4]["strategy"] == "STRATEGY_C.md"
    assert rows[4]["buy_notional"] == 25.0
    assert all(row["has_activity"] is False for row in rows[2:4])


def test_history_trade_notional_normalizes_fills_and_ignores_unexecuted_actions():
    buy = {
        "action": "buy",
        "status": "filled",
        "filled_qty": 2.0,
        "filled_avg_price": 50.0,
    }
    unexecuted_sell = {
        "action": "sell",
        "status": "accepted",
        "executed_write": False,
        "notional": 100.0,
    }

    assert api._history_trade_notional(buy) == 100.0
    assert api._history_trade_notional(unexecuted_sell) is None
    assert api._history_trade_notional({"action": "hold", "notional": 100.0}) is None


def test_historical_trends_use_daily_snapshots_and_alpaca_backfill():
    today = date(2026, 9, 24)
    rows = api._build_portfolio_historical_trends(
        [],
        today=today,
        fallback_strategy="strategies/FALLBACK.md",
        daily_snapshots=[
            {
                "date": "2026-09-23",
                "buy_notional": 10.0,
                "sell_notional": 60.0,
                "trades": 2,
                "strategy": "SNAP.md",
                "strategy_source": "daily_snapshot",
                "source": "daily_snapshot",
            }
        ],
        alpaca_daily={"2026-09-22": {"buy": 5.0, "sell": 0.0, "trades": 1.0}},
    )

    by_date = {row["date"]: row for row in rows}
    assert by_date["2026-09-23"]["sell_notional"] == 60.0
    assert by_date["2026-09-23"]["trend"] == "UP"
    assert by_date["2026-09-23"]["has_activity"] is True
    assert by_date["2026-09-23"]["strategy"] == "SNAP.md"
    assert by_date["2026-09-22"]["buy_notional"] == 5.0
    assert by_date["2026-09-22"]["has_activity"] is True
    assert by_date["2026-09-22"]["source"] == "alpaca_orders"


def test_upsert_portfolio_daily_snapshot_keeps_peak_and_adds_new_day(tmp_path, monkeypatch):
    monkeypatch.setattr(api, "_REPORTS_DIR", tmp_path)
    api._upsert_portfolio_daily_snapshot(
        {
            "date": "2026-09-23",
            "buy_notional": 100.0,
            "sell_notional": 10.0,
            "trades": 3,
            "strategy": "A.md",
            "strategy_source": "configured",
            "source": "guardrails",
        }
    )
    # A later poll with lower notionals must not erase the day's peak.
    api._upsert_portfolio_daily_snapshot(
        {
            "date": "2026-09-23",
            "buy_notional": 5.0,
            "sell_notional": 1.0,
            "trades": 0,
            "strategy": "",
            "strategy_source": "none",
            "source": "guardrails",
        }
    )
    rows = api._read_portfolio_daily_history()
    assert len(rows) == 1
    assert rows[0]["buy_notional"] == 100.0
    assert rows[0]["sell_notional"] == 10.0
    assert rows[0]["strategy"] == "A.md"

def test_historical_trends_mark_system_down_day():
    today = date(2026, 10, 16)
    rows = api._build_portfolio_historical_trends(
        [],
        today=today,
        fallback_strategy="strategies/HTMR-Full_+_ATR-Swing_Strategy.md",
        daily_snapshots=[
            {
                "date": "2026-10-15",
                "buy_notional": 0.0,
                "sell_notional": 0.0,
                "trades": 0,
                "strategy": "strategies/HTMR-Full_+_ATR-Swing_Strategy.md",
                "strategy_source": "carried_forward",
                "source": "system_down",
                "system_down": True,
                "note": api.PORTFOLIO_SYSTEM_DOWN_NOTE,
            }
        ],
        alpaca_daily={},
    )

    by_date = {row["date"]: row for row in rows}
    assert by_date["2026-10-15"]["system_down"] is True
    assert by_date["2026-10-15"]["bias"] == "SYSTEM DOWN"
    assert by_date["2026-10-15"]["trend"] == "DOWN"
    assert by_date["2026-10-15"]["note"] == api.PORTFOLIO_SYSTEM_DOWN_NOTE
    assert by_date["2026-10-15"]["has_activity"] is False
