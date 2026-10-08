## **1. Purpose**

Define a **repeatable, rule‑based multi‑day hyper‑aggressive swing strategy** optimized for:

- small accounts ($100–$600)
- cron‑based execution (10–30 min cadence)
- daily‑bar momentum continuation
- ATR‑based volatility sizing
- 2–4 day holds (flexible)
- high‑frequency multi‑symbol exposure

HB‑HyperSwing uses:

- SMA8/SMA21 trend alignment
- MACD momentum confirmation (fast windows)
- RSI10 momentum pressure
- ATR14 volatility sizing
- Volume trend validation

The goal is to capture **stacked multi‑day trend legs** across many tickers using aggressive confidence thresholds, tighter ATR bands, and frequent cron re‑evaluation.

## **2. Source of Truth**

HB‑HyperSwing integrates:

- Daily SMA trend alignment
- MACD continuation signals
- RSI momentum zones
- ATR14 volatility bands
- Volume trend confirmation
- Your MCP analyst/broker/analysis‑cycle stack

If conflicts arise, **MCP rules override all other logic**.

## **3. Strategy Definition (HB‑HyperSwing)**

### **What is HB‑HyperSwing?**

A multi‑day, high‑frequency swing strategy designed for:

- small accounts
- daily‑bar signals
- aggressive ATR‑based stop/target sizing
- 2–4 day holds
- trend‑aligned entries
- cron‑batch execution across many symbols

HB‑HyperSwing:

- Uses SMA8/SMA21 to detect short‑to‑medium trend direction
- Uses MACD (10/22/7) for fast trend strength
- Uses RSI10 for momentum pressure
- Uses ATR14 for volatility‑based entries/exits
- Uses volume trend to validate continuation
- Uses **lower confidence thresholds** for more entries

This version is engineered for **cron execution every 10–30 minutes**, where signals are re‑evaluated periodically but positions are held for days.

## **4. Roles & Boundaries (HyperSwing‑Optimized)**

### **4.1 investment‑analyst**

Responsibilities:

- Detect trend direction using SMA8/SMA21
- Confirm momentum continuation using MACD (fast windows)
- Measure RSI10 pressure zones
- Compute ATR14 volatility bands
- Validate volume trend
- Produce BUY/SELL/HOLD signals with confidence scoring
- Apply aggressive swing‑thresholds for multi‑day holds

Primary MCP tools:

- analyze_stock
- analyze_watchlist
- data_fetch

### **4.2 investment‑broker**

Responsibilities:

- Execute trades when trend + momentum + ATR alignment occurs
- Enforce HyperSwing risk rules:
  - stop‑loss: **1.25 × ATR**
  - take‑profit: **1.5–1.7 × ATR**
  - optional time‑based exit (day 3–4)
- Apply trend‑invalidation exits
- Log all executions

Primary MCP tools:

- order_place_market
- order_place_limit
- position_close

### **4.3 investment‑analysis‑cycle**

Responsibilities:

- Orchestrate detection → execution → reporting
- Enforce trend‑based success criteria
- Maintain daily performance logs
- Apply cron‑level throttles (symbol‑risk caps, notional caps)

## **5. Inputs (HyperSwing‑Optimized)**

Required:

- watchlist symbols
- cron interval: **10–30 minutes**
- SMA8/SMA21
- MACD fast/slow/signal (10/22/7)
- RSI period 10
- ATR14
- Volume trend
- Daily OHLCV

## **6. Output Contract**

The strategy produces:

- BUY / SELL / HOLD signals
- Confidence score (0–1)
- ATR‑based stop/target levels
- Position sizing (ATR‑scaled, aggressive)
- Expected gain/loss
- Execution reason codes

## **7. Orchestration Flow (HyperSwing‑Optimized)**

### **Per Cron Cycle (every 10–30 minutes)**

1. **Fetch Data**
   - OHLCV
   - SMA8/SMA21
   - MACD (10/22/7)
   - RSI10
   - ATR14
   - Volume trend

2. **Compute Signals**
   - Trend alignment
   - Momentum continuation
   - RSI pressure
   - ATR volatility bands
   - Volume confirmation

3. **Apply HyperSwing Thresholds**
   - BUY confidence ≥ **0.42**
   - SELL confidence ≥ **0.38**
   - ATR pullback ≥ **0.8–1.3 × ATR**
   - ATR target ≥ **1.5–1.7 × ATR**

4. **Risk Sizing**
   - risk$ = equity × 0.04–0.08
   - qty = risk$ / (1.25 × ATR14)
   - clamp qty between **min_trade_qty** and **max_notional_per_symbol**

5. **Execution**
   - place order only if all conditions align
   - enforce symbol‑risk caps
   - enforce daily notional caps

6. **Logging**
   - confidence, qty, ATR bands, reason_code

## **8. Entry Rules (HyperSwing Version)**

### **BUY Conditions**

- SMA8 > SMA21
- MACD histogram > 0 and rising
- RSI10 rising but < 70
- ATR pullback of **0.8–1.3 × ATR** from swing high
- Volume trend positive
- Confidence ≥ BUY threshold

### **SELL Conditions (short)**

- SMA8 < SMA21
- MACD histogram < 0 and falling
- RSI10 falling but > 30
- ATR rally of **0.8–1.3 × ATR** from swing low
- Volume trend negative
- Confidence ≥ SELL threshold

## **9. Exit Rules**

- Stop‑loss hit (**1.25 × ATR**)
- Take‑profit hit (**1.5–1.7 × ATR**)
- Trend reversal (SMA8 < SMA21 for longs)
- MACD momentum collapse
- Time‑based exit at **day 3–4**

## **10. Risk Controls (HyperSwing‑Account Edition)**

```bash
MAX_OPEN_RISK_FRACTION = 0.22
MAX_NOTIONAL_PER_SYMBOL = 0.30 * equity
MAX_NOTIONAL_USD = 1.60 * equity
MIN_TRADE_QTY = 0.05

ATR_STOP_MULT = 1.25
ATR_TARGET_MULT = 1.5–1.7

SPREAD_FILTER = spread/price ≤ 0.004
```

## **11. Daily Performance Target**

HyperSwing accounts should target:

- **5–12% daily**,
    
- achieved through **multi‑day trend legs across many symbols**, not micro‑scalps.
    

## **12. Failure Semantics**

HB‑HyperSwing fails when:

- ATR collapses (low volatility)
    
- trend becomes choppy
    
- RSI oscillates without direction
    
- MACD flatlines
    
- volume weakens
    
- cron cycles skip due to throttles or caps
    

If failure detected:

- halt new entries
    
- close weak positions
    
- reduce symbol count
    
- tighten notional caps
    

## **13. Prompt Template (HyperSwing Version)**

text

```
Analyze {{symbol}} using:
- SMA8/SMA21 trend alignment
- MACD (10/22/7) momentum continuation
- RSI10 pressure zones
- ATR14 volatility bands
- Volume trend confirmation

Return:
- BUY/SELL/HOLD
- confidence score
- ATR-based stop-loss and take-profit
- recommended qty (ATR-sized, aggressive)
- expected gain/loss
- reason_code
```

## **14. Minimal Smoke Checklist**

Before each cron cycle:

- SMA8/SMA21 available
    
- MACD (10/22/7) available
    
- RSI10 available
    
- ATR14 available
    
- Volume trend available
    
- ATR pullback/rally detectable
    
- Spread < 0.4%
    
- Equity drawdown < 20%
    
- Daily loss < 7%
    
- Symbol risk < 30% of equity
