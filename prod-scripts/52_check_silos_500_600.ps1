# 52_check_silos_500_600 (read only: reads the PLC and the Hercules databases, writes nothing to either)
# Paste into PowerShell on the server. Takes about 1-2 minutes (it scans the PLC's silo blocks).
# The Python inside is prod-scripts/52_check_silos_500_600.py.
& {
$prm = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\Fakieh_backend\Parameters' -ErrorAction SilentlyContinue
$py = $null; $backend = $null
if ($prm) { $py = $prm.Application; $backend = $prm.AppDirectory }
if ($env:FAKIEH_BACKEND_DIR) { $backend = $env:FAKIEH_BACKEND_DIR }
if (-not $backend -or -not (Test-Path (Join-Path $backend 'app.py'))) { $backend = 'C:\Users\Hercu\OneDrive\Desktop\main_code\fakieh_27aug\fakieh_27aug\Backend' }
if (-not (Test-Path (Join-Path $backend 'app.py'))) { Write-Host "STOP: cannot find the Backend folder ($backend)." -ForegroundColor Red; return }
if (-not $py -or -not (Test-Path $py) -or ((Split-Path $py -Leaf) -notmatch '^python')) { $py = (Get-Command python -ErrorAction SilentlyContinue).Source }
if (-not $py) { Write-Host 'STOP: cannot find python.exe.' -ForegroundColor Red; return }
if ($prm -and $prm.AppEnvironmentExtra) { foreach ($line in $prm.AppEnvironmentExtra) { if ($line -match '^([A-Za-z_][A-Za-z0-9_]*)=(.*)$') { Set-Item -Path ("env:" + $matches[1]) -Value $matches[2] } } }
Write-Host "Python: $py"; Write-Host "Backend: $backend"
$tmp = Join-Path $env:TEMP 'fakieh_silo_check.py'
$code = @'
"""Read-only check: are the 500 silos and the 600 silo materials in the PLC, and where?

Run from the Backend folder with the app's own Python (prod-scripts/52_check_silos_500_600.ps1 does it).
It only READS: the PLC (db_read) and the two Hercules databases (SELECT). Nothing is written anywhere.

What it answers
  1. Which silo numbers have a silo block in the PLC (DB2001-DB12000, 80 bytes, silo number at
     byte 16), counted by series. Are there 500s at all?
  2. Inside the blocks of a few known silos (401, 404, 801) and of every 5xx/6xx found: every
     readable S7 string, by byte offset. If 401 shows its material there, the layout is known and
     the same offsets give the 600s' material.
  3. The hand-off blocks DB1-DB7: where the 600s' material code (e.g. 102030002) appears, if at all.
  4. What Hercules has: silos in the DB1 map table, and the 500/600 rows in silo_status.

Exit code: 0 = the PLC answered and the check ran, 2 = could not reach the PLC (nothing concluded).
"""
from __future__ import annotations

import json
import os
import re
import struct
import sys
import time

FIRST_DB, LAST_DB = 2001, 12000
BLOCK_LEN = 80
LINK_WORDS = ("tcp", "connect", "socket", "timeout", "timed out", "winerror", "errno", "unreachable",
              "reset", "refused", "broken pipe", "stale", "recv", "send", "iso ", "not initialized",
              "job pending")
SAMPLE_SILOS = (401, 404, 801)


class LinkDown(Exception):
    pass


def is_link_error(exc: Exception) -> bool:
    if isinstance(exc, (OSError, TimeoutError, ConnectionError)):
        return True
    name = type(exc).__name__.lower()
    msg = str(exc).lower()
    return "connection" in name or "timeout" in name or any(w in msg for w in LINK_WORDS)


def plc_settings():
    conf = {"ip": "192.168.0.100", "rack": 0, "slot": 3}
    try:
        with open("config.json", encoding="utf-8") as f:
            conf.update(json.load(f).get("plc", {}))
    except Exception:
        pass
    return (os.getenv("PLC_IP", str(conf["ip"])), int(os.getenv("PLC_RACK", conf["rack"])),
            int(os.getenv("PLC_SLOT", conf["slot"])))


class Plc:
    def __init__(self, ip, rack, slot):
        import snap7
        self.args = (ip, rack, slot)
        self.snap7 = snap7
        self.cli = None
        self.reads = 0

    def _connect(self):
        self.cli = self.snap7.client.Client()
        self.cli.connect(*self.args)

    def read(self, db, start, size):
        """bytes, or None when the PLC says the block / range does not exist. LinkDown if it cannot be asked."""
        for attempt in (1, 2, 3):
            try:
                if self.cli is None:
                    self._connect()
                self.reads += 1
                return bytes(self.cli.db_read(db, start, size))
            except Exception as e:
                if not is_link_error(e):
                    return None
                self.cli = None
                time.sleep(0.5 * attempt)
        raise LinkDown(f"PLC read failed at DB{db}")


def parse_block(data):
    if data is None or len(data) < BLOCK_LEN:
        return None
    silo = struct.unpack(">h", data[16:18])[0]
    upper, lower, qty = (struct.unpack(">f", data[o:o + 4])[0] for o in (66, 70, 74))
    if not (100 <= silo <= 999):
        return None
    if any(v != v or v in (float("inf"), float("-inf")) for v in (upper, lower, qty)):
        return None
    if not (upper >= 100.0 and lower <= 0.0):
        return None
    return {"silo": silo, "upper": upper, "lower": lower, "qty": qty}


def s7_strings(data, lo=0, hi=None):
    """Every plausible S7 STRING (max-len byte, actual-len byte, text) fully inside data[lo:hi]."""
    hi = len(data) if hi is None else hi
    out = []
    for off in range(lo, hi - 2):
        max_len, act = data[off], data[off + 1]
        if not (2 <= max_len <= 64) or not (1 <= act <= max_len) or off + 2 + act > hi:
            continue
        text = data[off + 2:off + 2 + act]
        if all(32 <= b < 127 for b in text):
            out.append((off, max_len, text.decode("ascii")))
    return out


def main() -> int:
    ip, rack, slot = plc_settings()
    print(f"PLC {ip} rack {rack} slot {slot}  (read only)")
    try:
        plc = Plc(ip, rack, slot)
        plc.read(1, 0, 2)
    except LinkDown as e:
        print(f"COULD NOT REACH THE PLC: {e}. Nothing concluded.")
        return 2
    except Exception as e:
        print(f"COULD NOT START: {type(e).__name__}: {e}. Nothing concluded.")
        return 2

    # 1. every silo block in the PLC
    t0 = time.time()
    blocks, raw = {}, {}
    complete = True
    for db in range(FIRST_DB, LAST_DB + 1):
        try:
            data = plc.read(db, 0, BLOCK_LEN)
        except LinkDown:
            complete = False
            print(f"  link dropped at DB{db}: the scan below is PARTIAL")
            break
        blk = parse_block(data)
        if blk:
            blocks.setdefault(blk["silo"], []).append(db)
            raw[db] = data
    print(f"\n1. SILO BLOCKS IN THE PLC (DB{FIRST_DB}-DB{LAST_DB}, {time.time() - t0:.0f} s, "
          f"{'complete' if complete else 'PARTIAL'})")
    for series in range(100, 1000, 100):
        nums = sorted(s for s in blocks if series <= s < series + 100)
        shown = ", ".join(str(s) for s in nums[:25]) + (" ..." if len(nums) > 25 else "")
        print(f"   {series}s: {len(nums):3d}  {shown}")
    dup = {s: d for s, d in blocks.items() if len(d) > 1}
    if dup:
        print(f"   silos found in more than one block: {dup}")
    print(f"   500s found: {'YES' if any(500 <= s < 600 for s in blocks) else 'NO'}")

    # 2. strings inside the blocks
    print("\n2. TEXT INSIDE SILO BLOCKS (offset: text)  - a known silo first, to learn the layout")
    look = [s for s in SAMPLE_SILOS if s in blocks] + sorted(s for s in blocks if 500 <= s < 700)
    for s in look:
        db = blocks[s][0]
        found = s7_strings(raw[db], 0, 66)
        txt = "  ".join(f"@{o}[{m}] '{t}'" for o, m, t in found) or "(no text)"
        print(f"   silo {s} (DB{db}) qty {parse_block(raw[db])['qty']:.1f}: {txt}")
        if s in SAMPLE_SILOS[:1] or 600 <= s < 610:
            print(f"      bytes 0-65: {raw[db][:66].hex(' ')}")

    # 3. hand-off blocks DB1-DB7: where does a 600 material code appear?
    print("\n3. HAND-OFF BLOCKS DB1-DB7")
    for db in range(1, 8):
        buf = bytearray()
        try:
            # Big steps, then smaller ones, until the PLC says the block ends (at most 20,000 bytes).
            for size in (200, 50, 10, 1):
                while len(buf) < 20000:
                    part = plc.read(db, len(buf), size)
                    if part is None:
                        break
                    buf += part
        except LinkDown:
            print(f"   DB{db}: link dropped while reading")
            continue
        if not buf:
            print(f"   DB{db}: not present")
            continue
        hits = [m.start() for m in re.finditer(rb"1020[0-9]{5}", bytes(buf))]
        brs = [m.start() for m in re.finditer(rb"BR-(GR|ST|FN)", bytes(buf))]
        print(f"   DB{db}: {len(buf)} bytes, 9-digit feed codes at {hits[:12]}{' ...' if len(hits) > 12 else ''}, "
              f"BR-xx names at {brs[:12]}{' ...' if len(brs) > 12 else ''}")

    # 4. what Hercules has
    print("\n4. HERCULES DATABASES")
    try:
        import psycopg2
        user, pw = os.getenv("DB_USERNAME", "postgres"), os.getenv("DB_PASSWORD", "Hercules")
        host, port = os.getenv("DB_HOST", "localhost"), os.getenv("DB_PORT", "5432")
        with psycopg2.connect(host=host, port=port, user=user, password=pw, dbname="plc") as c:
            cur = c.cursor()
            cur.execute("SELECT DISTINCT silo_no FROM db1_map WHERE silo_no IS NOT NULL ORDER BY 1")
            nums = [int(r[0]) for r in cur.fetchall()]
            print(f"   DB1 map table covers {len(nums)} silos: {nums}")
        with psycopg2.connect(host=host, port=port, user=user, password=pw, dbname="Faikeh") as c:
            cur = c.cursor()
            cur.execute("SELECT silo_no, db_no, material_code, material_name, quantity_kg FROM silo_status "
                        "WHERE silo_no BETWEEN 500 AND 699 ORDER BY 1")
            rows = cur.fetchall()
            print(f"   silo_status rows 500-699: {len(rows)}")
            for r in rows:
                print(f"     {r}")
    except Exception as e:
        print(f"   could not read the Hercules databases: {type(e).__name__}: {e}")

    print(f"\nDone: {plc.reads} PLC reads, nothing written.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
'@
Set-Content -Path $tmp -Value $code -Encoding UTF8
$dir = 'C:\ProgramData\FakiehHercules\checks'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$out = Join-Path $dir ('silo_check_' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')
$ErrorActionPreference = 'Continue'
Push-Location $backend
$rc = 2
try { & $py $tmp 2>&1 | ForEach-Object { "$_" } | Tee-Object -FilePath $out; $rc = $LASTEXITCODE } finally { Pop-Location; Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
Write-Host ""
Write-Host "Saved to $out  (exit code $($rc): 0 = checked, 2 = could not reach the PLC)" -ForegroundColor Green
}

