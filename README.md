# SyncEA — Panduan Lengkap

Sistem sinkronisasi trading dua akun MT5 secara otomatis menggunakan arsitektur Master-Slave melalui server bridge FastAPI.

---

## Daftar Isi

1. [Cara Kerja](#cara-kerja)
2. [Instalasi Server](#instalasi-server)
3. [Instalasi EA di MT5](#instalasi-ea-di-mt5)
4. [Panduan Input Parameter](#panduan-input-parameter)
5. [Tabel Lot Multiplier](#tabel-lot-multiplier)
6. [Fitur-Fitur](#fitur-fitur)
7. [Siklus Hidup Pair](#siklus-hidup-pair)
8. [Dashboard Monitor](#dashboard-monitor)
9. [Dashboard Web Monitor](#dashboard-web-monitor)
10. [Troubleshooting](#troubleshooting)

---

## Cara Kerja

```
[MT5 Master EA] ←→ [Server Bridge] ←→ [MT5 Slave EA]
```

- **Master** membuka order → server mencatat → **Slave** membuka order berlawanan arah secara otomatis
- Keduanya saling monitor equity secara real-time
- Jika salah satu kena **Stop Out**, akun lawan otomatis close semua posisi
- Setiap pasang Master-Slave memiliki siklus: **Aktif → Selesai → Cooldown → Aktif lagi**

---

## Instalasi Server

### Persyaratan
- Python 3.8+
- pip

### Langkah

```bash
# 1. Install dependencies
pip install -r requirements.txt

# 2. Jalankan server
uvicorn app:app --host 0.0.0.0 --port 8000
```

Server berjalan di `http://YOUR_IP:8000`

> **Catatan VPS:** Pastikan port 8000 sudah dibuka di firewall.

---

## Instalasi EA di MT5

### 1. Copy File EA

Salin `syncEa.mq5` ke folder:
```
MT5 → File → Open Data Folder → MQL5 → Experts
```

### 2. Compile EA

Buka file di MetaEditor → tekan **F7** untuk compile. Pastikan tidak ada error.

### 3. Izinkan WebRequest

```
MT5 → Tools → Options → Expert Advisors
☑ Allow WebRequest for listed URL
Tambahkan: http://YOUR_SERVER_IP:8000
```

### 4. Nyalakan AutoTrading

Pastikan tombol **AutoTrading** di toolbar MT5 sudah **ON (hijau)** sebelum EA dipasang. Jika tombol masih merah (off), EA akan menolak jalan.

### 5. Pasang EA

Drag EA ke chart di akun **Master** dan akun **Slave** masing-masing.

> **Penting:** EA memeriksa status AutoTrading saat start (lihat [Guard AutoTrading](#guard-autotrading)). Jika tombol AutoTrading masih merah saat EA dipasang, muncul Alert `[SyncEA] AUTO TRADING OFF!...` dan EA tidak jalan (INIT_FAILED). Nyalakan AutoTrading lalu pasang ulang EA.

---

## Panduan Input Parameter

### Group: Identity

| Parameter | Keterangan | Contoh Master | Contoh Slave |
|-----------|-----------|--------------|-------------|
| `Peran EA Ini` | Pilih peran akun ini | `Master (Sender)` | `Slave (Receiver)` |
| `Posisi Master` | Arah posisi Master (BUY/SELL) | `BUY` | *(diabaikan)* |
| `ID Akun Master` | Nomor ID unik akun Master | `111111` | `111111` *(sama)* |
| `ID Akun Slave` | Nomor ID unik akun Slave | `222222` | `222222` *(sama)* |
| `URL API Bridge` | Alamat server bridge | `http://1.2.3.4:8000` | `http://1.2.3.4:8000` *(sama)* |
| `Interval ping (detik)` | Seberapa sering kirim data ke server | `2` | `2` |

> **Penting:** `ID Akun Master`, `ID Akun Slave`, dan `URL API Bridge` **harus sama persis** di kedua EA.

---

### Group: Symbol & Lot

| Parameter | Keterangan | Contoh Master | Contoh Slave |
|-----------|-----------|--------------|-------------|
| `Symbol di akun Master` | Nama symbol yang dipakai Master | `XAUUSD` | `XAUUSD` *(sama)* |
| `Symbol di akun Slave` | Nama symbol yang dipakai Slave | `XAUUSDm` | `XAUUSDm` *(sama)* |
| `Lot Multiplier` | Pengali lot Slave terhadap Master | `10.0` | `10.0` *(sama)* |

> **Penting:** Ketiga nilai ini **harus sama persis** di kedua EA. Jika berbeda, EA Slave menampilkan peringatan dan menghentikan update.

---

### Group: Split Lot (Opsional)

| Parameter | Keterangan | Default |
|-----------|-----------|---------|
| `Split Lot (aktif/tidak)` | Aktifkan fitur split lot | `false` |
| `Ukuran lot per split` | Besar setiap potongan lot | `0.01` |

**Contoh:** Master buka 0.3 lot, Split Lot = 0.1 → Slave membuka 3 order × 0.1 lot.

---

### Group: Delay Eksekusi (Opsional)

| Parameter | Keterangan | Default |
|-----------|-----------|---------|
| `Delay eksekusi (pips)` | Slave menunggu harga bergerak X pips sebelum buka order | `0` |

**`0` = eksekusi instan** — Slave langsung buka order di harga pasar broker-nya sendiri. Perbedaan harga antar broker diabaikan sepenuhnya, sehingga ini adalah setting yang tepat jika Master dan Slave menggunakan broker berbeda.

Isi nilai `> 0` hanya jika ingin Slave menunggu harga bergerak sejumlah pips dari harga entry Master sebelum eksekusi. Contoh: `InpDelayPips = 20` artinya Slave baru eksekusi setelah harga bergerak 20 pips dari entry Master.

> **Rekomendasi untuk beda broker:** biarkan di `0`.

---

### Group: Close by Equity

| Parameter | Keterangan | Default |
|-----------|-----------|---------|
| `Target Equity` | Jika equity mencapai nilai ini, semua posisi ditutup otomatis | `0.0` |

`0.0` = fitur dinonaktifkan.

> **Perhatian:** Nilai target **harus lebih besar** dari equity saat ini. Jika salah isi, EA akan gagal start dan menampilkan peringatan.
>
> Nilai ini bersifat **lokal** — masing-masing akun bisa berbeda, tidak dikirim ke server.

---

### Group: Panel Monitor

| Parameter | Keterangan | Default |
|-----------|-----------|---------|
| `Posisi Panel` | Letak panel di chart | `Top Left` |

Pilihan: `Top Left`, `Top Right`, `Bottom Left`, `Bottom Right`.

---

### Contoh Payload Ping (Teknis)

Setiap interval ping, EA Master mengirim payload berikut ke `POST /ping-master`:

```json
{
  "master_id": "111111",
  "slave_id": "222222",
  "master_position": "BUY",
  "total_lot": 0.10,
  "symbol": "XAUUSD",
  "lot_multiplier": 10.0,
  "equity": 3250.00,
  "account_name": "John Doe",
  "broker": "Exness Technologies Ltd",
  "broker_server": "Exness-MT5Trial"
}
```

Slave mengirim payload serupa ke `POST /ping-slave` (tanpa `master_position` dan `lot_multiplier`).

- `account_name`, `broker`, `broker_server` — dikirim **otomatis** oleh EA (bukan input manual), diambil dari akun MT5 yang sedang login.
- `ip_address` — **tidak dikirim EA**; direkam otomatis server-side dari alamat IP request.
- EA versi lama tanpa field ini tetap diterima server (field bersifat opsional, default kosong).

---

## Tabel Lot Multiplier

Rumus: `Lot Multiplier = Contract Size Master ÷ Contract Size Slave`

| Master | Slave | Lot Multiplier | Penjelasan |
|--------|-------|:--------------:|-----------|
| Standard (100 oz) | Standard (100 oz) | **1.0** | Sama-sama standard |
| Micro (10 oz) | Micro (10 oz) | **1.0** | Sama-sama micro |
| **Standard** (100 oz) | **Micro** (10 oz) | **10.0** | Master 1 lot = Slave 10 lot |
| **Micro** (10 oz) | **Standard** (100 oz) | **0.1** | Master 10 lot = Slave 1 lot |

### Contoh Kalkulasi

**Master Standard → Slave Micro (Multiplier = 10.0)**
```
Master buka  : 0.10 lot XAUUSD  = 10 oz
Slave buka   : 0.10 × 10 = 1.00 lot XAUUSDm = 10 oz ✓
```

**Master Micro → Slave Standard (Multiplier = 0.1)**
```
Master buka  : 1.00 lot XAUUSDm = 10 oz
Slave buka   : 1.00 × 0.1 = 0.10 lot XAUUSD = 10 oz ✓
```

---

## Fitur-Fitur

### Copy Order Reverse (Otomatis)
Master membuka BUY → Slave otomatis membuka SELL dengan lot yang sudah disesuaikan multiplier.

### Info Akun Otomatis (account_name, broker, ip_address)
EA otomatis mengirim `account_name` (AccountInfoString(ACCOUNT_NAME)), `broker` (ACCOUNT_COMPANY), dan `broker_server` (ACCOUNT_SERVER) setiap ping. Tidak ada input manual — semua diambil otomatis dari MT5. IP address direkam otomatis di server dari sumber request (`request.client.host`). Server tetap backward compatible: EA versi lama yang belum mengirim field ini tetap jalan normal.

### Dashboard Web Monitor
Server menyajikan dashboard web di `http://IP:8000/` — ringkasan semua pair, status online, dan tombol Reset Cooldown. Detail di bagian [Dashboard Web Monitor](#dashboard-web-monitor).

### Guard AutoTrading di OnInit
EA memeriksa tombol AutoTrading saat dipasang. Jika masih off (merah), EA menampilkan Alert dan menolak jalan. Detail di bagian [Troubleshooting](#ea-gagal-start-auto-trading-off).

### Close by Equity
Jika equity salah satu akun mencapai `InpTargetEquity`, semua posisi dan pending order ditutup otomatis. Setelah trigger, pair dianggap selesai dan cooldown dimulai.

### Auto Close saat Lawan Stop Out
Jika akun lawan kena Stop Out, akun ini otomatis menutup semua posisi dan pending order. Setelah trigger, pair dianggap selesai dan cooldown dimulai.

- Hanya Stop Out yang memicu event ini — TP, SL, dan close manual tidak memicu
- Ada proteksi anti ping-pong: akun yang close karena event SO tidak mengirim event balik

### Symbol Mismatch Detection
Jika `InpMasterSymbol` di EA Slave tidak cocok dengan yang dilaporkan Master ke server, EA Slave menampilkan peringatan dan menghentikan update hingga diperbaiki.

### Panel Monitor Grafis
Panel solid menutupi chart, selalu tampil, menampilkan data real-time kedua akun dan progress bar Who's Winning.

---

## Siklus Hidup Pair

Setiap pasangan Master-Slave memiliki siklus yang jelas. Pair tidak bisa digunakan ulang sembarangan — ada mekanisme cooldown untuk mencegah konflik data antar sesi.

```
[AKTIF] ──── SO atau Equity Target ────► [SELESAI]
                                               │
                                        kirim /pair-finished
                                        EA berhenti semua aktivitas
                                        Panel: SESSION ENDED
                                               │
                                          [COOLDOWN]
                                        default: 7 hari
                                               │
                                        cooldown habis
                                               │
                                          [AKTIF] ← pair baru bisa dimulai
```

### Kapan Pair Dianggap Selesai

Pair selesai saat `CloseAllPositionsAndOrders()` dipanggil, yaitu ketika:
1. **Stop Out** — salah satu akun kena SO, lawan menerima event dan close semua posisi
2. **Equity Target** — salah satu akun mencapai `InpTargetEquity`

Saat pair selesai, server otomatis:
- Menutup session aktif dan mencatat waktu selesai
- Membatalkan semua pending order yang belum tereksekusi
- Menandai semua close events sebagai sudah dikonsumsi

### Cooldown

Setelah pair selesai, pasangan ID yang sama tidak bisa digunakan selama masa cooldown (default **7 hari**). Jika EA dipasang ulang dengan ID yang sama sebelum cooldown habis, panel menampilkan:

```
⏳ PAIR IN COOLDOWN
Available: 2026-12-12 10:30 UTC
Ganti ID atau tunggu.
```

Untuk memulai sesi baru sebelum cooldown habis, gunakan ID yang berbeda.

### Mengubah Durasi Cooldown

Cooldown bisa diubah per pair melalui API (untuk web monitoring):

```bash
PATCH http://SERVER:8000/pair-cooldown?master_id=111111&slave_id=222222&cooldown_days=3
```

Nilai `0` = tidak ada cooldown (pair bisa langsung digunakan ulang).

---

## Dashboard Monitor

Panel grafis tampil otomatis di chart. Semua data diperbarui setiap ping (default 2 detik).

### Tampilan Normal

```
● EA Monitor v2.0    Running  09:24:37
┌─────────────────────────────────────┐
│ MASTER (BUY)              ✓ Active  │
│ ID      : 111111                    │
│ Symbol  : XAUUSD                    │
│ Lot BUY : 0.10                      │
│ Equity  : 3250.00                   │
├─────────────────────────────────────┤
│ SLAVE (SELL)              ✓ Active  │
│ ID      : 222222                    │
│ Symbol  : XAUUSDm                   │
│ Lot SELL: 1.00                      │
│ Equity  : 2180.00                   │
├─────────────────────────────────────┤
│ 🏆 Who's Winning                    │
│ MASTER              SLAVE           │
│ 36.0%               64.0%           │
│ ████░░░░░░░░░░░░░░░░░░░░░░░░░       │
└─────────────────────────────────────┘
```

Bar Who's Winning: hijau = akun ini (role yang sedang running), biru = lawan.

### Tampilan Session Ended

```
⛔ SESSION ENDED
Stop Out Triggered
Cooldown: 7 hari
EA tidak aktif.
```

### Tampilan Cooldown

```
⏳ PAIR IN COOLDOWN
Available:
2026-12-12 10:30 UTC
Ganti ID atau tunggu.
```

---

## Dashboard Web Monitor

Selain panel di chart MT5 (Dashboard Monitor di atas), server bridge juga menyajikan dashboard web yang bisa dibuka dari browser mana pun.

### Menjalankan

Server dan dashboard berjalan dari proses yang sama:

```bash
uvicorn app:app --host 0.0.0.0 --port 8000
```

Lalu buka di browser: `http://YOUR_IP:8000/`

> **Catatan:** File `dashboard.html` harus berada di direktori yang sama dengan `app.py`.

### Fitur

- **Kartu ringkasan** — jumlah total pair, running, cooldown, dan finished
- **Tabel semua pair** — ID Master & Slave, nama akun (`account_name`), broker, broker server, IP address, symbol, lot, equity, waktu ping terakhir
- **Badge status** — `Running`, `Cooldown`, `Finished (SO)`, `Finished (Equity)`, plus badge online/offline per akun
- **Auto-refresh** — data diperbarui otomatis setiap 5 detik
- **Tombol Reset Cooldown** — mengatur ulang cooldown pair menjadi 0 hari langsung dari dashboard (memanggil `PATCH /pair-cooldown?cooldown_days=0`)

### Endpoint Dashboard

| Method | Endpoint | Fungsi |
|--------|----------|--------|
| `GET` | `/` | Menyajikan halaman `dashboard.html` (dark theme) |
| `GET` | `/dashboard-data` | JSON semua pair session: status (running/cooldown/finished_so/finished_equity), data lengkap Master & Slave, summary counts |
| `PATCH` | `/pair-cooldown` | Ubah cooldown pair (dipakai tombol Reset Cooldown, `cooldown_days=0`) |

Contoh response `GET /dashboard-data` (ringkas):

```json
{
  "pairs": [
    {
      "master_id": "111111",
      "slave_id": "222222",
      "status": "running",
      "master": {
        "account_name": "John Doe",
        "broker": "Exness Technologies Ltd",
        "broker_server": "Exness-MT5Trial",
        "ip_address": "1.2.3.4",
        "symbol": "XAUUSD",
        "total_lot": 0.10,
        "equity": 3250.00,
        "online": true
      },
      "slave": { "...": "..." }
    }
  ],
  "total": 1,
  "running": 1,
  "cooldown": 0,
  "finished": 0
}
```

### Reset Cooldown dari Dashboard

Klik tombol **Reset Cooldown** pada baris pair yang cooldown. Setara dengan:

```bash
PATCH http://SERVER:8000/pair-cooldown?master_id=111111&slave_id=222222&cooldown_days=0
```

Pair langsung bisa digunakan lagi setelah EA di-restart.

---

## Troubleshooting

### EA gagal start: "Symbol tidak ditemukan"
Pastikan nama symbol (`InpMasterSymbol` / `InpSlaveSymbol`) sama persis dengan yang ada di Market Watch broker Anda. Nama bisa berbeda antar broker, misalnya `XAUUSD`, `XAUUSDm`, `GOLD`, dll.

### EA gagal start: "Target Equity tidak boleh <= Equity saat ini"
Isi `InpTargetEquity` dengan nilai yang lebih besar dari equity akun saat ini, atau isi `0` untuk menonaktifkan fitur ini.

### EA gagal start: "AUTO TRADING OFF"
Saat EA dipasang, tombol **AutoTrading** di toolbar MT5 masih off (merah). EA menampilkan Alert `[SyncEA] AUTO TRADING OFF! Aktifkan tombol AutoTrading (merah) lalu pasang ulang EA.` dan menolak jalan (INIT_FAILED).

Solusi:
1. Nyalakan tombol AutoTrading (menjadi hijau)
2. Pasang ulang EA ke chart

> Guard ini mencegah situasi di mana EA tampak jalan tapi tidak bisa menutup posisi (misal saat close all) karena auto trading mati.

### Dashboard tidak tampil
- Pastikan server berjalan (`uvicorn app:app --host 0.0.0.0 --port 8000`)
- Pastikan `dashboard.html` ada di direktori yang sama dengan `app.py`
- Pastikan port 8000 terbuka di firewall VPS
- Buka `http://IP:8000/` (bukan `https://`) di browser

### Panel tampil "SYMBOL MISMATCH"
Nilai `InpMasterSymbol` di EA Slave tidak sama dengan yang dilaporkan Master. Samakan nilai tersebut di kedua EA lalu restart.

### Panel tampil "PAIR IN COOLDOWN"
Pair dengan ID ini baru saja selesai sesi sebelumnya dan masih dalam masa cooldown. Dua pilihan:
- Tunggu hingga tanggal yang tertera
- Gunakan ID Master/Slave yang berbeda untuk sesi baru

### Panel tampil "SESSION ENDED"
Pair sudah selesai (SO atau equity target tercapai). EA berhenti otomatis. Untuk sesi baru, tunggu cooldown habis atau gunakan ID berbeda.

### Panel tampil "ERROR! HTTP"
- Periksa server bridge sudah berjalan
- Pastikan URL sudah ditambahkan di whitelist WebRequest MT5
- Periksa koneksi internet VPS

### Slave tidak membuka order
- Pastikan `InpRole` di Slave diset ke `Slave (Receiver)`
- Pastikan ID Master dan Slave sama di kedua EA
- Cek tab **Experts** di MT5 untuk pesan error detail

### Lot Slave terlalu kecil atau ditolak broker
Cek minimum lot untuk symbol Slave di broker Anda. EA menyesuaikan otomatis ke nilai minimum broker, tapi jika hasil kalkulasi terlalu jauh dari minimum, order bisa ditolak.

### Pair sudah selesai tapi ingin langsung mulai ulang
Gunakan API untuk set cooldown ke 0:
```bash
PATCH http://SERVER:8000/pair-cooldown?master_id=111111&slave_id=222222&cooldown_days=0
```
Lalu restart EA. Pair akan langsung aktif kembali.
