from fastapi import FastAPI, HTTPException
from pydantic import BaseModel
from datetime import datetime, timezone, timedelta
import aiosqlite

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
                cooldown_days   INTEGER DEFAULT 7
            )
        """)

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

class SlavePayload(BaseModel):
    master_id: str
    slave_id:  str
    total_lot: float = 0.0
    symbol:    str   = ""
    equity:    float = 0.0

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
                         equity: float = 0.0):
    await db.execute("""
        INSERT INTO account_status
            (account_id, role, pair_id, total_lot, master_position,
             symbol, lot_multiplier, equity, last_ping)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(account_id) DO UPDATE SET
            total_lot       = excluded.total_lot,
            master_position = excluded.master_position,
            symbol          = excluded.symbol,
            lot_multiplier  = excluded.lot_multiplier,
            equity          = excluded.equity,
            last_ping       = excluded.last_ping
    """, (account_id, role, pair_id, total_lot, master_position,
          symbol, lot_multiplier, equity, now_utc()))
    await db.commit()

async def get_account(db, account_id: str):
    async with db.execute(
        """SELECT account_id, role, pair_id, total_lot, master_position,
                  symbol, lot_multiplier, equity, last_ping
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
        await db.execute("""
            INSERT INTO pair_sessions (master_id, slave_id, started_at)
            VALUES (?, ?, ?)
        """, (master_id, slave_id, now_utc()))
        await db.commit()

# ---------------------------------------------------------------------------
# Ping Master
# ---------------------------------------------------------------------------

@app.post("/ping-master")
async def ping_master(payload: PingPayload):
    position = payload.master_position.upper()
    if position not in ("BUY", "SELL"):
        raise HTTPException(status_code=400, detail="master_position harus 'BUY' atau 'SELL'")

    slave_position = "SELL" if position == "BUY" else "BUY"

    async with aiosqlite.connect(DB_PATH) as db:
        # Cek cooldown
        in_cooldown, available_at = await check_cooldown(db, payload.master_id, payload.slave_id)
        if in_cooldown:
            return {
                "status":       "cooldown",
                "message":      f"Pair dalam cooldown. Tersedia kembali: {available_at}",
                "available_at": available_at,
            }

        await ensure_session(db, payload.master_id, payload.slave_id)
        await upsert_account(db, payload.master_id, "master", payload.slave_id,
                             payload.total_lot, position,
                             payload.symbol, payload.lot_multiplier, payload.equity)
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
async def ping_slave(payload: SlavePayload):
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
                             payload.symbol, 1.0, payload.equity)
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
