from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import FileResponse
from pydantic import BaseModel
from datetime import datetime, timezone, timedelta
import aiosqlite
import os
app = FastAPI(title="SyncEA Bridge")
DB_PATH = "syncea.db"
# ---------------------------------------------------------------------------
# Database Setup
# ---------------------------------------------------------------------------
async def init_db():
    async with aiosqlite.connect(DB_PATH) as db:
        await db.execute("""
            CREATE TABLE IF NOT EXISTS account_status (
                account_id      TEXT PRIMARY KEY,
                role            TEXT NOT NULL,
                pair_id         TEXT NOT NULL,
                total_lot       REAL DEFAULT 0.0,
                master_position TEXT DEFAULT '',
                symbol          TEXT DEFAULT '',
                lot_multiplier  REAL DEFAULT 1.0,
                equity          REAL DEFAULT 0.0,
                last_ping       TEXT NOT NULL
            )
        """)
        for col, definition in [
            ("symbol",         "TEXT DEFAULT ''"),
            ("lot_multiplier", "REAL DEFAULT 1.0"),
            ("equity",         "REAL DEFAULT 0.0"),
            ("account_name",   "TEXT DEFAULT ''"),
            ("broker",         "TEXT DEFAULT ''"),
            ("broker_server",  "TEXT DEFAULT ''"),
            ("ip_address",     "TEXT DEFAULT ''"),
        ]:
            try:
                await db.execute(f"ALTER TABLE account_status ADD COLUMN {col} {definition}")
            except Exception:
                pass
        await db.execute("""
            CREATE TABLE IF NOT EXISTS pending_orders (
                id               INTEGER PRIMARY KEY AUTOINCREMENT,
                master_id        TEXT NOT NULL,
                slave_id         TEXT NOT NULL,
                master_ticket    INTEGER NOT NULL,
                symbol           TEXT NOT NULL,
                master_direction TEXT NOT NULL,
                slave_direction  TEXT NOT NULL,
                lot              REAL NOT NULL,
                entry_price      REAL NOT NULL,
                created_at       TEXT NOT NULL,
                status           TEXT DEFAULT 'pending'
            )
        """)
        await db.execute("""
            CREATE TABLE IF NOT EXISTS close_events (
                id          INTEGER PRIMARY KEY AUTOINCREMENT,
                account_id  TEXT NOT NULL,
                pair_id     TEXT NOT NULL,
                symbol      TEXT NOT NULL,
                close_price REAL NOT NULL,
                reason      TEXT NOT NULL,
                created_at  TEXT NOT NULL,
                consumed    INTEGER DEFAULT 0
            )
        """)
        # Tabel pair sessions — mencatat riwayat dan cooldown setiap pasang
        await db.execute("""
            CREATE TABLE IF NOT EXISTS pair_sessions (
                id              INTEGER PRIMARY KEY AUTOINCREMENT,
                master_id       TEXT NOT NULL,
                slave_id        TEXT NOT NULL,
                started_at      TEXT NOT NULL,
                finished_at     TEXT,
                finish_reason   TEXT,          -- 'so' atau 'equity'
                cooldown_days   INTEGER DEFAULT 7,
                master_equity_start REAL DEFAULT 0.0,
                slave_equity_start  REAL DEFAULT 0.0
            )
        """)
        for col, definition in [
            ("master_equity_start", "REAL DEFAULT 0.0"),
            ("slave_equity_start",  "REAL DEFAULT 0.0"),
        ]:
            try:
                await db.execute(f"ALTER TABLE pair_sessions ADD COLUMN {col} {definition}")
            except Exception:
                pass
        await db.commit()
@app.on_event("startup")
async def startup():
    await init_db()
# ---------------------------------------------------------------------------
# Models
# ---------------------------------------------------------------------------
class PingPayload(BaseModel):
    master_id:       str
    slave_id:        str
    master_position: str
    total_lot:       float = 0.0
    symbol:          str   = ""
    lot_multiplier:  float = 1.0
    equity:          float = 0.0
    account_name:    str   = ""
    broker:          str   = ""
    broker_server:   str   = ""
class SlavePayload(BaseModel):
    master_id:    str
    slave_id:     str
    total_lot:    float = 0.0
    symbol:       str   = ""
    equity:       float = 0.0
    account_name: str   = ""
    broker:       str   = ""
    broker_server: str  = ""
class OrderOpenPayload(BaseModel):
    master_id:     str
    slave_id:      str
    master_ticket: int
    symbol:        str
    direction:     str
    lot:           float
    entry_price:   float
class OrderConfirmPayload(BaseModel):
    pending_id:  int
    slave_id:    str
    slave_ticket: int
class OrderClosedPayload(BaseModel):
    account_id:  str
    pair_id:     str
    symbol:      str
    close_price: float
    reason:      str   # hanya "so"
class PairFinishedPayload(BaseModel):
    master_id:    str
    slave_id:     str
    finish_reason: str  # "so" atau "equity"
# ---------------------------------------------------------------------------
# Helper
# ---------------------------------------------------------------------------
def now_utc() -> str:
    return datetime.now(timezone.utc).isoformat()
async def upsert_account(db, account_id: str, role: str, pair_id: str,
                         total_lot: float, master_position: str = "",
                         symbol: str = "", lot_multiplier: float = 1.0,
                         equity: float = 0.0,
                         account_name: str = "", broker: str = "",
                         broker_server: str = "", ip_address: str = ""):
    await db.execute("""
        INSERT INTO account_status
            (account_id, role, pair_id, total_lot, master_position,
             symbol, lot_multiplier, equity, last_ping,
             account_name, broker, broker_server, ip_address)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(account_id) DO UPDATE SET
            total_lot       = excluded.total_lot,
            master_position = excluded.master_position,
            symbol          = excluded.symbol,
            lot_multiplier  = excluded.lot_multiplier,
            equity          = excluded.equity,
            last_ping       = excluded.last_ping,
            account_name    = excluded.account_name,
            broker          = excluded.broker,
            broker_server   = excluded.broker_server,
            ip_address      = excluded.ip_address
    """, (account_id, role, pair_id, total_lot, master_position,
          symbol, lot_multiplier, equity, now_utc(),
          account_name, broker, broker_server, ip_address))
    await db.commit()
async def get_account(db, account_id: str):
    async with db.execute(
        """SELECT account_id, role, pair_id, total_lot, master_position,
                  symbol, lot_multiplier, equity, last_ping,
                  account_name, broker, broker_server, ip_address
           FROM account_status WHERE account_id = ?""",
        (account_id,)
    ) as cursor:
        row = await cursor.fetchone()
        if row:
            return {
                "account_id":      row[0],
                "role":            row[1],
                "pair_id":         row[2],
                "total_lot":       row[3],
                "master_position": row[4],
                "symbol":          row[5],
                "lot_multiplier":  row[6],
                "equity":          row[7],
                "last_ping":       row[8],
                "account_name":    row[9],
                "broker":          row[10],
                "broker_server":   row[11],
                "ip_address":      row[12],
            }
        return None
def is_online(last_ping_str: str, timeout_seconds: int = 10) -> bool:
    last_ping = datetime.fromisoformat(last_ping_str)
    if last_ping.tzinfo is None:
        last_ping = last_ping.replace(tzinfo=timezone.utc)
    return (datetime.now(timezone.utc) - last_ping).total_seconds() <= timeout_seconds
async def get_active_session(db, master_id: str, slave_id: str):
    """Ambil session aktif (belum finished) untuk pair ini."""
    async with db.execute("""
        SELECT id, started_at FROM pair_sessions
        WHERE master_id = ? AND slave_id = ? AND finished_at IS NULL
        ORDER BY id DESC LIMIT 1
    """, (master_id, slave_id)) as cursor:
        row = await cursor.fetchone()
        return {"id": row[0], "started_at": row[1]} if row else None
async def check_cooldown(db, master_id: str, slave_id: str):
    """
    Cek apakah pair sedang dalam cooldown.
    Return: (in_cooldown: bool, available_at: str | None)
    """
    async with db.execute("""
        SELECT finished_at, cooldown_days FROM pair_sessions
        WHERE master_id = ? AND slave_id = ? AND finished_at IS NOT NULL
        ORDER BY id DESC LIMIT 1
    """, (master_id, slave_id)) as cursor:
        row = await cursor.fetchone()
    if not row:
        return False, None
    finished_at_str, cooldown_days = row[0], row[1]
    finished_at = datetime.fromisoformat(finished_at_str)
    if finished_at.tzinfo is None:
        finished_at = finished_at.replace(tzinfo=timezone.utc)
    available_at = finished_at + timedelta(days=cooldown_days)
    if datetime.now(timezone.utc) < available_at:
        return True, available_at.strftime("%Y-%m-%d %H:%M UTC")
    return False, None
async def ensure_session(db, master_id: str, slave_id: str):
    """Buat session baru jika belum ada session aktif."""
    session = await get_active_session(db, master_id, slave_id)
    if not session:
        master = await get_account(db, master_id)
        slave  = await get_account(db, slave_id)
        master_equity_start = master["equity"] if master else 0.0
        slave_equity_start  = slave["equity"]  if slave else 0.0
        await db.execute("""
            INSERT INTO pair_sessions
                (master_id, slave_id, started_at,
                 master_equity_start, slave_equity_start)
            VALUES (?, ?, ?, ?, ?)
        """, (master_id, slave_id, now_utc(),
              master_equity_start, slave_equity_start))
        await db.commit()
# ---------------------------------------------------------------------------
# Ping Master
# ---------------------------------------------------------------------------
@app.post("/ping-master")
async def ping_master(payload: PingPayload, request: Request):
    position = payload.master_position.upper()
    if position not in ("BUY", "SELL"):
        raise HTTPException(status_code=400, detail="master_position harus 'BUY' atau 'SELL'")
    slave_position = "SELL" if position == "BUY" else "BUY"
    ip_address = request.client.host if request.client else ""
    async with aiosqlite.connect(DB_PATH) as db:
        # Cek cooldown
        in_cooldown, available_at = await check_cooldown(db, payload.master_id, payload.slave_id)
        if in_cooldown:
            return {
                "status":       "cooldown",
                "message":      f"Pair dalam cooldown. Tersedia kembali: {available_at}",
                "available_at": available_at,
            }
        await upsert_account(db, payload.master_id, "master", payload.slave_id,
                             payload.total_lot, position,
                             payload.symbol, payload.lot_multiplier, payload.equity,
                             payload.account_name, payload.broker, payload.broker_server,
                             ip_address)
        await ensure_session(db, payload.master_id, payload.slave_id)
        # Jika session aktif belum punya master_equity_start, isi sekarang
        await db.execute("""
            UPDATE pair_sessions
            SET master_equity_start = ?
            WHERE master_id = ? AND slave_id = ?
              AND finished_at IS NULL
              AND master_equity_start = 0.0
        """, (payload.equity, payload.master_id, payload.slave_id))
        await db.commit()
        slave = await get_account(db, payload.slave_id)
    slave_info = None
    if slave:
        slave_info = {
            "account_id": slave["account_id"],
            "position":   slave_position,
            "total_lot":  slave["total_lot"],
            "symbol":     slave["symbol"],
            "equity":     slave["equity"],
            "online":     is_online(slave["last_ping"]),
            "last_ping":  slave["last_ping"],
        }
    lot_diff = round(payload.total_lot - (slave["total_lot"] if slave else 0.0), 2)
    return {
        "status":          "ok",
        "master_id":       payload.master_id,
        "master_position": position,
        "total_lot":       payload.total_lot,
        "symbol":          payload.symbol,
        "lot_multiplier":  payload.lot_multiplier,
        "equity":          payload.equity,
        "slave":           slave_info,
        "lot_diff":        lot_diff,
    }
# ---------------------------------------------------------------------------
# Ping Slave
# ---------------------------------------------------------------------------
@app.post("/ping-slave")
async def ping_slave(payload: SlavePayload, request: Request):
    ip_address = request.client.host if request.client else ""
    async with aiosqlite.connect(DB_PATH) as db:
        # Cek cooldown
        in_cooldown, available_at = await check_cooldown(db, payload.master_id, payload.slave_id)
        if in_cooldown:
            return {
                "status":       "cooldown",
                "message":      f"Pair dalam cooldown. Tersedia kembali: {available_at}",
                "available_at": available_at,
                "connected":    False,
            }
        await upsert_account(db, payload.slave_id, "slave", payload.master_id,
                             payload.total_lot, "",
                             payload.symbol, 1.0, payload.equity,
                             payload.account_name, payload.broker, payload.broker_server,
                             ip_address)
        # Jika session aktif belum punya slave_equity_start, isi sekarang
        await db.execute("""
            UPDATE pair_sessions
            SET slave_equity_start = ?
            WHERE master_id = ? AND slave_id = ?
              AND finished_at IS NULL
              AND slave_equity_start = 0.0
        """, (payload.equity, payload.master_id, payload.slave_id))
        await db.commit()
        master = await get_account(db, payload.master_id)
    if not master:
        return {
            "status":       "ok",
            "connected":    False,
            "message":      "Master belum terdaftar di server.",
            "master":       None,
            "slave_position": None,
            "lot_diff":     0.0,
        }
    master_online   = is_online(master["last_ping"])
    pair_match      = master["pair_id"] == payload.slave_id
    master_position = master["master_position"].upper()
    slave_position  = "SELL" if master_position == "BUY" else "BUY"
    lot_diff        = round(payload.total_lot - master["total_lot"], 2)
    return {
        "status":        "ok",
        "connected":     master_online and pair_match,
        "slave_position": slave_position,
        "master": {
            "account_id":    master["account_id"],
            "position":      master_position,
            "total_lot":     master["total_lot"],
            "symbol":        master["symbol"],
            "lot_multiplier":master["lot_multiplier"],
            "equity":        master["equity"],
            "online":        master_online,
            "last_ping":     master["last_ping"],
        },
        "lot_diff":   lot_diff,
        "pair_match": pair_match,
    }
# ---------------------------------------------------------------------------
# Status
# ---------------------------------------------------------------------------
@app.get("/status/{account_id}")
async def get_status(account_id: str):
    async with aiosqlite.connect(DB_PATH) as db:
        account = await get_account(db, account_id)
    if not account:
        raise HTTPException(status_code=404, detail="Akun tidak ditemukan.")
    account["online"] = is_online(account["last_ping"])
    return account
# ---------------------------------------------------------------------------
# Dashboard Data
# ---------------------------------------------------------------------------
@app.get("/dashboard-data")
async def dashboard_data():
    async with aiosqlite.connect(DB_PATH) as db:
        async with db.execute("""
            SELECT
                ps.id, ps.master_id, ps.slave_id, ps.started_at, ps.finished_at,
                ps.finish_reason, ps.cooldown_days,
                ps.master_equity_start, ps.slave_equity_start,
                m.account_name, m.broker, m.broker_server, m.ip_address,
                m.symbol, m.total_lot, m.equity, m.last_ping,
                s.account_name, s.broker, s.broker_server, s.ip_address,
                s.symbol, s.total_lot, s.equity, s.last_ping
            FROM pair_sessions ps
            LEFT JOIN account_status m ON m.account_id = ps.master_id
            LEFT JOIN account_status s ON s.account_id = ps.slave_id
            ORDER BY ps.id DESC
        """) as cursor:
            rows = await cursor.fetchall()

    now = datetime.now(timezone.utc)
    pairs = []
    for row in rows:
        (session_id, master_id, slave_id, started_at, finished_at,
         finish_reason, cooldown_days, m_eq_start, s_eq_start,
         m_name, m_broker, m_broker_srv, m_ip, m_symbol, m_lot, m_equity, m_ping,
         s_name, s_broker, s_broker_srv, s_ip, s_symbol, s_lot, s_equity, s_ping) = row

        started_dt = datetime.fromisoformat(started_at)
        if started_dt.tzinfo is None:
            started_dt = started_dt.replace(tzinfo=timezone.utc)

        # Determine status
        available_at = None
        if finished_at is None:
            status = "running"
        else:
            fin_dt = datetime.fromisoformat(finished_at)
            if fin_dt.tzinfo is None:
                fin_dt = fin_dt.replace(tzinfo=timezone.utc)
            avail_dt = fin_dt + timedelta(days=cooldown_days)
            if now < avail_dt:
                status = "cooldown"
                available_at = avail_dt.strftime("%Y-%m-%d %H:%M UTC")
            elif finish_reason == "so":
                status = "finished_so"
            else:
                status = "finished_equity"

        # Duration in seconds
        if status == "running":
            duration_seconds = (now - started_dt).total_seconds()
        else:
            end_dt = fin_dt if finished_at is not None else now
            duration_seconds = (end_dt - started_dt).total_seconds()

        # Equity & drawdown
        master_equity_start = m_eq_start or 0.0
        slave_equity_start  = s_eq_start or 0.0
        master_drawdown = round(master_equity_start - (m_equity if m_equity is not None else 0.0), 2)
        slave_drawdown  = round(slave_equity_start - (s_equity if s_equity is not None else 0.0), 2)
        total_equity = (m_equity + s_equity
                        if (m_equity is not None and s_equity is not None) else 0.0)

        def make_account(acct_id, name, broker, broker_srv, ip, symbol, lot, equity, ping_str):
            if ping_str is None:
                return {
                    "account_id":   acct_id,
                    "account_name": name or "",
                    "broker":       broker or "",
                    "broker_server": broker_srv or "",
                    "ip_address":   ip or "",
                    "symbol":       symbol or "",
                    "total_lot":    lot or 0.0,
                    "equity":       equity or 0.0,
                    "online":       False,
                    "last_ping":    "",
                }
            return {
                "account_id":   acct_id,
                "account_name": name or "",
                "broker":       broker or "",
                "broker_server": broker_srv or "",
                "ip_address":   ip or "",
                "symbol":       symbol or "",
                "total_lot":    lot or 0.0,
                "equity":       equity or 0.0,
                "online":       is_online(ping_str),
                "last_ping":    ping_str,
            }

        master_obj = make_account(master_id, m_name, m_broker, m_broker_srv, m_ip,
                                  m_symbol, m_lot, m_equity, m_ping)
        slave_obj  = make_account(slave_id,  s_name, s_broker, s_broker_srv, s_ip,
                                  s_symbol, s_lot, s_equity, s_ping)
        master_obj["equity_start"] = master_equity_start
        slave_obj["equity_start"]  = slave_equity_start
        master_obj["drawdown"]     = master_drawdown
        slave_obj["drawdown"]      = slave_drawdown

        pairs.append({
            "session_id":   session_id,
            "master_id":    master_id,
            "slave_id":     slave_id,
            "status":       status,
            "started_at":   started_at,
            "finished_at":  finished_at,
            "finish_reason": finish_reason,
            "cooldown_days": cooldown_days,
            "available_at": available_at,
            "master_equity_start": master_equity_start,
            "slave_equity_start":  slave_equity_start,
            "master_drawdown":     master_drawdown,
            "slave_drawdown":      slave_drawdown,
            "total_equity":        round(total_equity, 2),
            "duration_seconds":    round(duration_seconds, 1),
            "master": master_obj,
            "slave":  slave_obj,
        })

    # Sort: running first, then cooldown, then finished
    order = {"running": 0, "cooldown": 1, "finished_so": 2, "finished_equity": 2}
    pairs.sort(key=lambda p: order.get(p["status"], 2))

    total    = len(pairs)
    running  = sum(1 for p in pairs if p["status"] == "running")
    cooldown = sum(1 for p in pairs if p["status"] == "cooldown")
    finished = sum(1 for p in pairs if p["status"] in ("finished_so", "finished_equity"))

    return {
        "pairs":    pairs,
        "total":    total,
        "running":  running,
        "cooldown": cooldown,
        "finished": finished,
    }
# ---------------------------------------------------------------------------
# Dashboard HTML
# ---------------------------------------------------------------------------
DASHBOARD_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "dashboard.html")

@app.get("/")
@app.get("/dashboard.html")
async def serve_dashboard():
    return FileResponse(DASHBOARD_PATH)
# ---------------------------------------------------------------------------
# Order Open
# ---------------------------------------------------------------------------
@app.post("/order-open")
async def order_open(payload: OrderOpenPayload):
    direction = payload.direction.upper()
    if direction not in ("BUY", "SELL"):
        raise HTTPException(status_code=400, detail="direction harus 'BUY' atau 'SELL'")
    slave_direction = "SELL" if direction == "BUY" else "BUY"
    async with aiosqlite.connect(DB_PATH) as db:
        await db.execute("""
            INSERT INTO pending_orders
                (master_id, slave_id, master_ticket, symbol, master_direction,
                 slave_direction, lot, entry_price, created_at, status)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending')
        """, (payload.master_id, payload.slave_id, payload.master_ticket,
              payload.symbol, direction, slave_direction,
              payload.lot, payload.entry_price, now_utc()))
        await db.commit()
    return {
        "status":          "ok",
        "message":         "Order pending dibuat untuk Slave.",
        "slave_direction": slave_direction,
        "lot":             payload.lot,
        "symbol":          payload.symbol,
    }
# ---------------------------------------------------------------------------
# Pending Orders
# ---------------------------------------------------------------------------
@app.get("/pending-orders/{slave_id}")
async def get_pending_orders(slave_id: str):
    async with aiosqlite.connect(DB_PATH) as db:
        async with db.execute("""
            SELECT id, master_id, master_ticket, symbol,
                   master_direction, slave_direction, lot, entry_price, created_at
            FROM pending_orders
            WHERE slave_id = ? AND status = 'pending'
            ORDER BY created_at ASC
        """, (slave_id,)) as cursor:
            rows = await cursor.fetchall()
    orders = [{
        "id":               row[0],
        "master_id":        row[1],
        "master_ticket":    row[2],
        "symbol":           row[3],
        "master_direction": row[4],
        "slave_direction":  row[5],
        "lot":              row[6],
        "entry_price":      row[7],
        "created_at":       row[8],
    } for row in rows]
    return {"pending_count": len(orders), "orders": orders}
# ---------------------------------------------------------------------------
# Order Confirm
# ---------------------------------------------------------------------------
@app.post("/order-confirm")
async def order_confirm(payload: OrderConfirmPayload):
    async with aiosqlite.connect(DB_PATH) as db:
        async with db.execute(
            "SELECT id FROM pending_orders WHERE id = ? AND slave_id = ?",
            (payload.pending_id, payload.slave_id)
        ) as cursor:
            row = await cursor.fetchone()
        if not row:
            raise HTTPException(status_code=404, detail="Pending order tidak ditemukan.")
        await db.execute("UPDATE pending_orders SET status = 'executed' WHERE id = ?",
                         (payload.pending_id,))
        await db.commit()
    return {"status": "ok", "message": "Order dikonfirmasi sebagai executed."}
# ---------------------------------------------------------------------------
# SO Event
# ---------------------------------------------------------------------------
@app.post("/order-closed")
async def order_closed(payload: OrderClosedPayload):
    if payload.reason.lower() != "so":
        raise HTTPException(status_code=400, detail="reason hanya menerima 'so'")
    async with aiosqlite.connect(DB_PATH) as db:
        await db.execute("""
            INSERT INTO close_events
                (account_id, pair_id, symbol, close_price, reason, created_at, consumed)
            VALUES (?, ?, ?, ?, ?, ?, 0)
        """, (payload.account_id, payload.pair_id,
              payload.symbol, payload.close_price,
              payload.reason.lower(), now_utc()))
        await db.commit()
    return {
        "status":      "ok",
        "message":     "SO event dicatat. Lawan akan auto-close semua posisi.",
        "close_price": payload.close_price,
        "symbol":      payload.symbol,
    }
@app.get("/close-events/{account_id}")
async def get_close_events(account_id: str):
    async with aiosqlite.connect(DB_PATH) as db:
        async with db.execute("""
            SELECT id, account_id, symbol, close_price, reason, created_at
            FROM close_events
            WHERE pair_id = ? AND consumed = 0
            ORDER BY created_at ASC
        """, (account_id,)) as cursor:
            rows = await cursor.fetchall()
        if rows:
            ids = [row[0] for row in rows]
            await db.execute(
                f"UPDATE close_events SET consumed = 1 WHERE id IN ({','.join('?'*len(ids))})",
                ids
            )
            await db.commit()
    events = [{
        "id":          row[0],
        "from":        row[1],
        "symbol":      row[2],
        "close_price": row[3],
        "reason":      row[4],
        "created_at":  row[5],
    } for row in rows]
    return {"event_count": len(events), "events": events}
# ---------------------------------------------------------------------------
# Pair Finished — dipanggil EA saat CloseAllPositionsAndOrders()
# ---------------------------------------------------------------------------
@app.post("/pair-finished")
async def pair_finished(payload: PairFinishedPayload):
    reason = payload.finish_reason.lower()
    if reason not in ("so", "equity"):
        raise HTTPException(status_code=400, detail="finish_reason harus 'so' atau 'equity'")
    async with aiosqlite.connect(DB_PATH) as db:
        # 1. Tutup session aktif
        await db.execute("""
            UPDATE pair_sessions
            SET finished_at = ?, finish_reason = ?
            WHERE master_id = ? AND slave_id = ? AND finished_at IS NULL
        """, (now_utc(), reason, payload.master_id, payload.slave_id))
        # 2. Cancel semua pending orders pair ini
        await db.execute("""
            UPDATE pending_orders
            SET status = 'cancelled'
            WHERE master_id = ? AND slave_id = ? AND status = 'pending'
        """, (payload.master_id, payload.slave_id))
        # 3. Consumed semua close events pair ini yang belum dibaca
        await db.execute("""
            UPDATE close_events SET consumed = 1
            WHERE (account_id = ? OR pair_id = ?)
              AND (account_id = ? OR pair_id = ?)
              AND consumed = 0
        """, (payload.master_id, payload.master_id,
              payload.slave_id,  payload.slave_id))
        await db.commit()
    return {
        "status":        "ok",
        "message":       f"Pair selesai ({reason}). Pending dibatalkan. Cooldown 7 hari dimulai.",
        "master_id":     payload.master_id,
        "slave_id":      payload.slave_id,
        "finish_reason": reason,
    }
# ---------------------------------------------------------------------------
# Cooldown config — update cooldown_days untuk pair tertentu (untuk web monitoring)
# ---------------------------------------------------------------------------
@app.patch("/pair-cooldown")
async def update_cooldown(master_id: str, slave_id: str, cooldown_days: int):
    if cooldown_days < 0:
        raise HTTPException(status_code=400, detail="cooldown_days tidak boleh negatif.")
    async with aiosqlite.connect(DB_PATH) as db:
        await db.execute("""
            UPDATE pair_sessions SET cooldown_days = ?
            WHERE master_id = ? AND slave_id = ?
              AND id = (SELECT MAX(id) FROM pair_sessions
                        WHERE master_id = ? AND slave_id = ?)
        """, (cooldown_days, master_id, slave_id, master_id, slave_id))
        await db.commit()
    return {
        "status":        "ok",
        "master_id":     master_id,
        "slave_id":      slave_id,
        "cooldown_days": cooldown_days,
    }
