//+------------------------------------------------------------------+
//|                                           DetectForceClose.mq5  |
//|                                         Diagnostic Script v1.5  |
//|  Deteksi SO via margin level drop + posisi hilang               |
//+------------------------------------------------------------------+
#property copyright "SyncEA Diagnostic"
#property version   "1.50"

input int    InpTimerSec         = 2;    // Interval cek (detik)
input double InpSOMarginLevel    = 20.0; // Threshold margin level % untuk SO
input double InpSOBalanceDrop    = 10.0; // Threshold balance tersisa % (fallback)

double g_balance_initial  = 0.0;
double g_balance_prev     = 0.0;
double g_equity_prev      = 0.0;
double g_margin_prev      = 0.0;
double g_margin_level_prev = 0.0;
int    g_positions_prev   = 0;

//+------------------------------------------------------------------+
int OnInit()
{
   g_balance_initial   = AccountInfoDouble(ACCOUNT_BALANCE);
   g_balance_prev      = g_balance_initial;
   g_equity_prev       = AccountInfoDouble(ACCOUNT_EQUITY);
   g_margin_prev       = AccountInfoDouble(ACCOUNT_MARGIN);
   g_margin_level_prev = AccountInfoDouble(ACCOUNT_MARGIN_LEVEL);
   g_positions_prev    = PositionsTotal();

   EventSetTimer(InpTimerSec);

   PrintFormat("[DetectForceClose] v1.5 aktif di %s.", Symbol());
   PrintFormat("[DetectForceClose] Balance awal : %.2f", g_balance_initial);
   PrintFormat("[DetectForceClose] Equity       : %.2f", g_equity_prev);
   PrintFormat("[DetectForceClose] Margin       : %.2f", g_margin_prev);
   PrintFormat("[DetectForceClose] Margin Level : %.2f%%", g_margin_level_prev);
   PrintFormat("[DetectForceClose] Posisi       : %d", g_positions_prev);
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   EventKillTimer();
   Print("[DetectForceClose] Script dilepas.");
}

//+------------------------------------------------------------------+
void OnTimer()
{
   double balance_now      = AccountInfoDouble(ACCOUNT_BALANCE);
   double equity_now       = AccountInfoDouble(ACCOUNT_EQUITY);
   double margin_now       = AccountInfoDouble(ACCOUNT_MARGIN);
   double margin_level_now = AccountInfoDouble(ACCOUNT_MARGIN_LEVEL);
   int    positions_now    = PositionsTotal();

   double balance_pct = (g_balance_initial > 0.0)
                        ? (balance_now / g_balance_initial * 100.0)
                        : 100.0;

   // --- Log margin level setiap perubahan signifikan (>5%) ---
   if(MathAbs(margin_level_now - g_margin_level_prev) > 5.0 && positions_now > 0)
   {
      PrintFormat("[DetectForceClose] 📊 Margin Level: %.2f%% → %.2f%% | Equity: %.2f | Margin: %.2f | Posisi: %d",
                  g_margin_level_prev, margin_level_now,
                  equity_now, margin_now, positions_now);
   }

   // --- Deteksi SO ---
   if(g_positions_prev > 0 && positions_now == 0)
   {
      // Skema 1: Margin level rendah sebelum posisi hilang
      bool so_by_margin  = (g_margin_level_prev > 0.0 && g_margin_level_prev <= InpSOMarginLevel);

      // Skema 2: Balance drop > threshold dari balance awal (fallback)
      bool so_by_balance = (balance_pct < InpSOBalanceDrop);

      if(so_by_margin || so_by_balance)
      {
         string trigger = so_by_margin ? 
                          StringFormat("margin level %.2f%% <= %.2f%%", g_margin_level_prev, InpSOMarginLevel) :
                          StringFormat("balance %.2f (%.1f%% tersisa)", balance_now, balance_pct);

         PrintFormat("[DetectForceClose] 🚨 SO TERDETEKSI! Trigger: %s", trigger);
         PrintFormat("[DetectForceClose]    Balance awal    : %.2f", g_balance_initial);
         PrintFormat("[DetectForceClose]    Balance sekarang: %.2f (%.1f%%)", balance_now, balance_pct);
         PrintFormat("[DetectForceClose]    Equity          : %.2f", equity_now);
         PrintFormat("[DetectForceClose]    Margin level sebelum: %.2f%%", g_margin_level_prev);
         PrintFormat("[DetectForceClose]    Posisi: %d → %d", g_positions_prev, positions_now);
         Print("[DetectForceClose] → Trigger SO event ke server!");
      }
      else
      {
         PrintFormat("[DetectForceClose] ✅ CLOSE NORMAL | posisi: %d → %d | balance: %.2f (%.1f%%) | margin level sebelum: %.2f%%",
                     g_positions_prev, positions_now,
                     balance_now, balance_pct,
                     g_margin_level_prev);
      }
   }
   else if(positions_now < g_positions_prev)
   {
      PrintFormat("[DetectForceClose] ℹ Posisi berkurang: %d → %d | balance: %.2f | margin level: %.2f%%",
                  g_positions_prev, positions_now, balance_now, margin_level_now);
   }

   // Update state
   g_balance_prev      = balance_now;
   g_equity_prev       = equity_now;
   g_margin_prev       = margin_now;
   g_margin_level_prev = margin_level_now;
   g_positions_prev    = positions_now;
}

void OnTick() {}
//+------------------------------------------------------------------+
