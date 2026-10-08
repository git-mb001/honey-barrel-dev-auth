## **1. Purpose**

Define a repeatable, rule‑based **intraday + multi‑day swing momentum strategy** that merges:

- High‑Timeframe Trend Alignment (SMA10/SMA30)
    
- MACD Momentum Continuation
    
- RSI Pressure Zones
    
- VWAP Bias Detection
    
- Volume Trend Validation
    
- **ATR‑based Volatility & Swing‑Window Detection (NEW)**
    
- **Multi‑Day Hold Logic (3–5 days) (NEW)**
    

The goal is to maximize high‑probability entries, reduce noise, and enable **both intraday rotation and multi‑day swing continuation**, under cron‑based execution conditions.

## **2. Source of Truth**

This merged strategy integrates:

- SMA trend alignment
    
- MACD continuation
    
- RSI pressure zones
    
- VWAP directional bias
    
- Volume trend validation
    
- **ATR swing‑window detection**
    
- **ATR‑based stop‑loss & take‑profit scaling**
    

Your MCP investment‑analyst / broker / analysis‑cycle stack remains the source of truth.

If conflicts arise, follow **MCP‑only rules**.

## **3. Strategy Definition (HTMR‑Swing‑ATR Hybrid)**

### **What is HTMR‑Swing‑ATR?**

A combined strategy that:

- Uses SMA10/SMA30 alignment to identify trend direction.
    
- Uses MACD fast/slow crossovers to confirm momentum strength.
    
- Uses RSI zones to detect pressure, exhaustion, continuation.
    
- Uses VWAP to determine intraday directional bias.
    
- Uses volume trend to validate breakout strength.
    
- **Uses ATR to detect volatility windows and swing continuation zones.**
    
- **Uses ATR to scale stop‑loss and take‑profit dynamically.**
    
- **Prefers holding positions for 3–5 trading days unless reversal detected.**
    

This hybrid approach increases average trade quality and enables **multi‑day swing trades**, while still functioning under cron‑based execution (5–30 min intervals).

## **4. Roles & Boundaries (Optimized)**

### **4.1 investment‑analyst**

Responsibilities:

- Detect trend direction using SMA10/SMA30.
    
- Detect momentum continuation using MACD.
    
- Measure RSI pressure zones.
    
- Confirm VWAP bias.
    
- Validate volume trend.
    
- **Calculate ATR(14) and detect swing‑volatility windows.**
    
- **Produce BUY/SELL/HOLD signals with ATR‑scaled confidence.**
    

Primary MCP tools:

- **analyze_stock**
    
- **analyze_watchlist**
    
- **data_fetch**
    

### **4.2 investment‑broker**

Responsibilities:

- Execute trades only when trend + momentum + volume + ATR align.
    
- Enforce upgraded risk rules:
    
    - stop‑loss **2–3% OR 0.7×ATR**
        
    - take‑profit **3–5% OR 1.2×ATR**
        
    - optional trailing stop using SMA10
        
- Apply time‑based exits when trend weakens.
    
- **Apply swing‑window exit if ATR compression detected.**
    
- Log all executions.
    

Primary MCP tools:

- **order_place_market**
    
- **order_place_limit**
    
- **position_close**
    

### **4.3 investment‑analysis‑cycle**

Responsibilities:

- Orchestrate detection → execution → reporting.
    
- Enforce trend‑based success criteria.
    
- Maintain daily performance logs.
    
- **Track multi‑day swing positions and ATR compression signals.**
    

## **5. Inputs (Upgraded)**

Required:

- watchlist symbols
    
- cron interval: 5–30 minutes
    
- SMA10/SMA30
    
- MACD fast/slow/signal
    
- RSI period 14
    
- VWAP
    
- **ATR(14)**
    
- **ATR swing‑window thresholds**
