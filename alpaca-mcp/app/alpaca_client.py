"""Alpaca SDK wrapper + guardrail config/state.

Mirrors the pattern from the legacy `trading-api` service: a single client
owns mode selection (paper vs live), and guardrails are enforced server-side
before any write call hits the Alpaca API.
"""

from __future__ import annotations

import os
from dataclasses import dataclass, field
from datetime import date, datetime, timezone
from typing import Any
from zoneinfo import ZoneInfo

from alpaca.data.historical import StockHistoricalDataClient
from alpaca.data.requests import StockBarsRequest, StockLatestQuoteRequest
from alpaca.data.timeframe import TimeFrame, TimeFrameUnit
from alpaca.trading.client import TradingClient
from alpaca.trading.enums import (
    AssetClass,
    OrderSide,
    QueryOrderStatus,
    TimeInForce,
)
from alpaca.trading.requests import (
    GetOrdersRequest,
    LimitOrderRequest,
    MarketOrderRequest,
)


# ---------------------------------------------------------------------------
# Guardrails
# ---------------------------------------------------------------------------

_TRADING_TZ = ZoneInfo("America/New_York")


def _trading_day() -> date:
    return datetime.now(_TRADING_TZ).date()

@dataclass
class GuardrailConfig:
    max_orders_per_day: int = 5
    max_notional_usd: float = 200.0
    max_notional_per_order_usd: float = 200.0
    auto_execute: bool = False

    @classmethod
    def from_env(cls) -> "GuardrailConfig":
        max_notional_usd = float(os.getenv("MAX_NOTIONAL_USD", "200"))
        # MAX_NOTIONAL_PER_ORDER_USD caps a single order's size. It is independent
        # from MAX_NOTIONAL_USD, which caps the *aggregate* BUY notional across
        # all orders/tickers for the day. Defaulting the per-order cap to the
        # daily cap preserves old behavior when the new var isn't set, but with
        # many tickers trading independently (e.g. one cron job per symbol),
        # you should set MAX_NOTIONAL_PER_ORDER_USD explicitly to something
        # much smaller than MAX_NOTIONAL_USD so a single early trade can't
        # exhaust the whole day's allowance and 403-block every other ticker.
        max_notional_per_order_usd = float(
            os.getenv("MAX_NOTIONAL_PER_ORDER_USD", str(max_notional_usd))
        )
        return cls(
            max_orders_per_day=int(os.getenv("MAX_ORDERS_PER_DAY", "5")),
            max_notional_usd=max_notional_usd,
            max_notional_per_order_usd=max_notional_per_order_usd,
            auto_execute=os.getenv("AUTO_EXECUTE", "false").lower() == "true",
        )


@dataclass
class GuardrailState:
    current_date: date = field(default_factory=_trading_day)
    orders_today: int = 0
    buy_notional_today: float = 0.0
    sell_notional_today: float = 0.0

    def reset_if_new_day(self) -> None:
        today = _trading_day()
        if today != self.current_date:
            self.current_date = today
            self.orders_today = 0
            self.buy_notional_today = 0.0
            self.sell_notional_today = 0.0

    def record_execution(self, side: str, notional_usd: float) -> None:
        self.reset_if_new_day()
        self.orders_today += 1
        if side.lower() == "buy":
            self.buy_notional_today += max(0.0, float(notional_usd))
        if side.lower() == "sell":
            self.sell_notional_today += max(0.0, float(notional_usd))


# ---------------------------------------------------------------------------
# AlpacaClient
# ---------------------------------------------------------------------------

_TIF_MAP = {
    "day": TimeInForce.DAY,
    "gtc": TimeInForce.GTC,
    "opg": TimeInForce.OPG,
    "ioc": TimeInForce.IOC,
    "fok": TimeInForce.FOK,
    "cls": TimeInForce.CLS,
}

_TF_MAP = {
    "1Min": TimeFrame(1, TimeFrameUnit.Minute),
    "5Min": TimeFrame(5, TimeFrameUnit.Minute),
    "15Min": TimeFrame(15, TimeFrameUnit.Minute),
    "1Hour": TimeFrame(1, TimeFrameUnit.Hour),
    "1Day": TimeFrame(1, TimeFrameUnit.Day),
}


def _to_tif(value: str) -> TimeInForce:
    enum_val = _TIF_MAP.get(value.lower())
    if enum_val is None:
        raise ValueError(
            f"invalid time_in_force '{value}': "
            f"expected one of {sorted(_TIF_MAP)}"
        )
    return enum_val


def _to_side(value: str) -> OrderSide:
    v = value.lower()
    if v == "buy":
        return OrderSide.BUY
    if v == "sell":
        return OrderSide.SELL
    raise ValueError(f"invalid side '{value}': expected 'buy' or 'sell'")


def _to_timeframe(value: str) -> TimeFrame:
    tf = _TF_MAP.get(value)
    if tf is None:
        raise ValueError(
            f"invalid timeframe '{value}': expected one of {sorted(_TF_MAP)}"
        )
    return tf


class AlpacaClient:
    def __init__(self, api_key_id: str, api_secret_key: str, mode: str = "paper"):
        if mode not in ("paper", "live"):
            raise ValueError("ALPACA_MODE must be 'paper' or 'live'")

        self.mode = mode
        self.is_paper = mode == "paper"

        self.trading_client = TradingClient(
            api_key=api_key_id,
            secret_key=api_secret_key,
            paper=self.is_paper,
        )
        # Market data v2 keys are the same; client picks the right base URL.
        self.data_client = StockHistoricalDataClient(
            api_key=api_key_id,
            secret_key=api_secret_key,
        )

    @classmethod
    def from_env(cls) -> "AlpacaClient":
        api_key_id = os.environ.get("ALPACA_API_KEY_ID")
        api_secret_key = os.environ.get("ALPACA_API_SECRET_KEY")
        if not api_key_id or not api_secret_key:
            raise RuntimeError(
                "ALPACA_API_KEY_ID and ALPACA_API_SECRET_KEY must be set"
            )
        mode = os.environ.get("ALPACA_MODE", "paper").lower()
        return cls(api_key_id=api_key_id, api_secret_key=api_secret_key, mode=mode)

    @staticmethod
    def _to_float(value: Any) -> float | None:
        try:
            if value is None:
                return None
            return float(value)
        except (TypeError, ValueError):
            return None

    @staticmethod
    def _extract_attr(obj: Any, key: str) -> Any:
        if isinstance(obj, dict):
            return obj.get(key)
        return getattr(obj, key, None)

    @staticmethod
    def _to_trading_date(value: Any) -> date | None:
        if value is None:
            return None
        if isinstance(value, datetime):
            dt = value
        else:
            raw = str(value).strip()
            if not raw:
                return None
            if raw.endswith("Z"):
                raw = raw[:-1] + "+00:00"
            try:
                dt = datetime.fromisoformat(raw)
            except Exception:
                return None

        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        return dt.astimezone(_TRADING_TZ).date()

    def hydrate_guardrail_state_from_orders(self, state: GuardrailState, limit: int = 500) -> None:
        """Rebuild today's guardrail counters from Alpaca order history.

        Keeps day_summary/live guardrails meaningful after service restarts.
        """
        today_trading = _trading_day()
        try:
            orders = self.list_orders(status="all", limit=limit)
        except Exception:
            return

        if not isinstance(orders, list):
            return

        buy_total = 0.0
        sell_total = 0.0
        orders_count = 0

        for order in orders:
            status = str(self._extract_attr(order, "status") or "").lower()
            if status not in {"filled", "partially_filled"}:
                continue

            filled_at = self._extract_attr(order, "filled_at")
            filled_date = self._to_trading_date(filled_at)
            if filled_date != today_trading:
                continue

            side = str(self._extract_attr(order, "side") or "").lower()
            qty = self._to_float(self._extract_attr(order, "filled_qty"))
            avg = self._to_float(self._extract_attr(order, "filled_avg_price"))
            notional = self._to_float(self._extract_attr(order, "notional"))
            if notional is None and qty is not None and avg is not None:
                notional = qty * avg
            if notional is None or notional <= 0:
                continue

            if side == "buy":
                buy_total += abs(notional)
            elif side == "sell":
                sell_total += abs(notional)
            else:
                continue

            orders_count += 1

        state.current_date = today_trading
        state.orders_today = orders_count
        state.buy_notional_today = buy_total
        state.sell_notional_today = sell_total

    # ----- read ------------------------------------------------------------
    def get_account(self) -> Any:
        return self.trading_client.get_account()

    def list_positions(self) -> Any:
        return self.trading_client.get_all_positions()

    def get_position(self, symbol: str) -> Any:
        return self.trading_client.get_open_position(symbol.upper())

    def list_orders(self, status: str | None = None, limit: int = 50) -> Any:
        if status:
            try:
                qstatus = QueryOrderStatus[status.upper()]
            except KeyError as e:
                raise ValueError(
                    f"invalid status '{status}': expected open|closed|all"
                ) from e
        else:
            qstatus = QueryOrderStatus.ALL
        req = GetOrdersRequest(status=qstatus, limit=limit)
        return self.trading_client.get_orders(filter=req)

    def get_order(self, order_id: str) -> Any:
        return self.trading_client.get_order_by_id(order_id)

    def get_clock(self) -> Any:
        return self.trading_client.get_clock()

    def get_latest_quote(self, symbol: str) -> Any:
        req = StockLatestQuoteRequest(symbol_or_symbols=symbol.upper())
        result = self.data_client.get_stock_latest_quote(req)
        return result.get(symbol.upper())

    def get_bars(
        self,
        symbol: str,
        timeframe: str = "1Day",
        limit: int = 30,
    ) -> Any:
        req = StockBarsRequest(
            symbol_or_symbols=symbol.upper(),
            timeframe=_to_timeframe(timeframe),
            limit=limit,
        )
        bars = self.data_client.get_stock_bars(req)
        return bars.data.get(symbol.upper(), [])

    # ----- write -----------------------------------------------------------
    def place_market_order(
        self,
        symbol: str,
        qty: float,
        side: str,
        time_in_force: str = "day",
    ) -> Any:
        order = MarketOrderRequest(
            symbol=symbol.upper(),
            qty=qty,
            side=_to_side(side),
            time_in_force=_to_tif(time_in_force),
            asset_class=AssetClass.US_EQUITY,
        )
        return self.trading_client.submit_order(order)

    def place_limit_order(
        self,
        symbol: str,
        qty: float,
        side: str,
        limit_price: float,
        time_in_force: str = "day",
    ) -> Any:
        order = LimitOrderRequest(
            symbol=symbol.upper(),
            qty=qty,
            side=_to_side(side),
            time_in_force=_to_tif(time_in_force),
            limit_price=limit_price,
            asset_class=AssetClass.US_EQUITY,
        )
        return self.trading_client.submit_order(order)

    def cancel_order(self, order_id: str) -> None:
        # SDK returns None on success and raises APIError on failure.
        self.trading_client.cancel_order_by_id(order_id)

    def close_position(self, symbol: str) -> Any:
        return self.trading_client.close_position(symbol.upper())
