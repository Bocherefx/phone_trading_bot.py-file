//+------------------------------------------------------------------+
//|                    EMA_RSI_TradingBot.mq5                        |
//|          Universal EA for US30 (DJ30) & XAUUSD                  |
//|          Strategy: EMA 20/50 Crossover + RSI Filter              |
//+------------------------------------------------------------------+
#property copyright "Custom Trading Bot"
#property version   "1.00"
#property strict

#include <Trade\Trade.mqh>
#include <Trade\PositionInfo.mqh>

//--- Input Parameters
input group "=== STRATEGY SETTINGS ==="
input int      EMA_Fast        = 20;          // Fast EMA Period
input int      EMA_Slow        = 50;          // Slow EMA Period
input int      RSI_Period      = 14;          // RSI Period
input double   RSI_OB          = 65.0;        // RSI Overbought Level
input double   RSI_OS          = 35.0;        // RSI Oversold Level
input int      ATR_Period      = 14;          // ATR Period for SL/TP
input double   ATR_SL_Mult     = 1.5;         // ATR multiplier for Stop Loss
input double   RR_Ratio        = 2.0;         // Risk:Reward Ratio (TP = SL x RR)

input group "=== RISK MANAGEMENT ==="
input double   RiskPercent     = 1.0;         // Risk % per trade (of account balance)
input double   MaxDailyLossPct = 5.0;         // Max daily loss % before bot stops
input double   TrailingATRMult = 1.0;         // Trailing stop ATR multiplier (0 = disabled)

input group "=== TRADE SETTINGS ==="
input int      MagicNumber     = 202401;      // Magic Number
input int      MaxSlippage     = 30;          // Max slippage in points
input bool     TradeUS30       = true;        // Enable trading US30
input bool     TradeXAUUSD     = true;        // Enable trading XAUUSD
input string   US30_Symbol     = "US30";      // Your broker's US30 symbol
input string   XAUUSD_Symbol   = "XAUUSD";   // Your broker's XAUUSD symbol

input group "=== SESSION FILTER (Server Time) ==="
input bool     UseSessionFilter = true;       // Enable session filter
input int      SessionStartHour = 8;          // Session start hour
input int      SessionEndHour   = 20;         // Session end hour

//--- Global Variables
CTrade         Trade;
CPositionInfo  PositionInfo;

double         DailyStartBalance = 0;
datetime       LastDayChecked    = 0;

//+------------------------------------------------------------------+
//| Expert initialization function                                    |
//+------------------------------------------------------------------+
int OnInit()
{
   Trade.SetExpertMagicNumber(MagicNumber);
   Trade.SetDeviationInPoints(MaxSlippage);
   Trade.SetTypeFilling(ORDER_FILLING_IOC);

   DailyStartBalance = AccountInfoDouble(ACCOUNT_BALANCE);
   LastDayChecked    = iTime(_Symbol, PERIOD_D1, 0);

   Print("=== EMA/RSI Trading Bot Initialized ===");
   Print("US30 Symbol: ", US30_Symbol, " | XAUUSD Symbol: ", XAUUSD_Symbol);
   Print("Risk per trade: ", RiskPercent, "% | Max Daily Loss: ", MaxDailyLossPct, "%");

   return(INIT_SUCCEEDED);
}

//+------------------------------------------------------------------+
//| Expert tick function                                              |
//+------------------------------------------------------------------+
void OnTick()
{
   //--- Reset daily balance tracker at start of new day
   datetime currentDay = iTime(_Symbol, PERIOD_D1, 0);
   if(currentDay != LastDayChecked)
   {
      DailyStartBalance = AccountInfoDouble(ACCOUNT_BALANCE);
      LastDayChecked    = currentDay;
      Print("New day - Daily balance reset to: ", DailyStartBalance);
   }

   //--- Check max daily loss
   if(IsDailyLossBreached())
   {
      CloseAllPositions();
      return;
   }

   //--- Process each symbol
   if(TradeUS30)   ProcessSymbol(US30_Symbol);
   if(TradeXAUUSD) ProcessSymbol(XAUUSD_Symbol);
}

//+------------------------------------------------------------------+
//| Process trading logic for a given symbol                         |
//+------------------------------------------------------------------+
void ProcessSymbol(string symbol)
{
   //--- Session filter
   if(UseSessionFilter && !IsSessionActive()) return;

   //--- Only trade on new bar (M15 timeframe)
   static datetime lastBarTime[];
   if(ArraySize(lastBarTime) < 2) ArrayResize(lastBarTime, 2);

   int symIdx = (symbol == US30_Symbol) ? 0 : 1;
   datetime barTime = iTime(symbol, PERIOD_M15, 0);
   if(barTime == lastBarTime[symIdx]) return;
   lastBarTime[symIdx] = barTime;

   //--- Get indicator values (on closed bar, index 1)
   double emaFast1 = iMA(symbol, PERIOD_M15, EMA_Fast, 0, MODE_EMA, PRICE_CLOSE);
   double emaSlow1 = iMA(symbol, PERIOD_M15, EMA_Slow, 0, MODE_EMA, PRICE_CLOSE);
   double emaFast2, emaSlow2;

   // Get previous bar values for crossover detection
   double aFast[], aSlow[], aRSI[], aATR[];
   ArraySetAsSeries(aFast, true); ArraySetAsSeries(aSlow, true);
   ArraySetAsSeries(aRSI,  true); ArraySetAsSeries(aATR,  true);

   int hFast = iMA(symbol, PERIOD_M15, EMA_Fast, 0, MODE_EMA, PRICE_CLOSE);
   int hSlow = iMA(symbol, PERIOD_M15, EMA_Slow, 0, MODE_EMA, PRICE_CLOSE);
   int hRSI  = iRSI(symbol, PERIOD_M15, RSI_Period, PRICE_CLOSE);
   int hATR  = iATR(symbol, PERIOD_M15, ATR_Period);

   if(CopyBuffer(hFast, 0, 0, 3, aFast) < 3) return;
   if(CopyBuffer(hSlow, 0, 0, 3, aSlow) < 3) return;
   if(CopyBuffer(hRSI,  0, 0, 2, aRSI)  < 2) return;
   if(CopyBuffer(hATR,  0, 0, 2, aATR)  < 2) return;

   double rsi = aRSI[1];
   double atr = aATR[1];
   double ask = SymbolInfoDouble(symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(symbol, SYMBOL_BID);

   bool hasPosition = PositionExistsForSymbol(symbol);

   //--- BUY Signal: Fast EMA crosses above Slow EMA + RSI not overbought
   bool bullishCross = (aFast[2] < aSlow[2]) && (aFast[1] > aSlow[1]);
   bool bearishCross = (aFast[2] > aSlow[2]) && (aFast[1] < aSlow[1]);

   if(bullishCross && rsi < RSI_OB && !hasPosition)
   {
      double sl = ask - atr * ATR_SL_Mult;
      double tp = ask + atr * ATR_SL_Mult * RR_Ratio;
      double lots = CalculateLotSize(symbol, ask - sl);
      if(lots > 0)
      {
         Trade.Buy(lots, symbol, ask, sl, tp, "EMA_RSI_BUY");
         Print(symbol, " BUY | Lots:", lots, " SL:", sl, " TP:", tp, " RSI:", rsi);
      }
   }

   //--- SELL Signal: Fast EMA crosses below Slow EMA + RSI not oversold
   if(bearishCross && rsi > RSI_OS && !hasPosition)
   {
      double sl = bid + atr * ATR_SL_Mult;
      double tp = bid - atr * ATR_SL_Mult * RR_Ratio;
      double lots = CalculateLotSize(symbol, sl - bid);
      if(lots > 0)
      {
         Trade.Sell(lots, symbol, bid, sl, tp, "EMA_RSI_SELL");
         Print(symbol, " SELL | Lots:", lots, " SL:", sl, " TP:", tp, " RSI:", rsi);
      }
   }

   //--- Trailing Stop Management
   if(TrailingATRMult > 0 && hasPosition)
      ManageTrailingStop(symbol, atr);
}

//+------------------------------------------------------------------+
//| Calculate lot size based on risk %                               |
//+------------------------------------------------------------------+
double CalculateLotSize(string symbol, double slDistance)
{
   if(slDistance <= 0) return 0;

   double balance    = AccountInfoDouble(ACCOUNT_BALANCE);
   double riskAmount = balance * RiskPercent / 100.0;
   double tickVal    = SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_VALUE);
   double tickSize   = SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_SIZE);
   double minLot     = SymbolInfoDouble(symbol, SYMBOL_VOLUME_MIN);
   double maxLot     = SymbolInfoDouble(symbol, SYMBOL_VOLUME_MAX);
   double lotStep    = SymbolInfoDouble(symbol, SYMBOL_VOLUME_STEP);

   if(tickSize == 0 || tickVal == 0) return minLot;

   double valuePerLot = (slDistance / tickSize) * tickVal;
   if(valuePerLot <= 0) return minLot;

   double lots = riskAmount / valuePerLot;
   lots = MathFloor(lots / lotStep) * lotStep;
   lots = MathMax(minLot, MathMin(maxLot, lots));

   return lots;
}

//+------------------------------------------------------------------+
//| Trailing Stop Manager                                            |
//+------------------------------------------------------------------+
void ManageTrailingStop(string symbol, double atr)
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(!PositionInfo.SelectByIndex(i)) continue;
      if(PositionInfo.Symbol() != symbol)  continue;
      if(PositionInfo.Magic()  != MagicNumber) continue;

      double trailDist = atr * TrailingATRMult;
      double openPrice = PositionInfo.PriceOpen();
      double currentSL = PositionInfo.StopLoss();
      double currentTP = PositionInfo.TakeProfit();
      long   posType   = PositionInfo.PositionType();

      if(posType == POSITION_TYPE_BUY)
      {
         double bid    = SymbolInfoDouble(symbol, SYMBOL_BID);
         double newSL  = bid - trailDist;
         if(newSL > currentSL && newSL > openPrice)
            Trade.PositionModify(PositionInfo.Ticket(), newSL, currentTP);
      }
      else if(posType == POSITION_TYPE_SELL)
      {
         double ask   = SymbolInfoDouble(symbol, SYMBOL_ASK);
         double newSL = ask + trailDist;
         if(newSL < currentSL && newSL < openPrice)
            Trade.PositionModify(PositionInfo.Ticket(), newSL, currentTP);
      }
   }
}

//+------------------------------------------------------------------+
//| Check if max daily loss has been breached                        |
//+------------------------------------------------------------------+
bool IsDailyLossBreached()
{
   double currentBalance = AccountInfoDouble(ACCOUNT_BALANCE);
   double equity         = AccountInfoDouble(ACCOUNT_EQUITY);
   double loss           = DailyStartBalance - MathMin(currentBalance, equity);
   double maxLoss        = DailyStartBalance * MaxDailyLossPct / 100.0;

   if(loss >= maxLoss)
   {
      static bool warned = false;
      if(!warned)
      {
         Print("⚠️ MAX DAILY LOSS REACHED! Bot suspended for today. Loss: $", loss,
               " | Limit: $", maxLoss);
         warned = true;
      }
      return true;
   }
   return false;
}

//+------------------------------------------------------------------+
//| Close all open positions managed by this EA                      |
//+------------------------------------------------------------------+
void CloseAllPositions()
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(!PositionInfo.SelectByIndex(i)) continue;
      if(PositionInfo.Magic() != MagicNumber) continue;
      Trade.PositionClose(PositionInfo.Ticket());
   }
}

//+------------------------------------------------------------------+
//| Check if a position exists for the given symbol                  |
//+------------------------------------------------------------------+
bool PositionExistsForSymbol(string symbol)
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(!PositionInfo.SelectByIndex(i)) continue;
      if(PositionInfo.Symbol() == symbol && PositionInfo.Magic() == MagicNumber)
         return true;
   }
   return false;
}

//+------------------------------------------------------------------+
//| Session filter check                                             |
//+------------------------------------------------------------------+
bool IsSessionActive()
{
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   return (dt.hour >= SessionStartHour && dt.hour < SessionEndHour);
}

//+------------------------------------------------------------------+
//| Expert deinitialization function                                  |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   Print("=== EMA/RSI Trading Bot Stopped === Reason: ", reason);
}
//+------------------------------------------------------------------+
