1. Purpose
Define a repeatable, rule‑based intraday and multi‑hour momentum strategy that combines:

High‑Timeframe Trend Alignment (SMA10/SMA30)
MACD Momentum Confirmation
RSI Pressure Zones
VWAP Bias Detection
Volume Trend Validation

The goal is to maximize high‑probability trend‑aligned entries, reduce noise, and avoid low‑liquidity traps, enabling a realistic path toward stable daily account growth under cron‑based execution conditions.

2. Source of Truth
This strategy integrates:

SMA trend alignment
MACD momentum continuation
RSI pressure zone detection
VWAP trend bias
Volume trend analysis

Your MCP investment‑analyst / broker / analysis‑cycle stack.

If conflicts arise, follow MCP‑only rules.

3. Strategy Definition (HTMR)
What is High‑Timeframe Momentum Rotation?

A combined strategy that:

Uses SMA10/SMA30 alignment to identify trend direction.
Uses MACD fast/slow crossovers to confirm momentum strength.
Uses RSI zones to detect pressure, exhaustion, and continuation.
Uses VWAP to determine intraday directional bias.
Uses volume trend to validate breakout strength.

This high‑timeframe hybrid approach increases average trade quality and reduces noise. It is designed specifically for cron‑based execution where signals are evaluated every 5–30 minutes rather than every second.

4. Roles & Boundaries (Unchanged but Optimized)
4.1 investment‑analyst
Responsibilities:

Detect trend direction using SMA10/SMA30.
Detect momentum continuation using MACD.
Measure RSI pressure zones.
Confirm VWAP bias.
Validate volume trend.
Produce BUY/SELL/HOLD signals with confidence scoring.

Primary MCP tools:

analyze_stock
analyze_watchlist
data_fetch

4.2 investment‑broker
Responsibilities:

Execute trades only when trend + momentum + volume align.
Enforce upgraded risk rules:
- stop‑loss 2–3%
- take‑profit 3–5%
- optional trailing stop using SMA10
Apply time‑based exits when trend weakens.
Log all executions.

Primary MCP tools:

order_place_market
order_place_limit
position_close

4.3 investment‑analysis‑cycle
Responsibilities:

Orchestrate detection → execution → reporting.
Enforce trend‑based success criteria.
Maintain daily performance logs.

5. Inputs (Upgraded)
Required:

watchlist symbols
cron interval: 5–30 minutes
SMA10/SMA30
MACD fast/slow/signal
RSI period 14
VWAP
