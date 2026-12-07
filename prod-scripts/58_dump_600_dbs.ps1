# 58_dump_600_dbs (100% READ-ONLY: full 606B decode of DB2510/2515/3504, 17 custom DBs, Materials check; ~3 s)
# Paste into PowerShell on the Fakieh production server (or run via clipboard).
& {
$prm = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\Fakieh_backend\Parameters' -ErrorAction SilentlyContinue
$py = $null; $backend = $null
if ($prm) { $py = $prm.Application; $backend = $prm.AppDirectory }
if ($env:FAKIEH_BACKEND_DIR) { $backend = $env:FAKIEH_BACKEND_DIR }
if (-not $backend -or -not (Test-Path (Join-Path $backend 'app.py'))) { $backend = 'C:\Users\Hercu\OneDrive\Desktop\main_code\fakieh_27aug\fakieh_27aug\Backend' }
if (-not (Test-Path (Join-Path $backend 'app.py'))) { Write-Host "STOP: cannot find Backend folder ($backend)." -ForegroundColor Red; return }
if (-not $py -or -not (Test-Path $py) -or ((Split-Path $py -Leaf) -notmatch '^python')) { $py = (Get-Command python -ErrorAction SilentlyContinue).Source }
if (-not $py) { Write-Host 'STOP: cannot find python.exe.' -ForegroundColor Red; return }
if ($prm -and $prm.AppEnvironmentExtra) { foreach ($line in $prm.AppEnvironmentExtra) { if ($line -match '^([A-Za-z_][A-Za-z0-9_]*)=(.*)$') { Set-Item -Path ("env:" + $matches[1]) -Value $matches[2] } } }
Write-Host "Python: $py"; Write-Host "Backend: $backend"
$tmp = Join-Path $env:TEMP 'fakieh_silo_58_dump.py'
$code = @'
"""100% read-only full decode of DB2510/2515/3504, 17 large custom DBs, and material resolution."""
from __future__ import annotations

import logging
logging.disable(logging.CRITICAL)

import json
import math
import os
import re
import struct
import sys
import time
import xml.etree.ElementTree as ET

CUSTOM_17 = [6200, 6201, 2376, 6279, 6571, 6574, 6576, 6578, 6581, 6584, 5332, 9946, 9979, 10122, 10160, 10186, 6782]
CODES_CHECK = ("102030001", "102030002", "102030003", "102030006", "12", "31", "74", "111", "130", "144")
RE_MATCH = re.compile(r"1020\d{5}|BR-|LY-|CM-|MAIZE|SOYA|60[1-5]|BIN\d{3}", re.I)


def plc_settings():
    conf = {"ip": "192.168.0.100", "rack": 0, "slot": 3}
    try:
        with open("config.json", encoding="utf-8") as f:
            conf.update(json.load(f).get("plc", {}))
    except Exception:
        pass
    return (
        os.getenv("PLC_IP", str(conf["ip"])),
        int(os.getenv("PLC_RACK", conf["rack"])),
        int(os.getenv("PLC_SLOT", conf["slot"])),
    )


def connect_plc(ip: str, rack: int, slot: int):
    import snap7
    for lname in ("snap7", "snap7.common", "snap7.client"):
        lg = logging.getLogger(lname)
        lg.disabled = True
        lg.propagate = False
    cli = snap7.client.Client()
    cli.connect(ip, rack, slot)
    return cli


def read_all(cli, db: int, limit: int = 20000) -> bytes:
    buf = bytearray()
    for step in (200, 50, 10, 1):
        while len(buf) < limit:
            k = min(step, limit - len(buf))
            try:
                buf += bytes(cli.db_read(db, len(buf), k))
            except Exception:
                break
    return bytes(buf)


def s7_strings(data: bytes):
    out = []
    off = 0
    hi = len(data)
    while off < hi - 2:
        ml, al = data[off], data[off + 1]
        if 2 <= ml <= 64 and 1 <= al <= ml and off + 2 + al <= hi:
            raw = data[off + 2:off + 2 + al]
            if all(32 <= b < 127 for b in raw):
                out.append((off, ml, raw.decode("ascii")))
                off += 2 + ml
                continue
        off += 1
    return out


def main() -> int:
    t0 = time.time()
    ip, rack, slot = plc_settings()
    print(f"PLC {ip} rack {rack} slot {slot}  (100% READ-ONLY)")
    try:
        cli = connect_plc(ip, rack, slot)
        cli.db_read(1, 0, 2)
    except Exception as exc:
        print(f"COULD NOT REACH PLC: {type(exc).__name__}: {exc}")
        return 2

    # 1. Full decode of DB2510, DB2515, DB3504 (606 bytes each)
    print("\n1. FULL DECODE OF DB2510, DB2515, DB3504")
    dumps = {}
    for db in (2510, 2515, 3504):
        d = read_all(cli, db, 1024)
        dumps[db] = d
        strs = s7_strings(d)
        ints = [(o, struct.unpack(">h", d[o:o + 2])[0]) for o in range(0, len(d) - 1, 2) if 100 <= struct.unpack(">h", d[o:o + 2])[0] <= 999]
        reals = [
            (o, round(v, 3))
            for o in range(0, len(d) - 3, 2)
            for v in (struct.unpack(">f", d[o:o + 4])[0],)
            if math.isfinite(v) and 0.001 <= abs(v) <= 1e8
        ]
        print(f"   DB{db} len={len(d)}")
        print(f"     s7_strs ({len(strs)}): {strs}")
        print(f"     ints_100..999 ({len(ints)}): {ints}")
        print(f"     nonzero_reals ({len(reals)}): {reals[:30]}")

    d0 = dumps.get(2510, b"")
    if d0:
        print("   DB2510 full hex:")
        for off in range(0, len(d0), 32):
            print(f"     {off:03d}: {d0[off:off + 32].hex(' ')}")
        diffs = []
        for o in range(len(d0)):
            b1 = d0[o]
            b2 = dumps[2515][o] if o < len(dumps.get(2515, b"")) else None
            b3 = dumps[3504][o] if o < len(dumps.get(3504, b"")) else None
            if len({b1, b2, b3}) > 1:
                diffs.append((o, b1, b2, b3))
        print(f"   Byte diffs (off, 2510, 2515, 3504) ({len(diffs)} total): {diffs[:60]}")

    # 2. Inspect 17 large family=='' custom DBs
    print("\n2. 17 LARGE CUSTOM DBs (family='')")
    for db in CUSTOM_17:
        d = read_all(cli, db, 20000)
        strs = [(o, t) for o, _, t in s7_strings(d)]
        hits = [(o, t) for o, t in strs if RE_MATCH.search(t)]
        print(f"   DB{db:<5d} len={len(d):<5d} strs={len(strs):<4d} first12={strs[:12]}")
        if hits:
            print(f"     matches={hits[:12]}")

    # 3. Materials.xml / material_master + silo_block_map.json
    print("\n3. HERCULES MATERIAL LOOKUP & SILO BLOCK MAP")
    xml_p = os.getenv("MATERIALS_XML_PATH") or r"C:\ProgramData\FakiehHercules\Materials.xml"
    if os.path.exists(xml_p):
        try:
            root = ET.parse(xml_p).getroot()
            by_code = {(el.get("Code") or "").strip(): (el.get("Name") or "").strip() for el in root.iter("Material")}
            found_xml = {c: by_code.get(c) for c in ("102030001", "102030002", "102030003", "102030006")}
            print(f"   Materials.xml ({xml_p}): {len(by_code)} entries; 600s_codes={found_xml}")
        except Exception as exc:
            print(f"   Materials.xml error: {exc}")
    else:
        print(f"   Materials.xml missing at {xml_p}")

    try:
        import psycopg2
        with psycopg2.connect(
            host=os.getenv("DB_HOST", "localhost"),
            port=os.getenv("DB_PORT", "5432"),
            user=os.getenv("DB_USERNAME", "postgres"),
            password=os.getenv("DB_PASSWORD", "Hercules"),
            dbname="Faikeh",
        ) as conn:
            cur = conn.cursor()
            cur.execute("SELECT COUNT(*), COUNT(*) FILTER (WHERE active) FROM public.material_master")
            tot, act = cur.fetchone()
            cur.execute(
                "SELECT code, name, active FROM public.material_master WHERE code = ANY(%s) ORDER BY code",
                (list(CODES_CHECK),),
            )
            print(f"   material_master: total={tot} active={act} sample={cur.fetchall()}")
    except Exception as exc:
        print(f"   material_master query skipped/error: {type(exc).__name__}: {exc}")

    try:
        with open("silo_block_map.json", encoding="utf-8") as f:
            mp = {int(k): v for k, v in json.load(f).get("map", {}).items()}
        has_400 = [s for s in range(401, 409) if s in mp]
        has_600 = {s: mp.get(s) for s in range(601, 606)}
        print(f"   silo_block_map.json: {len(mp)} keys; 401-408_in_map={has_400}; 601-605={has_600}")
    except Exception as exc:
        print(f"   silo_block_map.json error: {exc}")

    print(f"\nDone in {time.time() - t0:.1f}s (100% read-only, nothing written).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
'@
[IO.File]::WriteAllText($tmp, $code, (New-Object Text.UTF8Encoding($false)))
$dir = 'C:\ProgramData\FakiehHercules\checks'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$out = Join-Path $dir ('silo_58_dump_' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')
$lines = New-Object System.Collections.Generic.List[string]
$ErrorActionPreference = 'Continue'
Push-Location $backend
$rc = 2
try {
  & $py -u $tmp 2>&1 | ForEach-Object { $s = "$_"; $lines.Add($s); Write-Host $s }
  $rc = $LASTEXITCODE
} finally {
  Pop-Location
  Remove-Item $tmp -Force -ErrorAction SilentlyContinue
}
[IO.File]::WriteAllLines($out, $lines, (New-Object Text.UTF8Encoding($false)))
$clip = ''
try { Set-Clipboard -Value ($lines -join "`r`n"); $clip = ' (also copied to clipboard)' } catch {}
Write-Host ""
Write-Host "Saved to $out$clip  (exit code $($rc): 0 = checked, 2 = PLC unreachable)" -ForegroundColor Green
}

