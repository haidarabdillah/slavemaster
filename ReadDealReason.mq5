//+------------------------------------------------------------------+
//|                                              ReadDealReason.mq5  |
//|                                         Diagnostic Script        |
//|  Tujuan: membaca DEAL_REASON dari setiap deal yang masuk         |
//|  Pasang di chart, buka tab Experts untuk lihat output            |
//+------------------------------------------------------------------+
#property copyright "SyncEA Diagnostic"
#property version   "1.01"

input int InpLookbackDeals = 50; // Jumlah deal terakhir yang dibaca saat init

//+------------------------------------------------------------------+
// Helper: terjemahkan DEAL_REASON ke string (pakai int, bukan enum
// agar kompatibel dengan semua build MT5)
//+------------------------------------------------------------------+
string DealReasonToString(ENUM_DEAL_REASON reason)
{
   int r = (int)reason;
   switch(r)
   {
      case 0:  return "CLIENT (0) — close manual via desktop";
      case 1:  return "MOBILE (1) — close via mobile app";
      case 2:  return "WEB (2) — close via web terminal";
      case 3:  return "DEALER (3) — ditutup paksa oleh dealer/broker";
      case 4:  return "SL (4) — Stop Loss";
      case 5:  return "TP (5) — Take Profit";
      case 6:  return "SO (6) — Stop Out standar MT5";
      case 7:  return "ROLLOVER (7) — rollover posisi";
      case 8:  return "EXPERT (8) — close oleh EA";
      case 9:  return "VMARGIN (9) — variation margin";
      case 10: return "SPLIT (10) — stock split";
      default: return StringFormat("UNKNOWN (%d)", r);
   }
}

string DealEntryToString(ENUM_DEAL_ENTRY entry)
{
   switch(entry)
   {
      case DEAL_ENTRY_IN:     return "IN (buka posisi)";
      case DEAL_ENTRY_OUT:    return "OUT (tutup posisi)";
      case DEAL_ENTRY_INOUT:  return "INOUT (reverse)";
      case DEAL_ENTRY_OUT_BY: return "OUT_BY (close by)";
      default:                return StringFormat("UNKNOWN (%d)", (int)entry);
   }
}

//+------------------------------------------------------------------+
// Baca N deal terakhir dari history saat EA dipasang
//+------------------------------------------------------------------+
void ReadHistoryDeals(int count)
{
   if(!HistorySelect(0, TimeCurrent()))
   {
      Print("[ReadDealReason] Gagal load history.");
      return;
   }

   int total = HistoryDealsTotal();
   int start = MathMax(0, total - count);

   PrintFormat("[ReadDealReason] === %d deal terakhir dari history ===", MathMin(count, total));
   for(int i = start; i < total; i++)
   {
      ulong ticket = HistoryDealGetTicket(i);
      if(ticket == 0) continue;

      ENUM_DEAL_ENTRY  entry  = (ENUM_DEAL_ENTRY) HistoryDealGetInteger(ticket, DEAL_ENTRY);
      ENUM_DEAL_REASON reason = (ENUM_DEAL_REASON)HistoryDealGetInteger(ticket, DEAL_REASON);
      string   symbol  = HistoryDealGetString(ticket, DEAL_SYMBOL);
      double   volume  = HistoryDealGetDouble(ticket, DEAL_VOLUME);
      double   price   = HistoryDealGetDouble(ticket, DEAL_PRICE);
      datetime time    = (datetime)HistoryDealGetInteger(ticket, DEAL_TIME);

      PrintFormat("[ReadDealReason] Deal #%I64u | %s | %s %.2f @ %.5f | Entry: %s | Reason: %s",
                  ticket,
                  TimeToString(time, TIME_DATE|TIME_SECONDS),
                  symbol, volume, price,
                  DealEntryToString(entry),
                  DealReasonToString(reason));
   }
   PrintFormat("[ReadDealReason] === selesai ===");
}

//+------------------------------------------------------------------+
// Deteksi deal baru secara real-time via OnTradeTransaction
//+------------------------------------------------------------------+
void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest     &request,
                        const MqlTradeResult      &result)
{
   if(trans.type != TRADE_TRANSACTION_DEAL_ADD) return;

   ulong deal_ticket = trans.deal;
   if(!HistoryDealSelect(deal_ticket)) return;

   ENUM_DEAL_ENTRY  entry  = (ENUM_DEAL_ENTRY) HistoryDealGetInteger(deal_ticket, DEAL_ENTRY);
   ENUM_DEAL_REASON reason = (ENUM_DEAL_REASON)HistoryDealGetInteger(deal_ticket, DEAL_REASON);
   string symbol  = HistoryDealGetString(deal_ticket, DEAL_SYMBOL);
   double volume  = HistoryDealGetDouble(deal_ticket, DEAL_VOLUME);
   double price   = HistoryDealGetDouble(deal_ticket, DEAL_PRICE);

   // Log semua deal OUT
   if(entry == DEAL_ENTRY_OUT || entry == DEAL_ENTRY_INOUT || entry == DEAL_ENTRY_OUT_BY)
   {
      PrintFormat("[ReadDealReason] *** DEAL OUT *** #%I64u | %s %.2f @ %.5f | Entry: %s | Reason: %s",
                  deal_ticket, symbol, volume, price,
                  DealEntryToString(entry),
                  DealReasonToString(reason));

      // Highlight jika bukan close normal (bukan CLIENT, SL, TP, EXPERT)
      int r = (int)reason;
      if(r != 0 && r != 4 && r != 5 && r != 8)
      {
         PrintFormat("[ReadDealReason] !!! NON-STANDARD CLOSE !!! Reason: %s",
                     DealReasonToString(reason));
      }
   }
}

//+------------------------------------------------------------------+
int OnInit()
{
   PrintFormat("[ReadDealReason] Script aktif di %s. Membaca %d deal terakhir...",
               Symbol(), InpLookbackDeals);
   ReadHistoryDeals(InpLookbackDeals);
   Print("[ReadDealReason] Monitoring aktif — setiap deal OUT akan dicatat di tab Experts.");
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   Print("[ReadDealReason] Script dilepas.");
}

void OnTick() {}
//+------------------------------------------------------------------+
