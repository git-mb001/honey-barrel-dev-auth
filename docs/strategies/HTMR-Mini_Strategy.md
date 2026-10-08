
## **1. Purpose**

Define a **repeatable, rule‑based multi‑hour momentum strategy** optimized for:

- micro‑accounts ($40–$110)
    
- cron‑based execution (400 crons)
    
- tiny notional trades
    
- high‑frequency micro‑momentum detection
    
- low‑risk trend‑aligned entries
    

HTMR‑Mini compresses the original HTMR logic into **shorter windows**, **lighter thresholds**, and **micro‑risk sizing**, enabling stable daily compounding even with extremely small capital.

It combines:

- SMA10/SMA30 trend alignment
    
- MACD fast/slow momentum confirmation
    
- RSI pressure zones
    
- VWAP directional bias
    
- Volume trend validation
    

The goal is to maximize **high‑probability micro‑entries**, reduce noise, and avoid low‑liquidity traps.

## **2. Source of Truth**

HTMR‑Mini integrates:

- SMA trend alignment (compressed windows allowed)
    
- MACD continuation signals
    
- RSI pressure zones
    
- VWAP bias
    
- Volume trend validation
    
- Your MCP analyst/broker/analysis‑cycle stack
    

If conflicts arise, **MCP rules override all other logic**.

## **3. Strategy Definition (HTMR‑Mini)**

### **What is High‑Timeframe Momentum Rotation — Mini Edition?**

A compressed version of HTMR designed for:

- micro‑accounts
    
- micro‑position sizing
    
- high cron frequency
    
- faster signal turnover
    
- tighter risk controls
    

HTMR‑Mini:

- Uses SMA10/SMA30 alignment to detect trend direction
    
- Uses MACD fast/slow crossovers to confirm momentum strength
    
- Uses RSI zones to detect pressure/exhaustion
    
- Uses VWAP to determine directional bias
    
- Uses volume trend to validate breakout strength
    
- Uses micro‑thresholds to allow tiny trades
    

This version is specifically engineered for **400‑cron execution**, where signals are evaluated every **3–5 minutes**.

## **4. Roles & Boundaries (Mini‑Optimized)**

### **4.1 investment‑analyst**

Responsibilities:

- Detect trend direction using SMA10/SMA30
    
- Detect momentum continuation using MACD
    
- Measure RSI pressure zones
    
- Confirm VWAP bias
    
- Validate volume trend
    
- Produce BUY/SELL/HOLD signals with confidence scoring
    
- Apply micro‑thresholds for micro‑accounts
    

Primary MCP tools:

- analyze_stock
    
- analyze_watchlist
    
- data_fetch
    

### **4.2 investment‑broker**

Responsibilities:

- Execute trades only when trend + momentum + volume align
    
- Enforce micro‑risk rules:
    
    - stop‑loss: **0.9–1.4%**
        
    - take‑profit: **1.4–2.2%**
        
    - optional trailing stop using SMA10
        
- Apply time‑based exits when trend weakens
    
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
    
- Apply cron‑level throttles (spread, drawdown, symbol‑risk caps)
    

## **5. Inputs (Mini‑Optimized)**

Required:

- watchlist symbols
    
- cron interval: **3–5 minutes**
    
- SMA10/SMA30
    
- MACD fast/slow/signal
    
- RSI period 14
    
- VWAP
    
- Volume trend
    
- ATR14 (for micro‑risk sizing)
    

## **6. Output Contract**

The strategy produces:

- BUY / SELL / HOLD signals
    
- Confidence score (0–1)
    
- Expected gain/loss (micro‑thresholds)
    
- Position sizing (micro‑risk model)
    
- Stop‑loss / take‑profit levels
    
- Execution reason codes
    

## **7. Orchestration Flow (400‑Cron Optimized)**

### **Per Cron Cycle (every 3–5 minutes)**

1. **Fetch Data**
    
    - OHLCV
        
    - SMA10/SMA30
        
    - MACD
        
    - RSI
        
    - VWAP
        
    - Volume trend
        
    - ATR14
        
2. **Compute Signals**
    
    - Trend alignment
        
    - Momentum continuation
        
    - RSI pressure
        
    - VWAP bias
        
    - Volume confirmation
        
3. **Apply Micro‑Thresholds**
    
    - BUY confidence ≥ **0.58–0.60**
        
    - SELL confidence ≥ **0.52–0.54**
        
    - Expected gain ≥ **1.0–1.2%**
        
    - Expected drop ≤ **1.4–1.5%**
        
4. **Risk Sizing**
    
    - risk$ = equity × 0.008
        
    - qty = risk$ / (1.2 × ATR14)
        
    - clamp qty between **0.03 and max allowed**
        
5. **Execution**
    
    - place order only if all conditions align
        
    - enforce spread filter
        
    - enforce symbol‑risk caps
        
6. **Logging**
    
    - confidence, qty, risk$, reason_code
        

## **8. Entry Rules (Mini Version)**

### **BUY Conditions**

- SMA10 > SMA30
    
- MACD histogram > 0
    
- RSI rising but < 65
    
- VWAP bias positive
    
- Volume trend positive
    
- Confidence ≥ BUY threshold
    
- Expected gain ≥ 1.0–1.2%
    

### **SELL Conditions**

- RSI > 70
    
- MACD histogram turns negative
    
- VWAP bias weakens
    
- Volume trend drops
    
- Confidence ≥ SELL threshold
    
- Expected drop ≤ −1.4–1.5%
    

## **9. Exit Rules**

- Stop‑loss hit (0.9–1.4%)
    
- Take‑profit hit (1.4–2.2%)
    
- Trend reversal (SMA10 < SMA30)
    
- MACD momentum collapse
    
- Time‑based exit if momentum stalls
    

## **10. Risk Controls (Micro‑Account Edition)**

Code

```
MAX_OPEN_RISK_FRACTION = 0.06
MAX_NOTIONAL_PER_SYMBOL = 0.24 * equity
MAX_NOTIONAL_USD = 0.95 * equity
MIN_TRADE_QTY = 0.03
STOP_LOSS_PERCENT = 0.9–1.4
TAKE_PROFIT_PERCENT = 1.4–2.2
SPREAD_FILTER = spread/price ≤ 0.003
```

## **11. Daily Performance Target**

Micro‑accounts should target:

- **1.5–3.5% daily**
    
- achieved through **many micro‑trades**, not large swings
    

## **12. Failure Semantics**

HTMR‑Mini fails when:

- volume collapses
    
- spreads widen
    
- trend becomes choppy
    
- RSI oscillates without direction
    
- MACD flatlines
    
- cron cycles skip due to throttles
    

If failure detected:

- halt new entries
    
- close weak positions
    
- reduce symbol count
    

## **13. Prompt Template (Mini Version)**

Code

```
Analyze {{symbol}} using:
- SMA10/SMA30 trend alignment
- MACD fast/slow momentum
- RSI pressure zones
- VWAP bias
- Volume trend
- ATR14 for micro-risk sizing

Return:
- BUY/SELL/HOLD
- confidence score
- expected gain/loss
- recommended qty (micro-sized)
- stop-loss / take-profit
- reason_code
```

## **14. Minimal Smoke Checklist**

Before each cron cycle:

- SMA10/SMA30 available
    
- MACD available
    
- RSI available
    
- VWAP available
    
- Volume trend available
    
- ATR14 available
    
- Spread < 0.3%
    
- Equity drawdown < 12%
    
- Daily loss < 4%
    
- Symbol risk < 24% of equity