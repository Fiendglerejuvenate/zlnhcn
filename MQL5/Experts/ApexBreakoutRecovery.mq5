//+------------------------------------------------------------------+
//|                                         ApexBreakoutRecovery.mq5 |
//|                     Apex Breakout RECOVERY EDITION - v1.00       |
//|                                                                  |
//|  !! HIGH-RISK VARIANT !!                                         |
//|  Same dual-mode breakout engine as ApexBreakout.mq5 plus a       |
//|  martingale-style recovery sizing layer:                         |
//|    - MULTIPLIER: risk x mult^consecutive_losses (capped steps)   |
//|    - TARGET: risk sized to recover the cumulative loss on the    |
//|      next winner (assuming a +targetR outcome), capped           |
//|    - optional same-day re-entry after a stop-loss                |
//|    - mandatory hard risk cap per trade + equity stop that        |
//|      flattens and pauses the EA                                  |
//|  Monte-Carlo stress results for every mode are in the README.   |
//|  Martingale sizing raises tail risk SUBSTANTIALLY - use only     |
//|  capital you can afford to lose entirely.                        |
//|                                                                  |
//|  Professional dual-mode breakout Expert Advisor for MetaTrader 5 |
//|                                                                  |
//|  MODE 1 - Donchian Channel Breakout (trend following)            |
//|     Enters when the closed bar breaks the highest high / lowest  |
//|     low of the previous N bars, optionally filtered by a trend   |
//|     EMA. Exits on the opposite (shorter) channel, with optional  |
//|     stop-and-reverse on an opposite entry signal.                |
//|                                                                  |
//|  MODE 2 - Session Range Breakout (London/Asian-range daytrade)   |
//|     Builds the high/low range of the quiet session (UTC hours),  |
//|     then trades the first close beyond the range (+ ATR buffer)  |
//|     during the active window. One trade per direction per day,   |
//|     everything force-closed at a fixed UTC hour.                 |
//|                                                                  |
//|  Both modes share: ATR position sizing at fixed %% equity risk,  |
//|  ATR stop loss / take profit, chandelier ATR trailing, break-    |
//|  even move, spread filter, daily loss guard, retry-safe order    |
//|  execution and an interactive on-chart dashboard.                |
//|                                                                  |
//|  Optimized presets (research/ folder of the repository):         |
//|    XAUUSD H1  Donchian 24/12 EMA200  SL 2.5 ATR                  |
//|    USDJPY H1  Session 00-07 UTC, cutoff 12, close 19, trail 2.5  |
//|    XAUUSD H1  Session 00-06 UTC, cutoff 12, close 21, SL 3.0     |
//+------------------------------------------------------------------+
#property copyright "Apex Breakout EA"
#property link      "https://github.com/sbrakni/MQL5-trading-bot-claude-experiment"
#property version   "1.00"
#property description "RECOVERY EDITION of the Apex Breakout EA: martingale/recovery"
#property description "position sizing (loss multiplier or loss-recovery targeting),"
#property description "optional same-day re-entry, hard risk cap and equity stop."
#property description "HIGH RISK - read the README stress tables before live use."

#include <Trade\Trade.mqh>

//+------------------------------------------------------------------+
//| 1. INPUTS                                                        |
//+------------------------------------------------------------------+
enum ENUM_STRATEGY_MODE
  {
   MODE_DONCHIAN = 0,   // Donchian Channel Breakout (trend)
   MODE_SESSION  = 1    // Session Range Breakout (daytrade)
  };

enum ENUM_RISK_MODE
  {
   RISK_PERCENT = 0,    // Percent of equity per trade
   RISK_FIXED   = 1     // Fixed lot size
  };

enum ENUM_RECOVERY_MODE
  {
   RECOVERY_OFF        = 0,   // Off (size like the base EA)
   RECOVERY_MULTIPLIER = 1,   // Multiplier martingale (mult^losses)
   RECOVERY_TARGET     = 2    // Loss-recovery targeting
  };

input group "=== 1. STRATEGY ==="
input ENUM_STRATEGY_MODE InpMode            = MODE_DONCHIAN; // Strategy mode
input int                InpATRPeriod       = 14;            // ATR period
input double             InpSLxATR          = 2.5;           // Stop loss (ATR multiple)
input double             InpTPxATR          = 0.0;           // Take profit (ATR multiple, 0 = off)
input double             InpTrailxATR       = 0.0;           // Trailing stop (ATR multiple, 0 = off)
input double             InpBreakevenR      = 0.0;           // Move SL to entry after +R (0 = off)
input int                InpBEOffsetPoints  = 0;             // Break-even offset (points)
input int                InpMaxBarsInTrade  = 0;             // Time exit after N bars (0 = off)

input group "=== 2. DONCHIAN MODE ==="
input int                InpEntryChannel    = 24;            // Entry channel period (bars)
input int                InpExitChannel     = 12;            // Exit channel period (bars)
input int                InpTrendEMAPeriod  = 200;           // Trend EMA filter (0 = off)
input bool               InpAllowReverse    = true;          // Stop-and-reverse on opposite signal

input group "=== 3. SESSION MODE (UTC hours) ==="
input int                InpRangeStartUTC   = 0;             // Range build start hour
input int                InpRangeEndUTC     = 7;             // Range build end hour
input int                InpEntryCutoffUTC  = 12;            // Last entry hour
input int                InpForceCloseUTC   = 19;            // Force-close hour
input double             InpBufferATR       = 0.25;          // Breakout buffer (ATR multiple)
input double             InpMinRangeATR     = 0.0;           // Min range width (ATR multiple, 0 = off)
input double             InpMaxRangeATR     = 0.0;           // Max range width (ATR multiple, 0 = off)
input bool               InpAutoGMTOffset   = true;          // Auto-detect broker GMT offset (live only)
input int                InpServerUTCOffset = 2;             // Manual broker GMT offset (hours, used in tester)

input group "=== 3b. WEEKDAY FILTER (UTC day of entry signal) ==="
input bool               InpTradeMon        = true;          // Trade on Monday
input bool               InpTradeTue        = true;          // Trade on Tuesday
input bool               InpTradeWed        = true;          // Trade on Wednesday
input bool               InpTradeThu        = true;          // Trade on Thursday
input bool               InpTradeFri        = true;          // Trade on Friday

input group "=== 4. RISK MANAGEMENT ==="
input ENUM_RISK_MODE     InpRiskMode        = RISK_PERCENT;  // Position sizing mode
input double             InpRiskPercent     = 1.0;           // Risk per trade (% of equity)
input double             InpFixedLots       = 0.10;          // Fixed lot size (if fixed mode)
input double             InpMaxSpreadPoints = 0;             // Max spread to trade (points, 0 = off)
input double             InpMaxDailyLossPct = 0;             // Max daily loss % - blocks new trades (0 = off)
input bool               InpFlattenOnDailyLoss = false;      // Also close open position on daily loss
input bool               InpAllowLong       = true;          // Allow long trades
input bool               InpAllowShort      = true;          // Allow short trades

input group "=== 4b. RECOVERY / MARTINGALE (high risk) ==="
input ENUM_RECOVERY_MODE InpRecoveryMode = RECOVERY_MULTIPLIER; // Recovery sizing mode
input double             InpMartMultiplier  = 1.5;           // Risk multiplier per consecutive loss
input int                InpMartMaxSteps    = 3;             // Max multiplier steps
input double             InpRecoveryTargetR = 2.0;           // Assumed win (R) for recovery targeting
input double             InpMaxRiskPerTrade = 3.0;           // HARD cap on effective risk per trade (%)
input int                InpReentryMax      = 0;             // Same-day re-entries after SL loss (0 = off)
input double             InpReentryMult     = 1.5;           // Risk multiplier per re-entry step
input double             InpEquityStopPct   = 25.0;          // Equity stop: flatten+pause X% below peak (0 = off)

input group "=== 5. EXECUTION ==="
input long               InpMagic           = 920500;        // Magic number
input int                InpSlippagePoints  = 10;            // Max slippage (points)
input string             InpTradeComment    = "ApexRecovery";// Order comment

input group "=== 6. DASHBOARD ==="
input bool               InpShowPanel       = true;          // Show dashboard panel
input int                InpPanelX          = 12;            // Panel X position (px)
input int                InpPanelY          = 28;            // Panel Y position (px)

//+------------------------------------------------------------------+
//| 2. GLOBALS                                                       |
//+------------------------------------------------------------------+
CTrade    gTrade;
int       gHATR         = INVALID_HANDLE;
int       gHEMA         = INVALID_HANDLE;
datetime  gLastBarTime  = 0;
int       gOffsetSec    = 0;          // broker time - UTC, seconds
bool      gPaused       = false;
string    gBlockReason  = "";

// cached bar-1 values, refreshed once per bar
double    gATR1  = 0.0;
double    gEMA1  = 0.0;
double    gClose1 = 0.0;

// session-mode state (recomputed every bar, restart-safe)
double    gRangeHi = 0.0;
double    gRangeLo = 0.0;
bool      gRangeReady = false;
string    gSignalText = "warming up...";

// today-P/L cache for the dashboard
double    gTodayCache   = 0.0;
uint      gTodayCacheAt = 0;
bool      gStatsDirty   = true;

// recovery-layer state (recomputed from trade history once per bar)
int       gConsecLosses = 0;
double    gCumLoss      = 0.0;
double    gNextRiskMult = 1.0;    // per-order multiplier used by re-entries
string    gNextComment  = "";     // per-order comment override
bool      gEquityHalt   = false;

// lifetime statistics for this magic+symbol
int       gStTrades = 0;
int       gStWins   = 0;
double    gStGrossWin  = 0.0;
double    gStGrossLoss = 0.0;
double    gStNetProfit = 0.0;

// ---------------- dashboard layout ----------------
#define PFX          "APXR_"
#define PANEL_W      272
#define HDR_H        26
#define ROW_H        17
#define PAD          10
#define N_ROWS       15
#define BTN_H        24

int       gPX, gPY;                   // current panel origin
bool      gCollapsed = false;
bool      gDragging  = false;
int       gDragDX = 0, gDragDY = 0;
bool      gUIActive  = false;

const color COL_BG     = C'22,26,34';
const color COL_HDR    = C'15,18,25';
const color COL_BORDER = C'62,72,94';
const color COL_TEXT   = C'204,209,219';
const color COL_DIM    = C'128,138,153';
const color COL_GREEN  = C'64,201,121';
const color COL_RED    = C'237,85,79';
const color COL_AMBER  = C'240,180,60';
const color COL_BLUE   = C'86,156,255';

string RowLabels[N_ROWS] =
  {
   "Status", "Mode", "Symbol / TF", "Spread", "ATR", "Signal",
   "Position", "SL / TP", "Floating P/L", "Today P/L", "Recovery",
   "Equity stop", "Total stats", "Balance", "Equity"
  };

//+------------------------------------------------------------------+
//| 3. INITIALIZATION                                                |
//+------------------------------------------------------------------+
int OnInit()
  {
   // ---- validate inputs -------------------------------------------------
   if(InpATRPeriod < 2 || InpSLxATR <= 0.0)
     {
      Print("[Apex] invalid ATR period / SL multiple");
      return(INIT_PARAMETERS_INCORRECT);
     }
   if(InpMode == MODE_DONCHIAN && (InpEntryChannel < 2 || InpExitChannel < 2))
     {
      Print("[Apex] invalid Donchian channel periods");
      return(INIT_PARAMETERS_INCORRECT);
     }
   if(InpMode == MODE_SESSION)
     {
      if(InpRangeStartUTC < 0 || InpRangeStartUTC > 23 ||
         InpRangeEndUTC   <= InpRangeStartUTC || InpRangeEndUTC > 23 ||
         InpEntryCutoffUTC < InpRangeEndUTC   || InpEntryCutoffUTC > 23 ||
         InpForceCloseUTC  < InpEntryCutoffUTC|| InpForceCloseUTC  > 23)
        {
         Print("[Apex] invalid session hours: need start < end <= cutoff <= close (0..23 UTC)");
         return(INIT_PARAMETERS_INCORRECT);
        }
     }
   if(InpRiskMode == RISK_PERCENT && (InpRiskPercent <= 0.0 || InpRiskPercent > 10.0))
     {
      Print("[Apex] risk percent must be in (0..10]");
      return(INIT_PARAMETERS_INCORRECT);
     }

   // ---- indicators ------------------------------------------------------
   gHATR = iATR(_Symbol, _Period, InpATRPeriod);
   if(gHATR == INVALID_HANDLE)
     {
      Print("[Apex] failed to create ATR handle");
      return(INIT_FAILED);
     }
   if(InpMode == MODE_DONCHIAN && InpTrendEMAPeriod > 0)
     {
      gHEMA = iMA(_Symbol, _Period, InpTrendEMAPeriod, 0, MODE_EMA, PRICE_CLOSE);
      if(gHEMA == INVALID_HANDLE)
        {
         Print("[Apex] failed to create EMA handle");
         return(INIT_FAILED);
        }
     }

   // ---- trade object ----------------------------------------------------
   gTrade.SetExpertMagicNumber(InpMagic);
   gTrade.SetDeviationInPoints(InpSlippagePoints);
   long fill = SymbolInfoInteger(_Symbol, SYMBOL_FILLING_MODE);
   if((fill & SYMBOL_FILLING_FOK) != 0)
      gTrade.SetTypeFilling(ORDER_FILLING_FOK);
   else if((fill & SYMBOL_FILLING_IOC) != 0)
      gTrade.SetTypeFilling(ORDER_FILLING_IOC);
   else
      gTrade.SetTypeFilling(ORDER_FILLING_RETURN);

   // ---- state -----------------------------------------------------------
   UpdateGMTOffset();
   gPaused = (GlobalVariableCheck(GVName("paused")) && GlobalVariableGet(GVName("paused")) > 0.5);
   RebuildStats();
   RowLabels[4] = StringFormat("ATR(%d)", InpATRPeriod);

   if(_Period != PERIOD_H1)
      Print("[Apex] note: presets were optimized on H1; current TF = ",
            EnumToString(_Period));

   // ---- dashboard -------------------------------------------------------
   gUIActive = InpShowPanel &&
               !(MQLInfoInteger(MQL_TESTER) && !MQLInfoInteger(MQL_VISUAL_MODE));
   if(gUIActive)
     {
      gPX = (int)LoadGV("px", InpPanelX);
      gPY = (int)LoadGV("py", InpPanelY);
      ChartSetInteger(0, CHART_EVENT_MOUSE_MOVE, 0, 1);
      CreatePanel();
      UpdatePanel();
     }
   if(!MQLInfoInteger(MQL_TESTER))
      EventSetMillisecondTimer(500);

   RefreshLossStreak();
   Print(StringFormat("[Apex] RECOVERY EDITION initialized: %s mode on %s %s, magic %I64d",
         InpMode == MODE_DONCHIAN ? "Donchian" : "Session",
         _Symbol, EnumToString(_Period), InpMagic));
   Print(StringFormat("[Apex] recovery=%s cap %.1f%%/trade, equity stop %.0f%%",
         InpRecoveryMode == RECOVERY_OFF ? "OFF" :
         (InpRecoveryMode == RECOVERY_MULTIPLIER ? "MULTIPLIER" : "TARGET"),
         InpMaxRiskPerTrade, InpEquityStopPct));
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   EventKillTimer();
   if(gUIActive)
     {
      if(gDragging)
         ChartSetInteger(0, CHART_MOUSE_SCROLL, 0, 1);
      SaveGV("px", gPX);
      SaveGV("py", gPY);
      ObjectsDeleteAll(0, PFX);
      ChartRedraw();
     }
   if(gHATR != INVALID_HANDLE) IndicatorRelease(gHATR);
   if(gHEMA != INVALID_HANDLE) IndicatorRelease(gHEMA);
  }

//+------------------------------------------------------------------+
//| 4. TIME / SESSION HELPERS                                        |
//+------------------------------------------------------------------+
string GVName(const string key)
  {
   return StringFormat("APXR_%s_%s_%I64d", key, _Symbol, InpMagic);
  }

double LoadGV(const string key, const double fallback)
  {
   string n = GVName(key);
   return GlobalVariableCheck(n) ? GlobalVariableGet(n) : fallback;
  }

void SaveGV(const string key, const double v)
  {
   GlobalVariableSet(GVName(key), v);
  }

// broker-server-time minus UTC, in seconds
void UpdateGMTOffset()
  {
   if(InpAutoGMTOffset && !MQLInfoInteger(MQL_TESTER))
     {
      long diff = (long)TimeTradeServer() - (long)TimeGMT();
      gOffsetSec = (int)(MathRound((double)diff / 1800.0) * 1800.0);  // snap to 30 min
     }
   else
      gOffsetSec = InpServerUTCOffset * 3600;
  }

int UTCHourOfBar(const int shift)
  {
   datetime t = iTime(_Symbol, _Period, shift);
   if(t == 0)
      return(-1);
   MqlDateTime dt;
   TimeToStruct(t - gOffsetSec, dt);
   return(dt.hour);
  }

long UTCDayKeyOfBar(const int shift)
  {
   datetime t = iTime(_Symbol, _Period, shift);
   if(t == 0)
      return(-1);
   return((long)((t - gOffsetSec) / 86400));
  }

// weekday enable switch for the bar's UTC day (MQL5: 0=Sun .. 6=Sat)
bool WeekdayAllowed(const int shift)
  {
   datetime t = iTime(_Symbol, _Period, shift);
   if(t == 0)
      return(true);
   MqlDateTime dt;
   TimeToStruct(t - gOffsetSec, dt);
   switch(dt.day_of_week)
     {
      case 1: return(InpTradeMon);
      case 2: return(InpTradeTue);
      case 3: return(InpTradeWed);
      case 4: return(InpTradeThu);
      case 5: return(InpTradeFri);
     }
   return(true);
  }

// bar count covering ~26h of history on the current timeframe, so the
// session scans reach a full day back on any TF (M1..H1)
int DayScanCap()
  {
   int ps = PeriodSeconds();
   if(ps <= 0)
      ps = 3600;
   return(26 * 3600 / ps + 4);
  }

// High/Low of the range-build window of the same UTC day as `refShift`
bool SessionRange(const int refShift, double &hi, double &lo)
  {
   hi = 0.0;
   lo = 0.0;
   long day = UTCDayKeyOfBar(refShift);
   if(day < 0)
      return(false);
   bool found = false;
   int  cap = DayScanCap();
   for(int s = refShift; s < refShift + cap; s++)
     {
      long d = UTCDayKeyOfBar(s);
      if(d < 0 || d < day)
         break;
      if(d > day)
         continue;
      int hr = UTCHourOfBar(s);
      if(hr >= InpRangeStartUTC && hr < InpRangeEndUTC)
        {
         double bh = iHigh(_Symbol, _Period, s);
         double bl = iLow(_Symbol, _Period, s);
         if(!found) { hi = bh; lo = bl; found = true; }
         else       { hi = MathMax(hi, bh); lo = MathMin(lo, bl); }
        }
     }
   return(found);
  }

//+------------------------------------------------------------------+
//| 5. INDICATOR / PRICE HELPERS                                     |
//+------------------------------------------------------------------+
double ATRAt(const int shift)
  {
   double buf[1];
   if(CopyBuffer(gHATR, 0, shift, 1, buf) != 1)
      return(0.0);
   return(buf[0]);
  }

double EMAAt(const int shift)
  {
   if(gHEMA == INVALID_HANDLE)
      return(0.0);
   double buf[1];
   if(CopyBuffer(gHEMA, 0, shift, 1, buf) != 1)
      return(0.0);
   return(buf[0]);
  }

// highest high of `count` bars starting at `start` (inclusive)
double HighestHigh(const int start, const int count)
  {
   int idx = iHighest(_Symbol, _Period, MODE_HIGH, count, start);
   return(idx < 0 ? 0.0 : iHigh(_Symbol, _Period, idx));
  }

double LowestLow(const int start, const int count)
  {
   int idx = iLowest(_Symbol, _Period, MODE_LOW, count, start);
   return(idx < 0 ? 0.0 : iLow(_Symbol, _Period, idx));
  }

double SpreadPoints()
  {
   MqlTick tk;
   if(!SymbolInfoTick(_Symbol, tk) || _Point <= 0.0)
      return(0.0);
   return((tk.ask - tk.bid) / _Point);
  }

//+------------------------------------------------------------------+
//| 6. SIGNAL ENGINE  (evaluated on the just-closed bar, shift 1)    |
//+------------------------------------------------------------------+
// returns +1 long, -1 short, 0 none
int EntrySignal()
  {
   if(InpMode == MODE_DONCHIAN)
      return(DonchianSignal());
   return(SessionSignal());
  }

int DonchianSignal()
  {
   double hh = HighestHigh(2, InpEntryChannel);
   double ll = LowestLow(2, InpEntryChannel);
   if(hh <= 0.0 || ll <= 0.0 || gClose1 <= 0.0)
      return(0);
   if(!WeekdayAllowed(1))
     {
      gSignalText = "weekday filtered";
      return(0);
     }
   bool trendOKLong  = true;
   bool trendOKShort = true;
   if(InpTrendEMAPeriod > 0 && gEMA1 > 0.0)
     {
      trendOKLong  = gClose1 > gEMA1;
      trendOKShort = gClose1 < gEMA1;
     }
   gSignalText = StringFormat("chan %s / %s",
                 DoubleToString(hh, _Digits), DoubleToString(ll, _Digits));
   if(gClose1 > hh && trendOKLong)
     {
      gSignalText = "LONG breakout";
      return(1);
     }
   if(gClose1 < ll && trendOKShort)
     {
      gSignalText = "SHORT breakout";
      return(-1);
     }
   return(0);
  }

// range-width filter, judged ONCE per day on the ATR of the earliest bar of
// today's entry window - deterministic, so backtest/restart behavior match
bool RangeWidthOK()
  {
   if(InpMinRangeATR <= 0.0 && InpMaxRangeATR <= 0.0)
      return(true);
   long day = UTCDayKeyOfBar(1);
   int refShift = -1;
   int cap = DayScanCap();
   for(int s = 1; s < 1 + cap; s++)
     {
      long d = UTCDayKeyOfBar(s);
      if(d < 0 || d < day)
         break;
      int hh = UTCHourOfBar(s);
      if(hh >= InpRangeEndUTC && hh < InpEntryCutoffUTC)
         refShift = s;                 // keep the oldest matching bar
     }
   if(refShift < 0)
      return(true);
   double a0 = ATRAt(refShift);
   if(a0 <= 0.0)
      return(true);
   double w = gRangeHi - gRangeLo;
   if(InpMinRangeATR > 0.0 && w < InpMinRangeATR * a0)
      return(false);
   if(InpMaxRangeATR > 0.0 && w > InpMaxRangeATR * a0)
      return(false);
   return(true);
  }

int SessionSignal()
  {
   int hr = UTCHourOfBar(1);
   if(hr < 0)
      return(0);
   gRangeReady = SessionRange(1, gRangeHi, gRangeLo);

   if(hr < InpRangeEndUTC)
     {
      gSignalText = gRangeReady
                    ? StringFormat("building range %s/%s",
                      DoubleToString(gRangeHi, _Digits), DoubleToString(gRangeLo, _Digits))
                    : "waiting for range window";
      return(0);
     }
   if(hr >= InpEntryCutoffUTC)
     {
      gSignalText = (hr >= InpForceCloseUTC) ? "session over" : "entry window closed";
      return(0);
     }
   if(!gRangeReady)
     {
      gSignalText = "no range today";
      return(0);
     }
   if(!WeekdayAllowed(1))
     {
      gSignalText = "weekday filtered";
      return(0);
     }
   if(!RangeWidthOK())
     {
      gSignalText = "range width filtered";
      return(0);
     }

   double bufUp = gRangeHi + InpBufferATR * gATR1;
   double bufDn = gRangeLo - InpBufferATR * gATR1;
   gSignalText = StringFormat("armed %s / %s",
                 DoubleToString(bufUp, _Digits), DoubleToString(bufDn, _Digits));

   bool longNow  = gClose1 > bufUp;
   bool shortNow = gClose1 < bufDn;
   if(!longNow && !shortNow)
      return(0);

   // only the FIRST breakout close of the day per direction counts:
   // if an earlier bar of today already closed beyond the range inside the
   // entry window, the signal was consumed then (restart-safe, no state).
   int cap = DayScanCap();
   for(int s = 2; s < 2 + cap; s++)
     {
      long d = UTCDayKeyOfBar(s);
      if(d < 0 || d != UTCDayKeyOfBar(1))
         break;
      int h2 = UTCHourOfBar(s);
      if(h2 < InpRangeEndUTC || h2 >= InpEntryCutoffUTC)
         continue;
      double a2 = ATRAt(s);
      double c2 = iClose(_Symbol, _Period, s);
      if(longNow && c2 > gRangeHi + InpBufferATR * a2)
         longNow = false;
      if(shortNow && c2 < gRangeLo - InpBufferATR * a2)
         shortNow = false;
      if(!longNow && !shortNow)
         break;
     }
   if(longNow)
     {
      gSignalText = "LONG range breakout";
      return(1);
     }
   if(shortNow)
     {
      gSignalText = "SHORT range breakout";
      return(-1);
     }
   return(0);
  }

// strategy-level exit for the open position (Donchian opposite channel)
bool StrategyExitSignal(const int dir)
  {
   if(InpMode != MODE_DONCHIAN)
      return(false);
   if(dir > 0)
     {
      double xl = LowestLow(2, InpExitChannel);
      return(xl > 0.0 && gClose1 < xl);
     }
   double xh = HighestHigh(2, InpExitChannel);
   return(xh > 0.0 && gClose1 > xh);
  }

//+------------------------------------------------------------------+
//| 7. POSITION / RISK HELPERS                                       |
//+------------------------------------------------------------------+
ulong FindPosition()
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong tk = PositionGetTicket(i);
      if(tk == 0)
         continue;
      if(PositionGetString(POSITION_SYMBOL) == _Symbol &&
         PositionGetInteger(POSITION_MAGIC) == InpMagic)
         return(tk);
     }
   return(0);
  }

double NormalizeLots(double lots)
  {
   double minL = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxL = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(step <= 0.0)
      step = 0.01;
   lots = MathFloor(lots / step + 1e-9) * step;
   lots = MathMax(minL, MathMin(maxL, lots));
   return(NormalizeDouble(lots, 8));
  }

// risk-based position size for a stop distance in price units
double CalcLots(const double slDist, const int dir)
  {
   if(InpRiskMode == RISK_FIXED)
      return(NormalizeLots(InpFixedLots));
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickVal  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   if(tickSize <= 0.0 || tickVal <= 0.0 || slDist <= 0.0)
      return(0.0);
   double lossPerLot = slDist / tickSize * tickVal;
   if(lossPerLot <= 0.0)
      return(0.0);
   double riskPct = EffectiveRiskPercent() * gNextRiskMult;
   if(InpMaxRiskPerTrade > 0.0)
      riskPct = MathMin(riskPct, InpMaxRiskPerTrade);
   double riskMoney = AccountInfoDouble(ACCOUNT_EQUITY) * riskPct / 100.0;
   double lots = NormalizeLots(riskMoney / lossPerLot);

   // margin sanity: keep the order inside 95% of free margin
   MqlTick tk;
   if(SymbolInfoTick(_Symbol, tk))
     {
      double price = (dir > 0) ? tk.ask : tk.bid;
      double margin = 0.0;
      ENUM_ORDER_TYPE ot = (dir > 0) ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;
      if(OrderCalcMargin(ot, _Symbol, lots, price, margin) && margin > 0.0)
        {
         double freeM = AccountInfoDouble(ACCOUNT_MARGIN_FREE) * 0.95;
         if(margin > freeM && freeM > 0.0)
            lots = NormalizeLots(lots * freeM / margin);
        }
     }
   return(lots);
  }

// respect the broker's minimum stop distance
double MinStopDistance()
  {
   long lvl = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   return((double)lvl * _Point);
  }

//+------------------------------------------------------------------+
//| 8. RISK FILTERS                                                  |
//+------------------------------------------------------------------+
double TodayRealized()
  {
   datetime utcNow = (datetime)((long)TimeCurrent() - gOffsetSec);
   datetime dayStartServer = (datetime)(((long)utcNow / 86400) * 86400 + gOffsetSec);
   if(!HistorySelect(dayStartServer, TimeCurrent() + 60))
      return(0.0);
   double sum = 0.0;
   for(int i = HistoryDealsTotal() - 1; i >= 0; i--)
     {
      ulong tk = HistoryDealGetTicket(i);
      if(tk == 0)
         continue;
      if(HistoryDealGetInteger(tk, DEAL_MAGIC) != InpMagic)
         continue;
      if(HistoryDealGetString(tk, DEAL_SYMBOL) != _Symbol)
         continue;
      sum += HistoryDealGetDouble(tk, DEAL_PROFIT)
           + HistoryDealGetDouble(tk, DEAL_SWAP)
           + HistoryDealGetDouble(tk, DEAL_COMMISSION);
     }
   return(sum);
  }

// cached today-P/L for the dashboard (full scan at most every 2s or when a
// deal of ours is booked)
double TodayRealizedCached()
  {
   uint now = GetTickCount();
   if(gStatsDirty || now - gTodayCacheAt > 2000)
     {
      gTodayCache   = TodayRealized();
      gTodayCacheAt = now;
      gStatsDirty   = false;
     }
   return(gTodayCache);
  }

// tick-level session force close: mirrors the backtest (position leaves at
// (close_hour+1):00 UTC) and also sweeps positions stranded by an early
// Friday market close as soon as the market reopens
void SessionTickForceClose()
  {
   if(InpMode != MODE_SESSION)
      return;
   ulong tk = FindPosition();
   if(tk == 0 || !PositionSelectByTicket(tk))
      return;
   long utcNow = (long)TimeCurrent() - gOffsetSec;
   int  hr     = (int)((utcNow / 3600) % 24);
   long today  = utcNow / 86400;
   long openDay = ((long)PositionGetInteger(POSITION_TIME) - gOffsetSec) / 86400;
   if(hr >= InpForceCloseUTC + 1 || today > openDay)
      ClosePosition(tk, "session close");
  }

// true when the daily loss limit is breached
bool DailyLossBreached()
  {
   if(InpMaxDailyLossPct <= 0.0)
      return(false);
   double realized = TodayRealized();
   double floating = 0.0;
   ulong tk = FindPosition();
   if(tk > 0 && PositionSelectByTicket(tk))
      floating = PositionGetDouble(POSITION_PROFIT)
               + PositionGetDouble(POSITION_SWAP);
   double dayStartBalance = AccountInfoDouble(ACCOUNT_BALANCE) - realized;
   if(dayStartBalance <= 0.0)
      return(false);
   return(realized + floating <= -InpMaxDailyLossPct / 100.0 * dayStartBalance);
  }

bool TradingAllowed()
  {
   gBlockReason = "";
   if(gPaused)
     { gBlockReason = "paused by user";        return(false); }
   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) ||
      !MQLInfoInteger(MQL_TRADE_ALLOWED))
     { gBlockReason = "algo trading disabled"; return(false); }
   if(!AccountInfoInteger(ACCOUNT_TRADE_ALLOWED) ||
      !AccountInfoInteger(ACCOUNT_TRADE_EXPERT))
     { gBlockReason = "account blocks EAs";    return(false); }
   long tm = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_MODE);
   if(tm == SYMBOL_TRADE_MODE_DISABLED || tm == SYMBOL_TRADE_MODE_CLOSEONLY)
     { gBlockReason = "symbol trade disabled"; return(false); }
   return(true);
  }

bool EntryFiltersPass(const int dir)
  {
   if(dir > 0 && !InpAllowLong)   return(false);
   if(dir < 0 && !InpAllowShort)  return(false);
   if(InpMaxSpreadPoints > 0.0 && SpreadPoints() > InpMaxSpreadPoints)
     {
      gBlockReason = "spread too high";
      return(false);
     }
   if(DailyLossBreached())
     {
      gBlockReason = "daily loss limit hit";
      return(false);
     }
   return(true);
  }

//+------------------------------------------------------------------+
//| 8b. RECOVERY LAYER                                               |
//+------------------------------------------------------------------+
// walk our closed trades newest-first: consecutive losses + loss deficit
void RefreshLossStreak()
  {
   gConsecLosses = 0;
   gCumLoss = 0.0;
   datetime from = (datetime)((long)TimeCurrent() - 120 * 86400);
   if(!HistorySelect(from, TimeCurrent() + 60))
      return;
   int total = HistoryDealsTotal();
   for(int i = total - 1; i >= 0; i--)
     {
      ulong tk = HistoryDealGetTicket(i);
      if(tk == 0)
         continue;
      if(HistoryDealGetInteger(tk, DEAL_MAGIC) != InpMagic)
         continue;
      if(HistoryDealGetString(tk, DEAL_SYMBOL) != _Symbol)
         continue;
      long entry = HistoryDealGetInteger(tk, DEAL_ENTRY);
      if(entry != DEAL_ENTRY_OUT && entry != DEAL_ENTRY_INOUT &&
         entry != DEAL_ENTRY_OUT_BY)
         continue;
      double p = HistoryDealGetDouble(tk, DEAL_PROFIT)
               + HistoryDealGetDouble(tk, DEAL_SWAP)
               + HistoryDealGetDouble(tk, DEAL_COMMISSION);
      if(p < 0.0)
        {
         gConsecLosses++;
         gCumLoss += -p;
        }
      else
         break;                       // streak ends at the latest winner
     }
  }

// effective risk % for the next trade under the selected recovery mode
double EffectiveRiskPercent()
  {
   double r = InpRiskPercent;
   if(InpRecoveryMode == RECOVERY_MULTIPLIER &&
      InpMartMaxSteps > 0 && gConsecLosses > 0)
      r *= MathPow(InpMartMultiplier,
                   MathMin(gConsecLosses, InpMartMaxSteps));
   else if(InpRecoveryMode == RECOVERY_TARGET && InpRecoveryTargetR > 0.0)
     {
      double eq = AccountInfoDouble(ACCOUNT_EQUITY);
      if(gCumLoss > 0.0 && eq > 0.0)
         r += 100.0 * gCumLoss / InpRecoveryTargetR / eq;
     }
   if(InpMaxRiskPerTrade > 0.0)
      r = MathMin(r, InpMaxRiskPerTrade);
   return r;
  }

// count today's re-entry orders (tagged by comment) for the chain step
int ReentriesUsedToday()
  {
   datetime utcNow = (datetime)((long)TimeCurrent() - gOffsetSec);
   datetime dayStartServer = (datetime)(((long)utcNow / 86400) * 86400 + gOffsetSec);
   if(!HistorySelect(dayStartServer, TimeCurrent() + 60))
      return(0);
   int used = 0;
   for(int i = HistoryDealsTotal() - 1; i >= 0; i--)
     {
      ulong tk = HistoryDealGetTicket(i);
      if(tk == 0)
         continue;
      if(HistoryDealGetInteger(tk, DEAL_MAGIC) != InpMagic)
         continue;
      if(HistoryDealGetString(tk, DEAL_SYMBOL) != _Symbol)
         continue;
      if(HistoryDealGetInteger(tk, DEAL_ENTRY) != DEAL_ENTRY_IN)
         continue;
      if(StringFind(HistoryDealGetString(tk, DEAL_COMMENT), "APXR-RE") >= 0)
         used++;
     }
   return(used);
  }

// direction of an SL loss that closed during the just-finished bar (0 = none)
int SLLossLastBar()
  {
   datetime b1 = iTime(_Symbol, _Period, 1);
   datetime b0 = iTime(_Symbol, _Period, 0);
   if(b1 == 0 || b0 == 0)
      return(0);
   if(!HistorySelect(b1, TimeCurrent() + 60))
      return(0);
   for(int i = HistoryDealsTotal() - 1; i >= 0; i--)
     {
      ulong tk = HistoryDealGetTicket(i);
      if(tk == 0)
         continue;
      if(HistoryDealGetInteger(tk, DEAL_MAGIC) != InpMagic)
         continue;
      if(HistoryDealGetString(tk, DEAL_SYMBOL) != _Symbol)
         continue;
      long entry = HistoryDealGetInteger(tk, DEAL_ENTRY);
      if(entry != DEAL_ENTRY_OUT && entry != DEAL_ENTRY_INOUT &&
         entry != DEAL_ENTRY_OUT_BY)
         continue;
      datetime dt = (datetime)HistoryDealGetInteger(tk, DEAL_TIME);
      if(dt < b1 || dt >= b0)
         continue;
      if(HistoryDealGetInteger(tk, DEAL_REASON) != DEAL_REASON_SL)
         continue;
      double p = HistoryDealGetDouble(tk, DEAL_PROFIT)
               + HistoryDealGetDouble(tk, DEAL_SWAP)
               + HistoryDealGetDouble(tk, DEAL_COMMISSION);
      if(p >= 0.0)
         continue;
      // OUT deal type is opposite to the lost position's direction
      return(HistoryDealGetInteger(tk, DEAL_TYPE) == DEAL_TYPE_SELL ? 1 : -1);
     }
   return(0);
  }

// same-day re-entry after an SL loss (session mode), engine-consistent
void TryReentry()
  {
   if(InpMode != MODE_SESSION || InpReentryMax <= 0 || gEquityHalt)
      return;
   if(FindPosition() != 0)
      return;
   int dir = SLLossLastBar();
   if(dir == 0)
      return;
   int used = ReentriesUsedToday();
   if(used >= InpReentryMax)
      return;
   long utcNow = (long)TimeCurrent() - gOffsetSec;
   int hr = (int)((utcNow / 3600) % 24);
   if(hr >= InpForceCloseUTC)
      return;
   if(!WeekdayAllowed(1))
      return;
   if(!TradingAllowed() || !EntryFiltersPass(dir))
      return;
   gNextRiskMult = MathPow(InpReentryMult, used + 1);
   gNextComment  = InpTradeComment + " APXR-RE";
   Print(StringFormat("[Apex] re-entry %d/%d after SL loss, risk mult %.2f",
         used + 1, InpReentryMax, gNextRiskMult));
   OpenTrade(dir);
   gNextRiskMult = 1.0;
   gNextComment  = "";
  }

// equity stop: flatten and pause when equity sinks X% below its peak
double PeakEquity()
  {
   double eq = AccountInfoDouble(ACCOUNT_EQUITY);
   double pk = LoadGV("peak", eq);
   if(eq > pk && !gEquityHalt)
     {
      pk = eq;
      SaveGV("peak", pk);
     }
   return(pk);
  }

void EquityStopCheck()
  {
   if(InpEquityStopPct <= 0.0 || gEquityHalt)
      return;
   double eq = AccountInfoDouble(ACCOUNT_EQUITY);
   double pk = PeakEquity();
   if(eq <= pk * (1.0 - InpEquityStopPct / 100.0))
     {
      gEquityHalt = true;
      gPaused = true;
      SaveGV("paused", 1.0);
      ulong tk = FindPosition();
      if(tk > 0)
         ClosePosition(tk, "EQUITY STOP");
      Print(StringFormat("[Apex] EQUITY STOP hit: equity %.2f <= %.2f (peak %.2f). EA paused.",
            eq, pk * (1.0 - InpEquityStopPct / 100.0), pk));
      if(gUIActive)
        {
         ObjectSetString(0, PFX + "btnpause", OBJPROP_TEXT, "RESUME");
         ObjectSetInteger(0, PFX + "btnpause", OBJPROP_BGCOLOR, COL_GREEN);
         UpdatePanel();
        }
     }
  }

//+------------------------------------------------------------------+
//| 9. TRADE EXECUTION                                               |
//+------------------------------------------------------------------+
bool RetryableRetcode(const uint rc)
  {
   return(rc == TRADE_RETCODE_REQUOTE || rc == TRADE_RETCODE_PRICE_CHANGED ||
          rc == TRADE_RETCODE_PRICE_OFF || rc == TRADE_RETCODE_TIMEOUT ||
          rc == TRADE_RETCODE_CONNECTION);
  }

void OpenTrade(const int dir)
  {
   if(gATR1 <= 0.0)
      return;
   double slDist = InpSLxATR * gATR1;
   slDist = MathMax(slDist, MinStopDistance());
   double lots = CalcLots(slDist, dir);
   double minL = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   if(lots < minL || lots <= 0.0)
     {
      Print("[Apex] skip entry: computed lots below minimum (", lots, ")");
      return;
     }

   for(int attempt = 0; attempt < 3; attempt++)
     {
      MqlTick tk;
      if(!SymbolInfoTick(_Symbol, tk))
         return;
      double price = (dir > 0) ? tk.ask : tk.bid;
      double sl = (dir > 0) ? price - slDist : price + slDist;
      double tp = 0.0;
      if(InpTPxATR > 0.0)
        {
         double tpDist = MathMax(InpTPxATR * gATR1, MinStopDistance());
         tp = (dir > 0) ? price + tpDist : price - tpDist;
        }
      sl = NormalizeDouble(sl, _Digits);
      tp = NormalizeDouble(tp, _Digits);

      string cmt = (gNextComment != "") ? gNextComment : InpTradeComment;
      bool ok = (dir > 0)
                ? gTrade.Buy(lots, _Symbol, 0.0, sl, tp, cmt)
                : gTrade.Sell(lots, _Symbol, 0.0, sl, tp, cmt);
      uint rc = gTrade.ResultRetcode();
      if(ok && (rc == TRADE_RETCODE_DONE || rc == TRADE_RETCODE_PLACED ||
                rc == TRADE_RETCODE_DONE_PARTIAL))
        {
         ulong ptk = FindPosition();
         if(ptk > 0)
            GlobalVariableSet(RiskGVKey(ptk), slDist);
         Print(StringFormat("[Apex] %s %s lots at market, SL dist %s",
               dir > 0 ? "BUY" : "SELL", DoubleToString(lots, 2),
               DoubleToString(slDist, _Digits)));
         return;
        }
      Print("[Apex] open attempt ", attempt + 1, " failed: ", rc, " ",
            gTrade.ResultRetcodeDescription());
      if(!RetryableRetcode(rc))
         return;
      Sleep(300);
     }
  }

string RiskGVKey(const ulong ticket)
  {
   long id = (long)ticket;
   if(PositionSelectByTicket(ticket))
      id = PositionGetInteger(POSITION_IDENTIFIER);
   return StringFormat("APXR_risk_%I64d", id);
  }

void ClosePosition(const ulong ticket, const string why)
  {
   string gvKey = RiskGVKey(ticket);   // resolve while the position exists
   for(int attempt = 0; attempt < 3; attempt++)
     {
      if(!PositionSelectByTicket(ticket))
         return;                       // already gone
      bool ok = gTrade.PositionClose(ticket, InpSlippagePoints);
      uint rc = gTrade.ResultRetcode();
      if(ok && (rc == TRADE_RETCODE_DONE || rc == TRADE_RETCODE_DONE_PARTIAL ||
                rc == TRADE_RETCODE_PLACED))
        {
         Print("[Apex] closed position (", why, ")");
         GlobalVariableDel(gvKey);
         return;
        }
      Print("[Apex] close attempt ", attempt + 1, " failed: ", rc, " ",
            gTrade.ResultRetcodeDescription());
      if(!RetryableRetcode(rc))
         return;
      Sleep(300);
     }
  }

void ModifyStops(const ulong ticket, const double sl, const double tp)
  {
   if(!PositionSelectByTicket(ticket))
      return;
   double curSL = PositionGetDouble(POSITION_SL);
   double curTP = PositionGetDouble(POSITION_TP);
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   if(tickSize <= 0.0)
      tickSize = _Point;
   if(MathAbs(sl - curSL) < tickSize && MathAbs(tp - curTP) < tickSize)
      return;

   // candidate SL must stay on the valid side of the market by the broker
   // minimum (stops level / freeze level); otherwise retry next bar
   MqlTick tk;
   if(SymbolInfoTick(_Symbol, tk) && sl > 0.0)
     {
      double freeze  = (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL) * _Point;
      double minDist = MathMax(MinStopDistance(), freeze);
      long ptype = PositionGetInteger(POSITION_TYPE);
      if(ptype == POSITION_TYPE_BUY  && sl > tk.bid - minDist)
         return;
      if(ptype == POSITION_TYPE_SELL && sl < tk.ask + minDist)
         return;
     }
   if(!gTrade.PositionModify(ticket, NormalizeDouble(sl, _Digits),
                             NormalizeDouble(tp, _Digits)))
      Print("[Apex] modify failed: ", gTrade.ResultRetcode(), " ",
            gTrade.ResultRetcodeDescription());
  }

//+------------------------------------------------------------------+
//| 10. POSITION MANAGEMENT (once per new bar)                       |
//+------------------------------------------------------------------+
void ManagePosition(const ulong ticket)
  {
   if(!PositionSelectByTicket(ticket))
      return;
   int  dir     = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY) ? 1 : -1;
   double entry = PositionGetDouble(POSITION_PRICE_OPEN);
   double sl    = PositionGetDouble(POSITION_SL);
   double tp    = PositionGetDouble(POSITION_TP);

   // -- 0) daily-loss flatten (optional)
   if(InpFlattenOnDailyLoss && DailyLossBreached())
     {
      ClosePosition(ticket, "daily loss guard");
      return;
     }

   // -- 1) session force close
   if(InpMode == MODE_SESSION && UTCHourOfBar(1) >= InpForceCloseUTC)
     {
      ClosePosition(ticket, "session close");
      return;
     }

   // -- 2) strategy exit (Donchian opposite channel)
   if(StrategyExitSignal(dir))
     {
      ClosePosition(ticket, "exit channel");
      return;
     }

   // -- 3) time exit
   if(InpMaxBarsInTrade > 0)
     {
      datetime opened = (datetime)PositionGetInteger(POSITION_TIME);
      int shift = iBarShift(_Symbol, _Period, opened);
      if(shift - 1 >= InpMaxBarsInTrade)
        {
         ClosePosition(ticket, "time exit");
         return;
        }
     }

   // -- 4) break-even
   double newSL = sl;
   if(InpBreakevenR > 0.0)
     {
      double initRisk = LoadRisk(ticket);
      if(initRisk > 0.0 && (gClose1 - entry) * dir >= InpBreakevenR * initRisk)
        {
         double be = entry + dir * InpBEOffsetPoints * _Point;
         if((be - newSL) * dir > 0 || newSL == 0.0)
            newSL = be;
        }
     }

   // -- 5) chandelier ATR trailing on the closed bar
   if(InpTrailxATR > 0.0 && gATR1 > 0.0)
     {
      double cand = gClose1 - dir * InpTrailxATR * gATR1;
      if((cand - newSL) * dir > 0 || newSL == 0.0)
         newSL = cand;
     }

   if(newSL != sl)
      ModifyStops(ticket, newSL, tp);
  }

double LoadRisk(const ulong ticket)
  {
   string n = RiskGVKey(ticket);
   if(GlobalVariableCheck(n))
      return(GlobalVariableGet(n));
   return(InpSLxATR * gATR1);          // fallback after restart
  }

//+------------------------------------------------------------------+
//| 11. MAIN BAR PROCESSOR                                           |
//+------------------------------------------------------------------+
void ProcessNewBar()
  {
   UpdateGMTOffset();

   gATR1   = ATRAt(1);
   gEMA1   = EMAAt(1);
   gClose1 = iClose(_Symbol, _Period, 1);
   if(gClose1 <= 0.0)
      return;

   // ---- manage the open position first (exits for the closed bar) ----
   ulong ticket = FindPosition();
   int hadDir = 0;
   if(ticket > 0 && PositionSelectByTicket(ticket))
      hadDir = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY) ? 1 : -1;
   if(ticket > 0)
      ManagePosition(ticket);
   ulong after = FindPosition();
   bool closedThisBar = (ticket > 0 && after == 0);
   ticket = after;

   // ---- recovery layer: refresh sizing state, then pending re-entry ----
   RefreshLossStreak();
   TryReentry();
   ticket = FindPosition();

   // ---- entries / reversals ----
   int sig = EntrySignal();
   if(sig == 0)
      return;
   if(!TradingAllowed())
      return;

   if(ticket == 0)
     {
      // an opposite entry right after this bar's exit is a reverse in
      // disguise - honour the reverse switch there as well
      if(closedThisBar && !InpAllowReverse && sig == -hadDir)
         return;
      if(EntryFiltersPass(sig))
         OpenTrade(sig);
      return;
     }

   // stop-and-reverse (Donchian mode only)
   if(InpMode == MODE_DONCHIAN && InpAllowReverse && PositionSelectByTicket(ticket))
     {
      int dir = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY) ? 1 : -1;
      if(dir != sig)
        {
         ClosePosition(ticket, "reverse");
         if(FindPosition() == 0 && EntryFiltersPass(sig))
            OpenTrade(sig);
        }
     }
  }

//+------------------------------------------------------------------+
//| 12. LIFETIME STATISTICS                                          |
//+------------------------------------------------------------------+
void RebuildStats()
  {
   gStTrades = 0;
   gStWins = 0;
   gStGrossWin = 0.0;
   gStGrossLoss = 0.0;
   gStNetProfit = 0.0;
   if(!HistorySelect(0, TimeCurrent() + 86400))
      return;
   int total = HistoryDealsTotal();
   for(int i = 0; i < total; i++)
     {
      ulong tk = HistoryDealGetTicket(i);
      if(tk == 0)
         continue;
      if(HistoryDealGetInteger(tk, DEAL_MAGIC) != InpMagic)
         continue;
      if(HistoryDealGetString(tk, DEAL_SYMBOL) != _Symbol)
         continue;
      double p = HistoryDealGetDouble(tk, DEAL_PROFIT)
               + HistoryDealGetDouble(tk, DEAL_SWAP)
               + HistoryDealGetDouble(tk, DEAL_COMMISSION);
      gStNetProfit += p;
      long entry = HistoryDealGetInteger(tk, DEAL_ENTRY);
      if(entry == DEAL_ENTRY_OUT || entry == DEAL_ENTRY_INOUT ||
         entry == DEAL_ENTRY_OUT_BY)
        {
         gStTrades++;
         if(p >= 0.0) { gStWins++; gStGrossWin += p; }
         else         { gStGrossLoss += -p; }
        }
     }
  }

//+------------------------------------------------------------------+
//| 13. DASHBOARD                                                    |
//+------------------------------------------------------------------+
int PanelHeight()
  {
   return(HDR_H + (gCollapsed ? 0 : N_ROWS * ROW_H + 2 * PAD + BTN_H + PAD));
  }

void MakeRect(const string name, const int x, const int y, const int w,
              const int h, const color bg, const color border)
  {
   string n = PFX + name;
   if(ObjectFind(0, n) < 0)
      ObjectCreate(0, n, OBJ_RECTANGLE_LABEL, 0, 0, 0);
   ObjectSetInteger(0, n, OBJPROP_CORNER, CORNER_LEFT_UPPER);
   ObjectSetInteger(0, n, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, n, OBJPROP_YDISTANCE, y);
   ObjectSetInteger(0, n, OBJPROP_XSIZE, w);
   ObjectSetInteger(0, n, OBJPROP_YSIZE, h);
   ObjectSetInteger(0, n, OBJPROP_BGCOLOR, bg);
   ObjectSetInteger(0, n, OBJPROP_BORDER_TYPE, BORDER_FLAT);
   ObjectSetInteger(0, n, OBJPROP_COLOR, border);
   ObjectSetInteger(0, n, OBJPROP_BACK, false);
   ObjectSetInteger(0, n, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, n, OBJPROP_HIDDEN, true);
   ObjectSetInteger(0, n, OBJPROP_ZORDER, 0);
  }

void MakeLabel(const string name, const int x, const int y, const string text,
               const color clr, const int size, const string font)
  {
   string n = PFX + name;
   if(ObjectFind(0, n) < 0)
      ObjectCreate(0, n, OBJ_LABEL, 0, 0, 0);
   ObjectSetInteger(0, n, OBJPROP_CORNER, CORNER_LEFT_UPPER);
   ObjectSetInteger(0, n, OBJPROP_ANCHOR, ANCHOR_LEFT_UPPER);
   ObjectSetInteger(0, n, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, n, OBJPROP_YDISTANCE, y);
   ObjectSetString(0, n, OBJPROP_TEXT, text);
   ObjectSetInteger(0, n, OBJPROP_COLOR, clr);
   ObjectSetInteger(0, n, OBJPROP_FONTSIZE, size);
   ObjectSetString(0, n, OBJPROP_FONT, font);
   ObjectSetInteger(0, n, OBJPROP_BACK, false);
   ObjectSetInteger(0, n, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, n, OBJPROP_HIDDEN, true);
   ObjectSetInteger(0, n, OBJPROP_ZORDER, 2);
  }

void MakeButton(const string name, const int x, const int y, const int w,
                const int h, const string text, const color bg)
  {
   string n = PFX + name;
   if(ObjectFind(0, n) < 0)
      ObjectCreate(0, n, OBJ_BUTTON, 0, 0, 0);
   ObjectSetInteger(0, n, OBJPROP_CORNER, CORNER_LEFT_UPPER);
   ObjectSetInteger(0, n, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, n, OBJPROP_YDISTANCE, y);
   ObjectSetInteger(0, n, OBJPROP_XSIZE, w);
   ObjectSetInteger(0, n, OBJPROP_YSIZE, h);
   ObjectSetString(0, n, OBJPROP_TEXT, text);
   ObjectSetInteger(0, n, OBJPROP_BGCOLOR, bg);
   ObjectSetInteger(0, n, OBJPROP_COLOR, C'240,244,250');
   ObjectSetInteger(0, n, OBJPROP_BORDER_COLOR, COL_BORDER);
   ObjectSetInteger(0, n, OBJPROP_FONTSIZE, 8);
   ObjectSetString(0, n, OBJPROP_FONT, "Arial");
   ObjectSetInteger(0, n, OBJPROP_STATE, false);
   ObjectSetInteger(0, n, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, n, OBJPROP_HIDDEN, true);
   ObjectSetInteger(0, n, OBJPROP_ZORDER, 3);
  }

void CreatePanel()
  {
   MakeRect("bg", gPX, gPY, PANEL_W, PanelHeight(), COL_BG, COL_BORDER);
   MakeRect("hdr", gPX, gPY, PANEL_W, HDR_H, COL_HDR, COL_BORDER);
   MakeLabel("title", gPX + PAD, gPY + 5, "APEX RECOVERY", COL_AMBER, 10, "Arial Black");
   MakeLabel("ver", gPX + 150, gPY + 8, "v1.1", COL_DIM, 8, "Arial");
   MakeButton("btncol", gPX + PANEL_W - 24, gPY + 4, 18, 18, "-", COL_HDR);

   int y = gPY + HDR_H + PAD;
   for(int i = 0; i < N_ROWS; i++)
     {
      MakeLabel(StringFormat("lab%d", i), gPX + PAD, y, RowLabels[i], COL_DIM, 8, "Arial");
      MakeLabel(StringFormat("val%d", i), gPX + 108, y, "-", COL_TEXT, 8, "Consolas");
      y += ROW_H;
     }
   y += PAD;
   int bw = (PANEL_W - 3 * PAD) / 2;
   MakeButton("btnpause", gPX + PAD, y, bw, BTN_H,
              gPaused ? "RESUME" : "PAUSE", gPaused ? COL_GREEN : C'55,62,78');
   MakeButton("btnclose", gPX + 2 * PAD + bw, y, bw, BTN_H, "CLOSE POS", C'112,45,45');
   ApplyCollapse();
   ChartRedraw();
  }

void ApplyCollapse()
  {
   long vis = gCollapsed ? OBJ_NO_PERIODS : OBJ_ALL_PERIODS;
   for(int i = 0; i < N_ROWS; i++)
     {
      ObjectSetInteger(0, PFX + StringFormat("lab%d", i), OBJPROP_TIMEFRAMES, vis);
      ObjectSetInteger(0, PFX + StringFormat("val%d", i), OBJPROP_TIMEFRAMES, vis);
     }
   ObjectSetInteger(0, PFX + "btnpause", OBJPROP_TIMEFRAMES, vis);
   ObjectSetInteger(0, PFX + "btnclose", OBJPROP_TIMEFRAMES, vis);
   ObjectSetInteger(0, PFX + "bg", OBJPROP_YSIZE, PanelHeight());
   ObjectSetString(0, PFX + "btncol", OBJPROP_TEXT, gCollapsed ? "+" : "-");
  }

void MovePanel(const int nx, const int ny)
  {
   int dx = nx - gPX, dy = ny - gPY;
   if(dx == 0 && dy == 0)
      return;
   gPX = nx;
   gPY = ny;
   long total = ObjectsTotal(0, 0, -1);
   for(long i = 0; i < total; i++)
     {
      string n = ObjectName(0, (int)i, 0, -1);
      if(StringFind(n, PFX) != 0)
         continue;
      ObjectSetInteger(0, n, OBJPROP_XDISTANCE,
                       ObjectGetInteger(0, n, OBJPROP_XDISTANCE) + dx);
      ObjectSetInteger(0, n, OBJPROP_YDISTANCE,
                       ObjectGetInteger(0, n, OBJPROP_YDISTANCE) + dy);
     }
   ChartRedraw();
  }

void SetVal(const int row, const string text, const color clr)
  {
   string n = PFX + StringFormat("val%d", row);
   ObjectSetString(0, n, OBJPROP_TEXT, text);
   ObjectSetInteger(0, n, OBJPROP_COLOR, clr);
  }

string Money(const double v)
  {
   return DoubleToString(v, 2) + " " + AccountInfoString(ACCOUNT_CURRENCY);
  }

void UpdatePanel()
  {
   if(!gUIActive)
      return;

   // 0 status
   bool ok = TradingAllowed();
   if(ok)
      SetVal(0, "ACTIVE", COL_GREEN);
   else
      SetVal(0, "BLOCKED: " + gBlockReason, gPaused ? COL_AMBER : COL_RED);

   // 1 mode
   if(InpMode == MODE_DONCHIAN)
      SetVal(1, StringFormat("Donchian %d/%d EMA%d", InpEntryChannel,
             InpExitChannel, InpTrendEMAPeriod), COL_TEXT);
   else
      SetVal(1, StringFormat("Session %02d-%02d>%02d cl%02d UTC", InpRangeStartUTC,
             InpRangeEndUTC, InpEntryCutoffUTC, InpForceCloseUTC), COL_TEXT);

   // 2 symbol / tf
   string tf = StringSubstr(EnumToString(_Period), 7);
   SetVal(2, _Symbol + "  " + tf + (_Period == PERIOD_H1 ? "" : " (!)"),
          _Period == PERIOD_H1 ? COL_TEXT : COL_AMBER);

   // 3 spread
   double sp = SpreadPoints();
   color spc = COL_TEXT;
   if(InpMaxSpreadPoints > 0)
      spc = (sp > InpMaxSpreadPoints) ? COL_RED : COL_GREEN;
   SetVal(3, StringFormat("%.0f pts%s", sp, InpMaxSpreadPoints > 0
          ? StringFormat(" (max %.0f)", InpMaxSpreadPoints) : ""), spc);

   // 4 ATR
   SetVal(4, DoubleToString(gATR1, _Digits), COL_TEXT);

   // 5 signal
   SetVal(5, gSignalText, COL_BLUE);

   // 6..8 position block
   ulong tk = FindPosition();
   if(tk > 0 && PositionSelectByTicket(tk))
     {
      bool isBuy = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY);
      double lots  = PositionGetDouble(POSITION_VOLUME);
      double entry = PositionGetDouble(POSITION_PRICE_OPEN);
      double psl   = PositionGetDouble(POSITION_SL);
      double ptp   = PositionGetDouble(POSITION_TP);
      double prof  = PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
      SetVal(6, StringFormat("%s %s @ %s", isBuy ? "LONG" : "SHORT",
             DoubleToString(lots, 2), DoubleToString(entry, _Digits)),
             isBuy ? COL_GREEN : COL_RED);
      SetVal(7, (psl > 0 ? DoubleToString(psl, _Digits) : "-") + " / " +
                (ptp > 0 ? DoubleToString(ptp, _Digits) : "-"), COL_TEXT);
      double initRisk = LoadRisk(tk);
      double rMult = 0.0;
      if(initRisk > 0)
         rMult = (PositionGetDouble(POSITION_PRICE_CURRENT) - entry)
                 * (isBuy ? 1 : -1) / initRisk;
      SetVal(8, StringFormat("%s (%+.2fR)", Money(prof), rMult),
             prof >= 0 ? COL_GREEN : COL_RED);
     }
   else
     {
      SetVal(6, "flat", COL_DIM);
      SetVal(7, "- / -", COL_DIM);
      SetVal(8, "-", COL_DIM);
     }

   // 9 today
   double today = TodayRealizedCached();
   SetVal(9, Money(today), today >= 0 ? COL_GREEN : COL_RED);

   // 10 recovery state
   if(InpRecoveryMode == RECOVERY_OFF)
      SetVal(10, "off", COL_DIM);
   else if(InpRecoveryMode == RECOVERY_MULTIPLIER)
      SetVal(10, StringFormat("step %d/%d -> %.2f%% risk",
             MathMin(gConsecLosses, InpMartMaxSteps), InpMartMaxSteps,
             EffectiveRiskPercent()),
             gConsecLosses > 0 ? COL_AMBER : COL_TEXT);
   else
      SetVal(10, StringFormat("deficit %.2f -> %.2f%% risk", gCumLoss,
             EffectiveRiskPercent()),
             gCumLoss > 0 ? COL_AMBER : COL_TEXT);

   // 11 equity stop
   if(InpEquityStopPct <= 0.0)
      SetVal(11, "off", COL_DIM);
   else
     {
      double pk = PeakEquity();
      double halt = pk * (1.0 - InpEquityStopPct / 100.0);
      double eqNow = AccountInfoDouble(ACCOUNT_EQUITY);
      color cc = gEquityHalt ? COL_RED
                 : (eqNow < halt * 1.05 ? COL_AMBER : COL_TEXT);
      SetVal(11, StringFormat("%s @ %.2f", gEquityHalt ? "HALTED" : "halt", halt), cc);
     }

   // 12 total stats
   double pf = (gStGrossLoss > 0) ? gStGrossWin / gStGrossLoss : 0.0;
   double wr = (gStTrades > 0) ? 100.0 * gStWins / gStTrades : 0.0;
   SetVal(12, StringFormat("%d tr | win %.0f%% | PF %.2f", gStTrades, wr, pf),
          gStNetProfit >= 0 ? COL_TEXT : COL_AMBER);

   // 13 / 14 account
   SetVal(13, Money(AccountInfoDouble(ACCOUNT_BALANCE)), COL_TEXT);
   double eq = AccountInfoDouble(ACCOUNT_EQUITY);
   SetVal(14, Money(eq), eq >= AccountInfoDouble(ACCOUNT_BALANCE) ? COL_GREEN : COL_AMBER);

   ChartRedraw();
  }

//+------------------------------------------------------------------+
//| 14. EVENT HANDLERS                                               |
//+------------------------------------------------------------------+
void OnTick()
  {
   EquityStopCheck();
   SessionTickForceClose();
   datetime bt = iTime(_Symbol, _Period, 0);
   if(bt != gLastBarTime && bt > 0)
     {
      gLastBarTime = bt;
      ProcessNewBar();
      if(gUIActive)
         UpdatePanel();
     }
   else if(gUIActive && MQLInfoInteger(MQL_TESTER))
      UpdatePanel();                    // visual tester has no timer
  }

void OnTimer()
  {
   if(gUIActive)
      UpdatePanel();
  }

void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest &request,
                        const MqlTradeResult &result)
  {
   if(trans.type != TRADE_TRANSACTION_DEAL_ADD)
      return;
   ulong deal = trans.deal;
   if(deal == 0)
      return;
   if(!HistoryDealSelect(deal))
      return;
   if(HistoryDealGetInteger(deal, DEAL_MAGIC) != InpMagic)
      return;
   if(HistoryDealGetString(deal, DEAL_SYMBOL) != _Symbol)
      return;
   gStatsDirty = true;
   RebuildStats();
   long entry = HistoryDealGetInteger(deal, DEAL_ENTRY);
   if(entry == DEAL_ENTRY_OUT || entry == DEAL_ENTRY_INOUT ||
      entry == DEAL_ENTRY_OUT_BY)
      GlobalVariableDel(StringFormat("APXR_risk_%I64d",
                        HistoryDealGetInteger(deal, DEAL_POSITION_ID)));
   if(gUIActive)
      UpdatePanel();
  }

void OnChartEvent(const int id, const long &lparam, const double &dparam,
                  const string &sparam)
  {
   if(!gUIActive)
      return;

   // ---- buttons ----
   if(id == CHARTEVENT_OBJECT_CLICK)
     {
      if(sparam == PFX + "btnpause")
        {
         gPaused = !gPaused;
         SaveGV("paused", gPaused ? 1.0 : 0.0);
         if(!gPaused && gEquityHalt)
           {
            gEquityHalt = false;      // manual resume re-arms the stop
            SaveGV("peak", AccountInfoDouble(ACCOUNT_EQUITY));
            Print("[Apex] equity stop re-armed from current equity");
           }
         ObjectSetString(0, PFX + "btnpause", OBJPROP_TEXT, gPaused ? "RESUME" : "PAUSE");
         ObjectSetInteger(0, PFX + "btnpause", OBJPROP_BGCOLOR,
                          gPaused ? COL_GREEN : C'55,62,78');
         ObjectSetInteger(0, PFX + "btnpause", OBJPROP_STATE, false);
         Print("[Apex] ", gPaused ? "paused by user" : "resumed by user");
         UpdatePanel();
        }
      else if(sparam == PFX + "btnclose")
        {
         ObjectSetInteger(0, PFX + "btnclose", OBJPROP_STATE, false);
         ulong tk = FindPosition();
         if(tk > 0)
            ClosePosition(tk, "manual close");
         UpdatePanel();
        }
      else if(sparam == PFX + "btncol")
        {
         gCollapsed = !gCollapsed;
         ObjectSetInteger(0, PFX + "btncol", OBJPROP_STATE, false);
         ApplyCollapse();
         ChartRedraw();
        }
      return;
     }

   // ---- drag by the header ----
   if(id == CHARTEVENT_MOUSE_MOVE)
     {
      int mx = (int)lparam;
      int my = (int)dparam;
      int flags = (int)StringToInteger(sparam);
      bool leftDown = ((flags & 1) == 1);
      if(leftDown && !gDragging)
        {
         if(mx >= gPX && mx <= gPX + PANEL_W - 28 &&
            my >= gPY && my <= gPY + HDR_H)
           {
            gDragging = true;
            gDragDX = mx - gPX;
            gDragDY = my - gPY;
            ChartSetInteger(0, CHART_MOUSE_SCROLL, 0, 0);
           }
        }
      else if(leftDown && gDragging)
         MovePanel(MathMax(0, mx - gDragDX), MathMax(0, my - gDragDY));
      else if(!leftDown && gDragging)
        {
         gDragging = false;
         ChartSetInteger(0, CHART_MOUSE_SCROLL, 0, 1);
        }
     }
  }

//+------------------------------------------------------------------+
//| 15. TESTER CRITERION                                             |
//+------------------------------------------------------------------+
double OnTester()
  {
   double trades = TesterStatistics(STAT_TRADES);
   if(trades < 10)
      return(0.0);
   double profit = TesterStatistics(STAT_PROFIT);
   double pf     = TesterStatistics(STAT_PROFIT_FACTOR);
   double dd     = TesterStatistics(STAT_EQUITYDD_PERCENT);
   if(pf <= 0.0)
      pf = (profit > 0.0 ? 5.0 : 0.1);  // PF reads 0 when there are no losers
   // reward profit and consistency, punish drawdown
   return(profit * MathMin(pf, 5.0) / MathMax(dd, 1.0));
  }
//+------------------------------------------------------------------+
