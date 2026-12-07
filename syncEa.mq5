//+------------------------------------------------------------------+
//|                                                      SyncEA.mq5 |
//|                                             Build With Haidar    |
//+------------------------------------------------------------------+
#property copyright "Build With Haidar"
#property version   "2.00"

#include <Trade\Trade.mqh>

// ---------------------------------------------------------------------------
// Enums & Inputs
// ---------------------------------------------------------------------------

enum ENUM_ROLE {
   ROLE_MASTER, // Master (Sender)
   ROLE_SLAVE   // Slave (Receiver)
};

enum ENUM_MASTER_POSITION {
   POS_BUY,  // BUY
   POS_SELL  // SELL
};

enum ENUM_PANEL_CORNER {
   CORNER_TL, // Top Left
   CORNER_TR, // Top Right
   CORNER_BL, // Bottom Left
   CORNER_BR  // Bottom Right
};

input group "=== Identity ==="
input ENUM_ROLE             InpRole             = ROLE_MASTER;             // Peran EA Ini
input ENUM_MASTER_POSITION  InpMasterPosition   = POS_BUY;                 // Posisi Master (hanya untuk Master)
input string                InpMasterID         = "111111";                // ID Akun Master
input string                InpSlaveID          = "222222";                // ID Akun Slave
input string                InpBaseUrl          = "http://localhost:8000"; // URL API Bridge
input int                   InpTimerSec         = 2;                       // Interval ping (detik)

input group "=== Symbol & Lot ==="
input string                InpMasterSymbol     = "XAUUSD";                // Symbol di akun Master
input string                InpSlaveSymbol      = "XAUUSDm";               // Symbol di akun Slave
input double                InpLotMultiplier    = 1.0;                     // Lot Multiplier (Slave x Master)

input group "=== Split Lot ==="
input bool                  InpSplitEnable      = false;                   // Split Lot (aktif/tidak)
input double                InpSplitLot         = 0.01;                    // Ukuran lot per split

input group "=== Delay Eksekusi ==="
input int                   InpDelayPips        = 0;                       // Delay eksekusi (pips), 0 = langsung

input group "=== Close by Equity ==="
input double                InpTargetEquity     = 0.0;                     // Target Equity (0 = nonaktif)

input group "=== Panel Monitor ==="
input ENUM_PANEL_CORNER     InpPanelCorner      = CORNER_TL;               // Posisi Panel

input group "=== Close Trigger ==="
input bool InpCloseAnyTrigger = false; // Trigger lawan close saat posisi di symbol ini ditutup (apapun alasannya)

// ---------------------------------------------------------------------------
// Konstanta Panel
// ---------------------------------------------------------------------------

#define P "SyncEA_"   // prefix semua objek panel
#define PNL_W        260
#define PNL_PAD      10
#define PNL_LINE_H   18
#define PNL_FONT     "Arial Bold"
#define PNL_FONT_SM  9
#define PNL_FONT_MD  10
#define PNL_FONT_LG  13
#define PNL_FONT_XL  18

// Warna
#define CLR_BG       C'15,15,20'
#define CLR_BORDER   C'40,40,50'
#define CLR_HEADER   C'20,20,28'
#define CLR_GREEN    C'0,220,100'
#define CLR_BLUE     C'30,150,255'
#define CLR_RED      C'220,60,60'
#define CLR_YELLOW   C'255,210,0'
#define CLR_WHITE    C'220,220,230'
#define CLR_GRAY     C'100,105,120'
#define CLR_CARD_M   C'18,30,18'
#define CLR_CARD_S   C'15,22,35'
#define CLR_BAR_BG   C'35,35,45'
#define CLR_WINNING  C'255,210,0'

// ---------------------------------------------------------------------------
// Global State
// ---------------------------------------------------------------------------

CTrade trade;
string g_slave_position    = "";
bool   g_closing_by_event  = false;
bool   g_so_sent           = false;   // flag: SO event sudah dikirim untuk session ini
bool   g_equity_target_hit = false;
bool   g_pair_finished     = false;   // pair selesai — EA berhenti semua aktivitas
string g_finish_reason     = "";      // "so" atau "equity"
bool   g_waiting_lot_zero  = false;   // menunggu lot = 0 setelah menerima SO event dari lawan

// Deduplication: deal ticket yang sudah dilaporkan ke server (cegah duplicate report)
ulong  g_reported_deals[];
int    g_reported_deals_count = 0;

bool IsDealReported(ulong deal_ticket)
{
   for(int i = 0; i < g_reported_deals_count; i++)
      if(g_reported_deals[i] == deal_ticket) return true;
   return false;
}
void MarkDealReported(ulong deal_ticket)
{
   // Simpan maksimal 500 deal terakhir, geser jika penuh
   if(g_reported_deals_count >= 500)
   {
      for(int i = 0; i < 499; i++) g_reported_deals[i] = g_reported_deals[i+1];
      g_reported_deals[499] = deal_ticket;
   }
   else
   {
      ArrayResize(g_reported_deals, g_reported_deals_count + 1);
      g_reported_deals[g_reported_deals_count] = deal_ticket;
      g_reported_deals_count++;
   }
}

// Cache data panel — diisi saat ping, dibaca saat draw
string g_my_role_str       = "";
string g_my_id             = "";
string g_my_symbol         = "";
string g_my_pos            = "";
double g_my_lot            = 0.0;
double g_my_equity         = 0.0;
string g_partner_id        = "";
string g_partner_symbol    = "";
string g_partner_pos       = "";
double g_partner_lot       = 0.0;
double g_partner_equity    = 0.0;
bool   g_partner_online    = false;
bool   g_connected         = false;
double g_lot_diff          = 0.0;
bool   g_error_state       = false;
string g_error_msg         = "";

// ---------------------------------------------------------------------------
// Panel Helper — buat/update label
// ---------------------------------------------------------------------------

void PSetRect(string name, int x, int y, int w, int h,
              color bg, color border_clr, int corner)
{
   if(ObjectFind(0, name) < 0)
      ObjectCreate(0, name, OBJ_RECTANGLE_LABEL, 0, 0, 0);
   ObjectSetInteger(0, name, OBJPROP_CORNER,      corner);
   ObjectSetInteger(0, name, OBJPROP_XDISTANCE,   x);
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE,   y);
   ObjectSetInteger(0, name, OBJPROP_XSIZE,        w);
   ObjectSetInteger(0, name, OBJPROP_YSIZE,        h);
   ObjectSetInteger(0, name, OBJPROP_BGCOLOR,      bg);
   ObjectSetInteger(0, name, OBJPROP_COLOR,        border_clr);
   ObjectSetInteger(0, name, OBJPROP_BORDER_TYPE,  BORDER_FLAT);
   ObjectSetInteger(0, name, OBJPROP_WIDTH,        1);
   ObjectSetInteger(0, name, OBJPROP_BACK,         false);  // solid, di depan chart
   ObjectSetInteger(0, name, OBJPROP_SELECTABLE,   false);
   ObjectSetInteger(0, name, OBJPROP_ZORDER,       0);
}

void PSetLabel(string name, int x, int y, string text,
               color clr, int font_size, int corner, bool bold = true)
{
   if(ObjectFind(0, name) < 0)
      ObjectCreate(0, name, OBJ_LABEL, 0, 0, 0);
   ObjectSetInteger(0, name, OBJPROP_CORNER,     corner);
   ObjectSetInteger(0, name, OBJPROP_XDISTANCE,  x);
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE,  y);
   ObjectSetString (0, name, OBJPROP_TEXT,       text);
   ObjectSetInteger(0, name, OBJPROP_COLOR,      clr);
   ObjectSetInteger(0, name, OBJPROP_FONTSIZE,   font_size);
   ObjectSetString (0, name, OBJPROP_FONT,       bold ? "Arial Bold" : "Arial");
   ObjectSetInteger(0, name, OBJPROP_BACK,       false);
   ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, name, OBJPROP_ZORDER,     1);
}

// Hitung anchor X/Y berdasarkan corner dan offset dari tepi
int PanelX(int offset_x)
{
   if(InpPanelCorner == CORNER_TL || InpPanelCorner == CORNER_BL)
      return offset_x;
   return offset_x; // untuk TR/BR MT5 menghitung dari kanan otomatis via OBJPROP_CORNER
}

int GetMtCorner()
{
   switch(InpPanelCorner)
   {
      case CORNER_TL: return CORNER_LEFT_UPPER;
      case CORNER_TR: return CORNER_RIGHT_UPPER;
      case CORNER_BL: return CORNER_LEFT_LOWER;
      case CORNER_BR: return CORNER_RIGHT_LOWER;
   }
   return CORNER_LEFT_UPPER;
}
// ---------------------------------------------------------------------------
// Draw Panel
// ---------------------------------------------------------------------------

void DrawPanel()
{
   int corner = GetMtCorner();
   int x      = PNL_PAD;
   // Top corners: offset 35px agar tidak menutupi toolbar
   // Bottom corners: offset 20px agar tidak menutupi status bar MT5
   int y      = (InpPanelCorner == CORNER_BL || InpPanelCorner == CORNER_BR) ? 20 : 35;

   // Dimensi
   int header_h  = 24;
   int card_h    = 86;
   int winning_h = 70;
   int gap       = 3;
   int total_h   = header_h + gap + card_h + gap + card_h + gap + winning_h + PNL_PAD + 4;

   // === BACKGROUND — solid, di depan chart ===
   PSetRect(P+"BG",      x,   y,   PNL_W,   total_h,  CLR_BG,     CLR_BORDER, corner);

   // === HEADER ===
   PSetRect(P+"HDR",     x+1, y+1, PNL_W-2, header_h, CLR_HEADER, CLR_BORDER, corner);
   color dot_c = g_error_state ? CLR_RED : CLR_GREEN;
   PSetLabel(P+"HDR_DOT",  x+9,          y+6,  "●",              dot_c,     10, corner);
   PSetLabel(P+"HDR_TXT",  x+22,         y+6,  "EA Monitor v2.0",CLR_WHITE,  9, corner);
   string sts = g_error_state ? "Error" : "Running";
   color  stc = g_error_state ? CLR_RED : CLR_GREEN;
   PSetLabel(P+"HDR_STS",  x+148,        y+6,  sts,              stc,        9, corner);
   PSetLabel(P+"HDR_TIME", x+PNL_W-50,   y+6,  TimeToString(TimeCurrent(),TIME_SECONDS), CLR_GRAY, 8, corner, false);

   y += header_h + gap;

   // === CARD MY ROLE ===
   color my_accent = (InpRole == ROLE_MASTER) ? CLR_GREEN : CLR_BLUE;
   color my_bg     = (InpRole == ROLE_MASTER) ? CLR_CARD_M : CLR_CARD_S;

   PSetRect(P+"C1_BG",  x+1,  y,   PNL_W-2, card_h, my_bg,     CLR_BORDER, corner);
   PSetRect(P+"C1_ACC", x+1,  y,   3,        card_h, my_accent, my_accent,  corner);

   string c1_title = (InpRole == ROLE_MASTER) ? "MASTER ("+g_my_pos+")" : "SLAVE ("+g_my_pos+")";
   PSetLabel(P+"C1_TTL",        x+10, y+5,  c1_title,  my_accent, 11, corner);
   PSetRect (P+"C1_BADGE_BG",   x+PNL_W-58, y+4, 50, 16, CLR_GREEN, CLR_GREEN, corner);
   PSetLabel(P+"C1_BADGE",      x+PNL_W-53, y+6, "✓ Active", CLR_BG, 8, corner);

   int ry = y + 24;
   int kx = x+10, vx = x+76;
   PSetLabel(P+"C1_K1", kx, ry,         "ID",     CLR_GRAY,  8, corner, false);
   PSetLabel(P+"C1_V1", vx, ry,         g_my_id,  CLR_WHITE, 8, corner, false);  ry += 15;
   PSetLabel(P+"C1_K2", kx, ry,         "Symbol", CLR_GRAY,  8, corner, false);
   PSetLabel(P+"C1_V2", vx, ry,         g_my_symbol, CLR_WHITE, 8, corner, false); ry += 15;
   PSetLabel(P+"C1_K3", kx, ry,         "Lot "+g_my_pos, CLR_GRAY, 8, corner, false);
   PSetLabel(P+"C1_V3", vx, ry,         DoubleToString(g_my_lot,2), CLR_WHITE, 8, corner, false); ry += 15;
   PSetLabel(P+"C1_K4", kx, ry,         "Equity", CLR_GRAY,  8, corner, false);
   PSetLabel(P+"C1_V4", vx, ry,         DoubleToString(g_my_equity,2), CLR_GREEN, 8, corner, false);

   y += card_h + gap;

   // === CARD PARTNER ===
   color pt_accent = (InpRole == ROLE_MASTER) ? CLR_BLUE  : CLR_GREEN;
   color pt_bg     = (InpRole == ROLE_MASTER) ? CLR_CARD_S : CLR_CARD_M;

   PSetRect(P+"C2_BG",  x+1,  y,   PNL_W-2, card_h, pt_bg,     CLR_BORDER, corner);
   PSetRect(P+"C2_ACC", x+1,  y,   3,        card_h, pt_accent, pt_accent,  corner);

   string pt_role  = (InpRole == ROLE_MASTER) ? "SLAVE" : "MASTER";
   string c2_title = pt_role + " (" + g_partner_pos + ")";
   PSetLabel(P+"C2_TTL",      x+10, y+5,  c2_title,  pt_accent, 11, corner);
   color  badge2_bg  = g_partner_online ? CLR_GREEN : CLR_RED;
   string badge2_txt = g_partner_online ? "✓ Active" : "✗ Offline";
   PSetRect (P+"C2_BADGE_BG", x+PNL_W-58, y+4, 50, 16, badge2_bg, badge2_bg, corner);
   PSetLabel(P+"C2_BADGE",    x+PNL_W-53, y+6, badge2_txt, CLR_BG, 8, corner);

   ry = y + 24;
   string pt_sym = (g_partner_symbol != "") ? g_partner_symbol : "-";
   PSetLabel(P+"C2_K1", kx, ry,         "ID",     CLR_GRAY,  8, corner, false);
   PSetLabel(P+"C2_V1", vx, ry,         g_partner_id,  CLR_WHITE, 8, corner, false);  ry += 15;
   PSetLabel(P+"C2_K2", kx, ry,         "Symbol", CLR_GRAY,  8, corner, false);
   PSetLabel(P+"C2_V2", vx, ry,         pt_sym,   CLR_WHITE, 8, corner, false); ry += 15;
   PSetLabel(P+"C2_K3", kx, ry,         "Lot "+g_partner_pos, CLR_GRAY, 8, corner, false);
   PSetLabel(P+"C2_V3", vx, ry,         DoubleToString(g_partner_lot,2), CLR_WHITE, 8, corner, false); ry += 15;
   PSetLabel(P+"C2_K4", kx, ry,         "Equity", CLR_GRAY,  8, corner, false);
   PSetLabel(P+"C2_V4", vx, ry,         DoubleToString(g_partner_equity,2), pt_accent, 8, corner, false);

   y += card_h + gap;

   // === WHO'S WINNING ===
   PSetRect(P+"WW_BG",  x+1, y, PNL_W-2, winning_h, CLR_HEADER, CLR_BORDER, corner);

   PSetLabel(P+"WW_ICO", x+9,  y+5,  "🏆", CLR_YELLOW, 9, corner);
   PSetLabel(P+"WW_TTL", x+26, y+6,  "Who's Winning", CLR_WHITE, 9, corner);

   double total_eq = g_my_equity + g_partner_equity;
   double my_pct   = (total_eq > 0) ? g_my_equity      / total_eq * 100.0 : 0.0;
   double pt_pct   = (total_eq > 0) ? g_partner_equity / total_eq * 100.0 : 0.0;

   string my_lbl = (InpRole == ROLE_MASTER) ? "MASTER" : "SLAVE";
   string pt_lbl = (InpRole == ROLE_MASTER) ? "SLAVE"  : "MASTER";

   // Label kiri (my) — persen besar
   color my_pct_c = (g_my_equity >= g_partner_equity) ? CLR_GREEN : CLR_WHITE;
   color pt_pct_c = (g_partner_equity > g_my_equity)  ? CLR_BLUE  : CLR_WHITE;

   PSetLabel(P+"WW_ML", x+9,          y+22, my_lbl,                      CLR_GRAY,  7, corner, false);
   PSetLabel(P+"WW_MP", x+9,          y+30, DoubleToString(my_pct,1)+"%", my_pct_c, 15, corner);
   PSetLabel(P+"WW_SL", x+PNL_W-62,  y+22, pt_lbl,                      CLR_GRAY,  7, corner, false);
   PSetLabel(P+"WW_SP", x+PNL_W-62,  y+30, DoubleToString(pt_pct,1)+"%", pt_pct_c, 15, corner);

   // Progress bar
   int bx = x+9, by = y+winning_h-14, bw = PNL_W-18, bh = 7;
   PSetRect(P+"BAR_BG", bx,    by, bw,         bh, CLR_BAR_BG, CLR_BAR_BG, corner);
   int mw = (int)MathRound(bw * my_pct / 100.0);
   mw = (int)MathMax(2, MathMin(bw-2, mw));
   PSetRect(P+"BAR_MY", bx,    by, mw,         bh, CLR_GREEN,  CLR_GREEN,  corner);
   PSetRect(P+"BAR_PT", bx+mw, by, bw-mw,      bh, CLR_BLUE,   CLR_BLUE,   corner);

   ChartRedraw();
}

// ---------------------------------------------------------------------------
// Update cache data lalu draw — dipanggil dari DoPingMaster / DoPingSlave
// ---------------------------------------------------------------------------

void UpdatePanelMaster(const string pos_str, const string slave_pos,
                       const double my_lot, const double my_equity,
                       const string slave_symbol, const bool slave_online,
                       const double slave_lot, const double slave_equity,
                       const double lot_diff)
{
   g_my_role_str      = "MASTER";
   g_my_id            = InpMasterID;
   g_my_symbol        = InpMasterSymbol;
   g_my_pos           = pos_str;
   g_my_lot           = my_lot;
   g_my_equity        = my_equity;
   g_partner_id       = InpSlaveID;
   g_partner_symbol   = slave_symbol;
   g_partner_pos      = slave_pos;
   g_partner_lot      = slave_lot;
   g_partner_equity   = slave_equity;
   g_partner_online   = slave_online;
   g_connected        = slave_online;
   g_lot_diff         = lot_diff;
   g_error_state      = false;
   DrawPanel();
}

void UpdatePanelSlave(const string slave_pos, const string master_pos,
                      const double my_lot, const double my_equity,
                      const bool connected, const string master_symbol,
                      const bool master_online, const double master_lot,
                      const double master_equity, const double lot_diff)
{
   g_my_role_str      = "SLAVE";
   g_my_id            = InpSlaveID;
   g_my_symbol        = InpSlaveSymbol;
   g_my_pos           = slave_pos;
   g_my_lot           = my_lot;
   g_my_equity        = my_equity;
   g_partner_id       = InpMasterID;
   g_partner_symbol   = master_symbol;
   g_partner_pos      = master_pos;
   g_partner_lot      = master_lot;
   g_partner_equity   = master_equity;
   g_partner_online   = master_online;
   g_connected        = connected;
   g_lot_diff         = lot_diff;
   g_error_state      = false;
   DrawPanel();
}

void UpdatePanelError(const string msg)
{
   g_error_state = true;
   g_error_msg   = msg;
   DrawPanel();
}

// ---------------------------------------------------------------------------
// Init / Deinit
// ---------------------------------------------------------------------------

int OnInit()
{
   string my_symbol = (InpRole == ROLE_MASTER) ? InpMasterSymbol : InpSlaveSymbol;
   if(SymbolInfoDouble(my_symbol, SYMBOL_BID) == 0.0)
   {
      Alert(StringFormat("[SyncEA] ERROR: Symbol '%s' tidak ditemukan di broker.", my_symbol));
      return INIT_FAILED;
   }

   if(InpTargetEquity > 0.0)
   {
      double current_equity = AccountInfoDouble(ACCOUNT_EQUITY);
      if(InpTargetEquity <= current_equity)
      {
         Alert(StringFormat("[SyncEA] ERROR: Target Equity (%.2f) <= Equity saat ini (%.2f).",
               InpTargetEquity, current_equity));
         return INIT_FAILED;
      }
   }

   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) || !MQLInfoInteger(MQL_TRADE_ALLOWED))
   {
      Alert("[SyncEA] AUTO TRADING OFF! Aktifkan tombol AutoTrading (merah) lalu pasang ulang EA.");
      return INIT_FAILED;
   }
   trade.SetExpertMagicNumber(12345);
   trade.SetAsyncMode(true);
   trade.SetDeviationInPoints(500);
   trade.SetTypeFilling(ORDER_FILLING_IOC);
   ObjectsDeleteAll(0, P);

   // Init cache agar panel langsung muncul
   g_my_id          = (InpRole == ROLE_MASTER) ? InpMasterID : InpSlaveID;
   g_my_symbol      = (InpRole == ROLE_MASTER) ? InpMasterSymbol : InpSlaveSymbol;
   g_my_pos         = (InpRole == ROLE_MASTER) ? ((InpMasterPosition == POS_BUY) ? "BUY" : "SELL") : "...";
   g_partner_id     = (InpRole == ROLE_MASTER) ? InpSlaveID : InpMasterID;
   g_partner_symbol = (InpRole == ROLE_MASTER) ? InpSlaveSymbol : InpMasterSymbol;
   g_partner_pos    = "...";
   DrawPanel();

   EventSetTimer(InpTimerSec);   PrintFormat("[SyncEA] v2.0 | %s | Master: %s | Slave: %s | MasterSym: %s | SlaveSym: %s",
               EnumToString(InpRole), InpMasterID, InpSlaveID, InpMasterSymbol, InpSlaveSymbol);
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   EventKillTimer();
   Comment("");
   ObjectsDeleteAll(0, P);
}

// ---------------------------------------------------------------------------
// Timer
// ---------------------------------------------------------------------------

void OnTimer()
{
   // Pair sudah selesai — tidak ada aktivitas apapun
   if(g_pair_finished) return;

   // Mode menunggu lot = 0 setelah menerima SO event dari lawan:
   // hanya ping monitoring, tanpa logika order normal
   if(g_waiting_lot_zero)
   {
      if(InpRole == ROLE_MASTER) DoPingMaster();
      else                        DoPingSlave();

      if(GetTotalLot() == 0.0)
      {
         PrintFormat("[SyncEA] Lot sudah 0.0 — kirim pair-finished (so).");
         DoReportPairFinished("so");
         g_pair_finished    = true;
         g_finish_reason    = "so";
         g_waiting_lot_zero = false;
         g_so_sent          = false;
         DrawPanelFinished("so");
      }
      return;
   }

   if(InpRole == ROLE_MASTER)
   {
      DoPingMaster();
      DoCheckCloseEvents();
   }
   else
   {
      DoPingSlave();
      DoSlaveCheckPending();
      DoCheckCloseEvents();
   }

   if(!g_equity_target_hit && InpTargetEquity > 0.0)
      CheckTargetEquity();
}

// ---------------------------------------------------------------------------
// OnTradeTransaction
// ---------------------------------------------------------------------------

void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest     &request,
                        const MqlTradeResult      &result)
{
   // Blok 1: Master report order baru ke server (hanya ENTRY_IN, hanya sesuai konfigurasi)
   // Deduplication di sini TIDAK boleh pakai return — agar Blok 2 (SO detection) tetap jalan
   if(InpRole == ROLE_MASTER && trans.type == TRADE_TRANSACTION_DEAL_ADD)
   {
      if(trans.deal_type == DEAL_TYPE_BUY || trans.deal_type == DEAL_TYPE_SELL)
      {
         ulong deal_ticket = trans.deal;
         if(!IsDealReported(deal_ticket) && HistoryDealSelect(deal_ticket))
         {
            ENUM_DEAL_ENTRY deal_entry = (ENUM_DEAL_ENTRY)HistoryDealGetInteger(deal_ticket, DEAL_ENTRY);
            if(deal_entry == DEAL_ENTRY_IN)
            {
               string symbol    = trans.symbol;
               double lot       = trans.volume;
               double price     = trans.price;
               string direction = (trans.deal_type == DEAL_TYPE_BUY) ? "BUY" : "SELL";
               ulong  ticket    = trans.position;

               string config_dir = (InpMasterPosition == POS_BUY) ? "BUY" : "SELL";
               if(direction != config_dir)
                  PrintFormat("[SyncEA] Order %s diabaikan — tidak sesuai konfigurasi Master (%s).", direction, config_dir);
               else
               {
                  MarkDealReported(deal_ticket);
                  PrintFormat("[SyncEA] Order baru: %s %s %.2f lot @ %.5f | ticket: %I64u", direction, symbol, lot, price, ticket);
                  DoMasterReportOrder(symbol, direction, lot, price, (int)ticket);
               }
            }
         }
      }
   }

   // Blok 2: SO detection — berlaku untuk master DAN slave
   // !g_closing_by_event: cegah ping-pong (pihak yang close karena event tidak kirim balik)
   if(!g_closing_by_event && trans.type == TRADE_TRANSACTION_DEAL_ADD)
   {
      ulong deal_ticket = trans.deal;
      if(HistoryDealSelect(deal_ticket))
      {
         ENUM_DEAL_ENTRY  deal_entry  = (ENUM_DEAL_ENTRY) HistoryDealGetInteger(deal_ticket, DEAL_ENTRY);
         ENUM_DEAL_REASON deal_reason = (ENUM_DEAL_REASON)HistoryDealGetInteger(deal_ticket, DEAL_REASON);
         string deal_symbol = HistoryDealGetString(deal_ticket, DEAL_SYMBOL);
         string my_symbol   = (InpRole == ROLE_MASTER) ? InpMasterSymbol : InpSlaveSymbol;

         if(deal_entry == DEAL_ENTRY_OUT)
         {
            string my_id   = (InpRole == ROLE_MASTER) ? InpMasterID : InpSlaveID;
            string pair_id = (InpRole == ROLE_MASTER) ? InpSlaveID  : InpMasterID;

            bool is_so      = (deal_reason == DEAL_REASON_SO);
            bool is_trigger = (InpCloseAnyTrigger && StringUpper(deal_symbol) == StringUpper(my_symbol));

            if((is_so || is_trigger) && !g_so_sent)
            {
               string reason_str = is_so ? "SO standar" : "CloseAnyTrigger";
               PrintFormat("[SyncEA] STOP OUT #%I64u @ %.5f | %s | Kirim event ke lawan (%s)",
                           trans.position, trans.price, reason_str, pair_id);
               DoReportSO(my_id, pair_id, trans.symbol, trans.price);
               g_so_sent          = true;
               g_waiting_lot_zero = true;
            }
         }
      }
   }
}

// ---------------------------------------------------------------------------
// Helper: Lot
// ---------------------------------------------------------------------------

double GetTotalLotForSymbolAndDirection(const string symbol, ENUM_ORDER_TYPE direction)
{
   double total = 0.0;
   for(int i = 0; i < PositionsTotal(); i++)
   {
      if(PositionGetTicket(i) > 0)
         if(PositionGetString(POSITION_SYMBOL) == symbol &&
            (ENUM_ORDER_TYPE)PositionGetInteger(POSITION_TYPE) == direction)
            total += PositionGetDouble(POSITION_VOLUME);
   }
   return NormalizeDouble(total, 2);
}

double GetTotalLot()
{
   if(InpRole == ROLE_MASTER)
   {
      ENUM_ORDER_TYPE dir = (InpMasterPosition == POS_BUY) ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;
      return GetTotalLotForSymbolAndDirection(InpMasterSymbol, dir);
   }
   else
   {
      if(g_slave_position == "") return 0.0;
      ENUM_ORDER_TYPE dir = (g_slave_position == "SELL") ? ORDER_TYPE_SELL : ORDER_TYPE_BUY;
      return GetTotalLotForSymbolAndDirection(InpSlaveSymbol, dir);
   }
}

// ---------------------------------------------------------------------------
// Helper: Close all
// ---------------------------------------------------------------------------

void CloseAllPositionsAndOrders(const string reason, const bool report_finish = true)
{
   PrintFormat("[SyncEA] CloseAll: %s", reason);
   int total = PositionsTotal(), closed = 0;
   for(int i = total - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket > 0 && trade.PositionClose(ticket)) closed++;
   }
   PrintFormat("[SyncEA] Close posisi: %d/%d.", closed, total);

   int total_orders = OrdersTotal(), deleted = 0;
   ulong ot[]; ArrayResize(ot, total_orders);
   for(int i = 0; i < total_orders; i++) ot[i] = OrderGetTicket(i);
   for(int i = 0; i < ArraySize(ot); i++)
   {
      if(ot[i] <= 0) continue;
      MqlTradeRequest req; MqlTradeResult res;
      ZeroMemory(req); ZeroMemory(res);
      req.action = TRADE_ACTION_REMOVE;
      req.order  = ot[i];
      if(OrderSend(req, res) && res.retcode == TRADE_RETCODE_DONE) deleted++;
   }
   if(total_orders > 0) PrintFormat("[SyncEA] Hapus pending: %d/%d.", deleted, total_orders);

   // Ping final: server menerima lot & equity terbaru (lot=0 setelah close)
   // sebelum session ditutup
   if(InpRole == ROLE_MASTER) DoPingMaster();
   else                        DoPingSlave();

   // Tentukan finish_reason
   string finish_reason = (StringFind(reason, "equity") >= 0) ? "equity" : "so";

   if(report_finish)
   {
      // Kirim sinyal pair selesai ke server (sekali, ringan)
      DoReportPairFinished(finish_reason);

      // Set flag — EA berhenti semua aktivitas
      g_pair_finished  = true;
      g_finish_reason  = finish_reason;
   }

   // Update panel
   DrawPanelFinished(finish_reason);
}

// ---------------------------------------------------------------------------
// Close by Equity
// ---------------------------------------------------------------------------

void CheckTargetEquity()
{
   double eq = AccountInfoDouble(ACCOUNT_EQUITY);
   if(eq >= InpTargetEquity)
   {
      string msg = StringFormat("[SyncEA] TARGET EQUITY! %.2f / %.2f", eq, InpTargetEquity);
      Print(msg); Alert(msg);
      g_equity_target_hit = true;
      CloseAllPositionsAndOrders("Equity target reached");
   }
}

// ---------------------------------------------------------------------------
// Web Request
// ---------------------------------------------------------------------------

int DoPost(const string url, const string json_body, string &out)
{
   string hdrs = "Content-Type: application/json\r\n", rhdrs;
   uchar  post[], result[];
   StringToCharArray(json_body, post, 0, StringLen(json_body));
   ResetLastError();
   int code = WebRequest("POST", url, hdrs, InpTimerSec*1000, post, result, rhdrs);
   if(code > 0) out = CharArrayToString(result);
   return code;
}

int DoGet(const string url, string &out)
{
   string hdrs = "", rhdrs; uchar post[], result[];
   ResetLastError();
   int code = WebRequest("GET", url, hdrs, InpTimerSec*1000, post, result, rhdrs);
   if(code > 0) out = CharArrayToString(result);
   return code;
}

// ---------------------------------------------------------------------------
// JSON parser
// ---------------------------------------------------------------------------

string JsonGetString(const string j, const string key)
{
   string s = "\""+key+"\":\""; int i = StringFind(j,s); if(i<0) return "";
   i += StringLen(s); int e = StringFind(j,"\"",i); if(e<0) return "";
   return StringSubstr(j,i,e-i);
}

double JsonGetNumber(const string j, const string key)
{
   string s = "\""+key+"\":"; int i = StringFind(j,s); if(i<0) return 0.0;
   i += StringLen(s); int e = i;
   while(e<StringLen(j)){ ushort c=StringGetCharacter(j,e); if(c==','||c=='}'||c==' '||c=='\n'||c=='\r') break; e++; }
   return StringToDouble(StringSubstr(j,i,e-i));
}

bool JsonGetBool(const string j, const string key)
{ return StringFind(j, "\""+key+"\":true") >= 0; }

string JsonGetObject(const string j, const string key)
{
   string s = "\""+key+"\":{"; int i = StringFind(j,s); if(i<0) return "";
   i += StringLen(s)-1; int d=0, p=i;
   while(p<StringLen(j)){ ushort c=StringGetCharacter(j,p); if(c=='{') d++; else if(c=='}'){ d--; if(d==0) return StringSubstr(j,i,p-i+1); } p++; }
   return "";
}

string StringUpper(string s){ StringToUpper(s); return s; }

// ---------------------------------------------------------------------------
// Ping Master
// ---------------------------------------------------------------------------

void DoPingMaster()
{
   string pos_str   = (InpMasterPosition == POS_BUY) ? "BUY" : "SELL";
   string slave_pos = (InpMasterPosition == POS_BUY) ? "SELL" : "BUY";
   double total_lot = GetTotalLot();
   double equity    = AccountInfoDouble(ACCOUNT_EQUITY);

   string acct_name  = AccountInfoString(ACCOUNT_NAME);
   string broker     = AccountInfoString(ACCOUNT_COMPANY);
   string broker_srv = AccountInfoString(ACCOUNT_SERVER);
   string payload = StringFormat(
      "{\"master_id\":\"%s\",\"slave_id\":\"%s\","
      "\"master_position\":\"%s\",\"total_lot\":%.2f,"
      "\"symbol\":\"%s\",\"lot_multiplier\":%.2f,\"equity\":%.2f"
      ",\"account_name\":\"%s\",\"broker\":\"%s\",\"broker_server\":\"%s\"}",
      InpMasterID, InpSlaveID, pos_str, total_lot, InpMasterSymbol, InpLotMultiplier, equity,
      acct_name, broker, broker_srv);

   string response;
   int code = DoPost(InpBaseUrl + "/ping-master", payload, response);

   if(code == 200)
   {
      // Cek cooldown response dari server
      string status_resp = JsonGetString(response, "status");
      if(status_resp == "cooldown")
      {
         string available_at = JsonGetString(response, "available_at");
         PrintFormat("[SyncEA] ⛔ COOLDOWN: Pair tidak bisa digunakan. Tersedia: %s", available_at);
         // Tampilkan di panel
         int corner = GetMtCorner();
         int x = PNL_PAD, y = (InpPanelCorner==CORNER_BL||InpPanelCorner==CORNER_BR) ? 20 : 35;
         int h = 80;
         PSetRect(P+"FIN_BG",  x, y, PNL_W, h, CLR_BG, CLR_BORDER, corner);
         PSetRect(P+"FIN_ACC", x+1, y, PNL_W-2, 3, CLR_YELLOW, CLR_YELLOW, corner);
         PSetLabel(P+"FIN_T1", x+10, y+12, "⏳ PAIR IN COOLDOWN",     CLR_YELLOW, 11, corner);
         PSetLabel(P+"FIN_T2", x+10, y+32, "Available:",              CLR_GRAY,    8, corner, false);
         PSetLabel(P+"FIN_T3", x+10, y+45, available_at,              CLR_WHITE,   8, corner, false);
         PSetLabel(P+"FIN_T4", x+10, y+60, "Ganti ID atau tunggu.",   CLR_GRAY,    8, corner, false);
         ChartRedraw();
         g_pair_finished = true; // stop aktivitas
         return;
      }

      double slave_lot = 0.0, slave_equity = 0.0;
      string slave_symbol = "", slave_status = "OFFLINE";
      bool   slave_online = false;

      string slave_obj = JsonGetObject(response, "slave");
      if(slave_obj != "")
      {
         slave_lot    = JsonGetNumber(slave_obj, "total_lot");
         slave_equity = JsonGetNumber(slave_obj, "equity");
         slave_symbol = JsonGetString(slave_obj, "symbol");
         slave_online = JsonGetBool(slave_obj, "online");
      }

      double lot_diff = NormalizeDouble(total_lot - slave_lot, 2);
      UpdatePanelMaster(pos_str, slave_pos, total_lot, equity,
                        slave_symbol, slave_online, slave_lot, slave_equity, lot_diff);
   }
   else
      UpdatePanelError(StringFormat("HTTP %d | MQL %d", code, GetLastError()));
}

// ---------------------------------------------------------------------------
// Ping Slave
// ---------------------------------------------------------------------------

void DoPingSlave()
{
   double total_lot = GetTotalLot();
   double equity    = AccountInfoDouble(ACCOUNT_EQUITY);

   string acct_name  = AccountInfoString(ACCOUNT_NAME);
   string broker     = AccountInfoString(ACCOUNT_COMPANY);
   string broker_srv = AccountInfoString(ACCOUNT_SERVER);
   string payload = StringFormat(
      "{\"master_id\":\"%s\",\"slave_id\":\"%s\","
      "\"total_lot\":%.2f,\"symbol\":\"%s\",\"equity\":%.2f"
      ",\"account_name\":\"%s\",\"broker\":\"%s\",\"broker_server\":\"%s\"}",
      InpMasterID, InpSlaveID, total_lot, InpSlaveSymbol, equity,
      acct_name, broker, broker_srv);

   string response;
   int code = DoPost(InpBaseUrl + "/ping-slave", payload, response);

   if(code == 200)
   {
      // Cek cooldown response dari server
      string status_resp = JsonGetString(response, "status");
      if(status_resp == "cooldown")
      {
         string available_at = JsonGetString(response, "available_at");
         PrintFormat("[SyncEA] ⛔ COOLDOWN: Pair tidak bisa digunakan. Tersedia: %s", available_at);
         int corner = GetMtCorner();
         int x = PNL_PAD, y = (InpPanelCorner==CORNER_BL||InpPanelCorner==CORNER_BR) ? 20 : 35;
         int h = 80;
         PSetRect(P+"FIN_BG",  x, y, PNL_W, h, CLR_BG, CLR_BORDER, corner);
         PSetRect(P+"FIN_ACC", x+1, y, PNL_W-2, 3, CLR_YELLOW, CLR_YELLOW, corner);
         PSetLabel(P+"FIN_T1", x+10, y+12, "⏳ PAIR IN COOLDOWN",     CLR_YELLOW, 11, corner);
         PSetLabel(P+"FIN_T2", x+10, y+32, "Available:",              CLR_GRAY,    8, corner, false);
         PSetLabel(P+"FIN_T3", x+10, y+45, available_at,              CLR_WHITE,   8, corner, false);
         PSetLabel(P+"FIN_T4", x+10, y+60, "Ganti ID atau tunggu.",   CLR_GRAY,    8, corner, false);
         ChartRedraw();
         g_pair_finished = true;
         return;
      }

      bool   connected  = JsonGetBool(response, "connected");
      string slave_pos  = JsonGetString(response, "slave_position");
      if(slave_pos != "" && slave_pos != g_slave_position)
      {
         g_slave_position = slave_pos;
         PrintFormat("[SyncEA] Posisi Slave: %s", g_slave_position);
      }

      double master_lot = 0.0, master_equity = 0.0, master_multiplier = 1.0;
      string master_pos = "", master_symbol = "", master_status = "OFFLINE";
      bool   master_online = false;

      string master_obj = JsonGetObject(response, "master");
      if(master_obj != "")
      {
         master_lot        = JsonGetNumber(master_obj, "total_lot");
         master_equity     = JsonGetNumber(master_obj, "equity");
         master_multiplier = JsonGetNumber(master_obj, "lot_multiplier");
         master_pos        = JsonGetString(master_obj, "position");
         master_symbol     = JsonGetString(master_obj, "symbol");
         master_online     = JsonGetBool(master_obj, "online");
      }

      // Validasi symbol
      if(master_symbol != "" && InpMasterSymbol != "" &&
         StringUpper(InpMasterSymbol) != StringUpper(master_symbol))
      {
         PrintFormat("[SyncEA] ⚠ SYMBOL MISMATCH: local='%s' server='%s'", InpMasterSymbol, master_symbol);
         UpdatePanelError(StringFormat("SYMBOL MISMATCH!\nLocal: %s\nServer: %s", InpMasterSymbol, master_symbol));
         return;
      }

      // Validasi multiplier
      if(master_multiplier > 0.0 && MathAbs(InpLotMultiplier - master_multiplier) > 0.001)
         PrintFormat("[SyncEA] ⚠ MULTIPLIER MISMATCH: local=%.2f server=%.2f", InpLotMultiplier, master_multiplier);

      double lot_diff = NormalizeDouble(total_lot - master_lot, 2);
      UpdatePanelSlave(slave_pos, master_pos, total_lot, equity,
                       connected, master_symbol, master_online,
                       master_lot, master_equity, lot_diff);
   }
   else
      UpdatePanelError(StringFormat("HTTP %d | MQL %d", code, GetLastError()));
}

// ---------------------------------------------------------------------------
// Master report order
// ---------------------------------------------------------------------------

void DoMasterReportOrder(const string symbol, const string direction,
                         const double lot, const double price, const int ticket)
{
   string payload = StringFormat(
      "{\"master_id\":\"%s\",\"slave_id\":\"%s\","
      "\"master_ticket\":%d,\"symbol\":\"%s\","
      "\"direction\":\"%s\",\"lot\":%.2f,\"entry_price\":%.5f}",
      InpMasterID, InpSlaveID, ticket, symbol, direction, lot, price);
   string response;
   int code = DoPost(InpBaseUrl + "/order-open", payload, response);
   if(code == 200)
      PrintFormat("[SyncEA] Order dilaporkan. Slave akan %s %s.", JsonGetString(response,"slave_direction"), symbol);
   else
      PrintFormat("[SyncEA] Gagal lapor order. HTTP: %d | MQL: %d", code, GetLastError());
}

// ---------------------------------------------------------------------------
// Slave check pending
// ---------------------------------------------------------------------------

void DoSlaveCheckPending()
{
   string response;
   int code = DoGet(InpBaseUrl + "/pending-orders/" + InpSlaveID, response);
   if(code != 200) { PrintFormat("[SyncEA] Gagal ambil pending. HTTP: %d", code); return; }

   if(JsonGetNumber(response, "pending_count") <= 0) return;

   int pos = StringFind(response, "\"orders\":[");
   if(pos < 0) return;
   pos += 10;

   while(true)
   {
      int os = StringFind(response, "{", pos); if(os < 0) break;
      int oe = StringFind(response, "}", os);  if(oe < 0) break;
      string obj = StringSubstr(response, os, oe-os+1);

      int    pid  = (int)JsonGetNumber(obj, "id");
      string sym  = JsonGetString(obj, "symbol");
      string sdir = JsonGetString(obj, "slave_direction");
      double lot  = JsonGetNumber(obj, "lot");
      double ep   = JsonGetNumber(obj, "entry_price");

      if(pid > 0 && sym != "" && sdir != "" && lot > 0)
      {
         bool ready = true;
         if(InpDelayPips > 0 && ep > 0)
         {
            double point   = SymbolInfoDouble(InpSlaveSymbol, SYMBOL_POINT);
            int    digits  = (int)SymbolInfoInteger(InpSlaveSymbol, SYMBOL_DIGITS);
            double pip     = (digits==5||digits==3) ? point*10 : point;
            double diff    = MathAbs(SymbolInfoDouble(InpSlaveSymbol, SYMBOL_BID) - ep);
            ready = (diff >= InpDelayPips * pip);
            if(!ready)
               PrintFormat("[SyncEA] Pending #%d menunggu delay %.1f/%.1f pips", pid, diff/pip, (double)InpDelayPips);
         }
         if(ready)
         {
            // Cek margin sebelum eksekusi — kalau tidak cukup, skip semua pending
            double free_margin  = AccountInfoDouble(ACCOUNT_FREEMARGIN);
            if(free_margin <= 0.0)
            {
               PrintFormat("[SyncEA] ⚠ Free margin %.2f — skip semua pending.", free_margin);
               break;
            }
            DoSlaveExecuteOrder(pid, InpSlaveSymbol, sdir, lot);
         }
      }

      pos = oe + 1;
      if(pos < StringLen(response) && StringGetCharacter(response, pos) == ']') break;
   }
}

void DoSlaveExecuteOrder(const int pending_id, const string symbol,
                         const string direction, const double master_lot)
{
   ENUM_ORDER_TYPE order_type = (direction == "BUY") ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;

   double min_lot = SymbolInfoDouble(symbol, SYMBOL_VOLUME_MIN);
   double max_lot = SymbolInfoDouble(symbol, SYMBOL_VOLUME_MAX);
   double step    = SymbolInfoDouble(symbol, SYMBOL_VOLUME_STEP);

   // Hitung slave_lot: kalikan multiplier lalu bulatkan ke step broker — SEKALI saja
   double slave_lot = master_lot * InpLotMultiplier;
   slave_lot = MathRound(slave_lot / step) * step;             // snap ke step
   slave_lot = MathMax(min_lot, MathMin(max_lot, slave_lot));  // clamp min/max
   slave_lot = NormalizeDouble(slave_lot, 2);                  // bulatkan desimal

   if(slave_lot <= 0)
   {
      PrintFormat("[SyncEA] Pending #%d dilewati: slave_lot=0 (master_lot=%.2f multiplier=%.2f)",
                  pending_id, master_lot, InpLotMultiplier);
      return; // jangan confirm — lot tidak valid, margin tidak cukup dianggap skip
   }

   // Siapkan daftar order: split atau single
   double lots[];
   int    n = 1;
   if(InpSplitEnable && InpSplitLot > 0 && InpSplitLot < slave_lot)
   {
      // Bagi slave_lot menjadi potongan InpSplitLot, sisa masuk order terakhir
      int    full  = (int)MathFloor(slave_lot / InpSplitLot);
      double rem   = NormalizeDouble(slave_lot - full * InpSplitLot, 2);
      n = full + (rem >= min_lot ? 1 : 0);
      ArrayResize(lots, n);
      for(int i = 0; i < full; i++) lots[i] = InpSplitLot;
      if(rem >= min_lot) lots[full] = rem;
      PrintFormat("[SyncEA] Split: %d order (%.2f lot total)", n, slave_lot);
   }
   else
   {
      ArrayResize(lots, 1);
      lots[0] = slave_lot;
   }

   int    ok_count   = 0;
   int    fail_count = 0;
   ulong  last_ticket = 0;
   trade.SetAsyncMode(false); // sync agar ResultOrder() valid
   for(int i = 0; i < n; i++)
   {
      double price = (order_type == ORDER_TYPE_BUY)
                     ? SymbolInfoDouble(symbol, SYMBOL_ASK)
                     : SymbolInfoDouble(symbol, SYMBOL_BID);
      if(trade.PositionOpen(symbol, order_type, lots[i], price, 0, 0,
                            StringFormat("SyncEA #%d [%d/%d]", pending_id, i+1, n)))
      {
         ok_count++;
         last_ticket = trade.ResultOrder();
         PrintFormat("[SyncEA] %d/%d: %s %s %.2f @ %.5f ticket:%I64u",
                     i+1, n, direction, symbol, lots[i], price, last_ticket);
      }
      else
      {
         fail_count++;
         uint retcode = trade.ResultRetcode();
         PrintFormat("[SyncEA] GAGAL %d/%d: retcode=%d %s | lot=%.2f",
                     i+1, n, retcode, trade.ResultRetcodeDescription(), lots[i]);
         // Margin tidak cukup — hentikan loop, tidak perlu coba order berikutnya
         if(retcode == TRADE_RETCODE_REJECT || retcode == TRADE_RETCODE_NO_MONEY)
         {
            PrintFormat("[SyncEA] Margin tidak cukup (retcode=%d) — stop eksekusi pending #%d.", retcode, pending_id);
            break;
         }
      }
   }
   trade.SetAsyncMode(true);

   // Confirm HANYA jika SEMUA order berhasil — jika ada yang gagal (margin dll),
   // pending dibiarkan agar tidak ter-mark executed dengan lot yang salah
   if(ok_count == n && fail_count == 0)
   {
      string payload = StringFormat("{\"pending_id\":%d,\"slave_id\":\"%s\",\"slave_ticket\":%I64u}",
                                    pending_id, InpSlaveID, last_ticket);
      string resp;
      if(DoPost(InpBaseUrl + "/order-confirm", payload, resp) == 200)
         PrintFormat("[SyncEA] Konfirmasi OK. %d/%d order berhasil.", ok_count, n);
      else
         PrintFormat("[SyncEA] Gagal konfirmasi HTTP.");
   }
   else if(fail_count > 0)
   {
      PrintFormat("[SyncEA] ⚠ %d/%d order GAGAL — pending #%d TIDAK dikonfirmasi. Cek margin/broker.",
                  fail_count, n, pending_id);
   }
}

void DoReportPairFinished(const string finish_reason)
{
   string payload = StringFormat(
      "{\"master_id\":\"%s\",\"slave_id\":\"%s\",\"finish_reason\":\"%s\"}",
      InpMasterID, InpSlaveID, finish_reason);
   string resp;
   int code = DoPost(InpBaseUrl + "/pair-finished", payload, resp);
   if(code == 200)
      PrintFormat("[SyncEA] Pair finished dikirim ke server (%s).", finish_reason);
   else
      PrintFormat("[SyncEA] Gagal kirim pair-finished. HTTP: %d | MQL: %d", code, GetLastError());
}

void DrawPanelFinished(const string reason)
{
   int corner  = GetMtCorner();
   int x = PNL_PAD, y = (InpPanelCorner == CORNER_BL || InpPanelCorner == CORNER_BR) ? 20 : 35;

   // Timpa panel dengan layar "SESSION ENDED"
   string reason_str = (reason == "equity") ? "Equity Target Reached" : "Stop Out Triggered";
   string cooldown_str = "Cooldown: 7 hari";

   int h = 90;
   PSetRect(P+"FIN_BG",  x,    y,    PNL_W,   h,  CLR_BG,     CLR_BORDER, corner);
   PSetRect(P+"FIN_ACC", x+1,  y,    PNL_W-2, 3,  CLR_RED,    CLR_RED,    corner);
   PSetLabel(P+"FIN_T1", x+10, y+12, "⛔ SESSION ENDED",     CLR_RED,    13, corner);
   PSetLabel(P+"FIN_T2", x+10, y+34, reason_str,             CLR_WHITE,   8, corner, false);
   PSetLabel(P+"FIN_T3", x+10, y+50, cooldown_str,           CLR_GRAY,    8, corner, false);
   PSetLabel(P+"FIN_T4", x+10, y+65, "EA tidak aktif.",      CLR_GRAY,    8, corner, false);
   ChartRedraw();
}

// ---------------------------------------------------------------------------
// SO event
// ---------------------------------------------------------------------------

void DoReportSO(const string my_id, const string pair_id,
                const string symbol, const double close_price)
{
   string payload = StringFormat(
      "{\"account_id\":\"%s\",\"pair_id\":\"%s\","
      "\"symbol\":\"%s\",\"close_price\":%.5f,\"reason\":\"so\"}",
      my_id, pair_id, symbol, close_price);
   string resp;
   if(DoPost(InpBaseUrl + "/order-closed", payload, resp) == 200)
      PrintFormat("[SyncEA] Event SO dikirim.");
   else
      PrintFormat("[SyncEA] Gagal kirim SO. HTTP: %d | MQL: %d", 0, GetLastError());
}

void DoCheckCloseEvents()
{
   string my_id = (InpRole == ROLE_MASTER) ? InpMasterID : InpSlaveID;
   string resp;
   if(DoGet(InpBaseUrl + "/close-events/" + my_id, resp) != 200) return;
   if(JsonGetNumber(resp, "event_count") <= 0) return;

   PrintFormat("[SyncEA] ⚠ Event SO dari lawan. Auto-close semua posisi...");
   g_closing_by_event = true;
   CloseAllPositionsAndOrders("Partner Stop Out", false);
   g_closing_by_event = false;

   // Jangan langsung selesai — tetap ping sampai lot = 0
   g_pair_finished    = false;
   g_waiting_lot_zero = true;
}
