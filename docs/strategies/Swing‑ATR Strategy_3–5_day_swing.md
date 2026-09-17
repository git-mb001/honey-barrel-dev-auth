## **1. Purpose**

Define a **repeatable, rule‑based multi‑day swing strategy** optimized for:

- small accounts ($100–$600)
    
- cron‑based execution (10–30 min cadence)
    
- daily‑bar trend detection
    
- ATR‑based volatility sizing
    
- stable 3–5 day holds
    
- low‑noise trend continuation entries
    

Swing‑ATR uses:

- SMA10/SMA30 trend alignment
    
- MACD momentum confirmation
    
- RSI momentum pressure
    
- ATR14 volatility sizing
    
- Volume trend validation
    

The goal is to capture **multi‑day trend legs** using daily volatility bands, realistic stops/targets, and periodic cron re‑evaluation.

## **2. Source of Truth**

Swing‑ATR integrates:

- Daily SMA trend alignment
    
- MACD continuation signals
    
- RSI momentum zones
    
- ATR14 volatility bands
    
- Volume trend confirmation
    
- Your MCP analyst/broker/analysis‑cycle stack
    

If conflicts arise, **MCP rules override all other logic**.

## **3. Strategy Definition (Swing‑ATR)**

### **What is Swing‑ATR?**

A multi‑day swing strategy designed for:

- small accounts
    
- daily‑bar signals
    
- ATR‑based stop/target sizing
    
- 3–5 day holds
    
- trend‑aligned entries
    
- low‑frequency cron execution
    

Swing‑ATR:

- Uses SMA10/SMA30 to detect trend direction
    
- Uses MACD histogram for trend strength
    
- Uses RSI14 for momentum pressure
    
- Uses ATR14 for volatility‑based entries/exits
    
- Uses volume trend to validate breakouts
    
- Uses confidence thresholds appropriate for multi‑day holds
    

This version is engineered for **cron execution every 10–30 minutes**, where signals are re‑evaluated periodically but positions are held for days.

## **4. Roles & Boundaries (Swing‑Optimized)**

### **4.1 investment‑analyst**

Responsibilities:

- Detect trend direction using SMA10/SMA30
    
- Confirm momentum continuation using MACD
    
- Measure RSI pressure zones
    
- Compute ATR14 volatility bands
    
- Validate volume trend
    
- Produce BUY/SELL/HOLD signals with confidence scoring
    
- Apply swing‑thresholds for multi‑day holds
    

Primary MCP tools:

- analyze_stock
    
- analyze_watchlist
    
- data_fetch
    

### **4.2 investment‑broker**

Responsibilities:

- Execute trades only when trend + momentum + ATR alignment occurs
    
- Enforce swing‑risk rules:
    
    - stop‑loss: **1.5 × ATR**
        
    - take‑profit: **2.0–2.5 × ATR**
        
    - optional time‑based exit (day 4–5)
        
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
    

## **5. Inputs (Swing‑Optimized)**

Required:

- watchlist symbols
    
- cron interval: **10–30 minutes**
    
- SMA10/SMA30
    
- MACD fast/slow/signal
    
- RSI period 14
    
- ATR14
    
- Volume trend
    
- Daily OHLCV
    

## **6. Output Contract**

The strategy produces:

- BUY / SELL / HOLD signals
    
- Confidence score (0–1)
    
- ATR‑based stop/target levels
    
- Position sizing (ATR‑scaled)
    
- Expected gain/loss
    
- Execution reason codes
    

## **7. Orchestration Flow (Swing‑Optimized)**

### **Per Cron Cycle (every 10–30 minutes)**

1. **Fetch Data**
    
    - OHLCV
        
    - SMA10/SMA30
        
    - MACD
        
    - RSI
        
    - ATR14
        
    - Volume trend
        
2. **Compute Signals**
    
    - Trend alignment
        
    - Momentum continuation
        
    - RSI pressure
        
    - ATR volatility bands
        
    - Volume confirmation
        
3. **Apply Swing‑Thresholds**
    
    - BUY confidence ≥ **0.62**
        
    - SELL confidence ≥ **0.55**
        
    - ATR pullback ≥ **1.0–1.5 × ATR**
        
    - ATR target ≥ **2.0–2.5 × ATR**
        
4. **Risk Sizing**
    
    - risk$ = equity × 0.02–0.04
        
    - qty = risk$ / (1.5 × ATR14)
        
    - clamp qty between **min_trade_qty** and **max_notional_per_symbol**
        
5. **Execution**
    
    - place order only if all conditions align
        
    - enforce symbol‑risk caps
        
    - enforce daily notional caps
        
6. **Logging**
    
    - confidence, qty, ATR bands, reason_code
        

## **8. Entry Rules (Swing Version)**

### **BUY Conditions**

- SMA10 > SMA30
    
- MACD histogram > 0
    
- RSI rising but < 65
    
- ATR pullback of **1.0–1.5 × ATR** from swing high
    
- Volume trend positive
    
- Confidence ≥ BUY threshold
    

### **SELL Conditions (short)**

- SMA10 < SMA30
    
- MACD histogram < 0
    
- RSI falling but > 35
    
- ATR rally of **1.0–1.5 × ATR** from swing low
    
- Volume trend negative
    
- Confidence ≥ SELL threshold
    

## **9. Exit Rules**

- Stop‑loss hit (**1.5 × ATR**)
    
- Take‑profit hit (**2.0–2.5 × ATR**)
    
- Trend reversal (SMA10 < SMA30)
    
- MACD momentum collapse
    
- Time‑based exit at **day 4–5**

## **10. Risk Controls (Swing‑Account Edition)**

Code

```
MAX_OPEN_RISK_FRACTION = 0.10
MAX_NOTIONAL_PER_SYMBOL = 0.30 * equity
MAX_NOTIONAL_USD = 1.20 * equity
MIN_TRADE_QTY = 0.05

ATR_STOP_MULT = 1.5
ATR_TARGET_MULT = 2.0–2.5

SPREAD_FILTER = spread/price ≤ 0.004
```

## **11. Daily Performance Target**

Swing‑accounts should target:

- **0.8–1.6% daily**,
    
- achieved through **multi‑day trend legs**, not micro‑scalps.
    

## **12. Failure Semantics**

Swing‑ATR fails when:

- ATR collapses (low volatility)
    
- trend becomes choppy
    
- RSI oscillates without direction
    
- MACD flatlines
    
- volume weakens
    
- cron cycles skip due to throttles
    

If failure detected:

- halt new entries
    
- close weak positions
    
- reduce symbol count
    

## **13. Prompt Template (Swing Version)**

Code

```
Analyze {{symbol}} using:
- SMA10/SMA30 trend alignment
- MACD momentum continuation
- RSI14 pressure zones
- ATR14 volatility bands
- Volume trend confirmation

Return:
- BUY/SELL/HOLD
- confidence score
- ATR-based stop-loss and take-profit
- recommended qty (ATR-sized)
- expected gain/loss
- reason_code
```

## **14. Minimal Smoke Checklist**

Before each cron cycle:

- SMA10/SMA30 available
    
- MACD available
    
- RSI available
    
- ATR14 available
    
- Volume trend available
    
- ATR pullback/rally detectable
    
- Spread < 0.4%
    
- Equity drawdown < 15%
    
- Daily loss < 5%
    
- Symbol risk < 30% of equity