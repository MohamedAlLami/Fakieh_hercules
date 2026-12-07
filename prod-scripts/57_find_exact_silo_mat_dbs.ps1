# 57_find_exact_silo_mat_dbs (100% READ-ONLY: full custom-DB + BATCH header scan across DB2001-DB11400)
# Paste into PowerShell on the Fakieh production server (or run via clipboard). Takes ~60-90 s.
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
$tmp = Join-Path $env:TEMP 'fakieh_silo_57_exact.py'
$code = @'
"""100% read-only full custom-DB and BATCH-unit header scan across DB2001..11400."""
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
from collections import Counter

LINK_WORDS = (
    "tcp", "connect", "socket", "timeout", "timed out", "winerror", "errno",
    "unreachable", "reset", "refused", "broken pipe", "stale", "recv", "send",
    "iso ", "not initialized", "job pending",
)
SKIP_SIZES = {4, 8, 12, 24, 42, 80, 20942, 21562, 37762, 61172}
CUSTOM_FAMS = {"", "Dosage", "RFID"}
SEED_KW = (
    "BR-GR", "BR-ST", "BR-FN", "LY-ST", "LY-GR", "LY-PL", "LY-PR", "CM-BR",
    "MAIZE", "SOYA", "METHIONINE", "SALT", "LIMESTONE", "SOYA OIL",
)
RE_MAT = re.compile(
    r"1020\d{5}|BR-(?:GR|ST|FN)|LY-(?:ST|GR|PL|PR)|CM-BR|MAIZE|SOYA|METHIONINE|SALT|LIMESTONE|SOYA OIL",
    re.I,
)
RE_BIN_TANK = re.compile(r"BIN\d{3}|SILO|TANK|LIQ|\bOIL\b|(?<!\d)(?:50[1-5]|60[1-5])(?!\d)", re.I)
RE_BATCH_PRIO = re.compile(r"50[1-5]|60[1-5]|OIL|LIQ|TANK|PRESS", re.I)
RE_500 = re.compile(r"(?<!\d)50[1-5](?!\d)")
RE_600 = re.compile(r"(?<!\d)60[1-5](?!\d)")
RE_RAW_ASCII = re.compile(rb"[A-Za-z0-9][A-Za-z0-9 _./-]{2,}")
SOFT_CAP_SEC = 180.0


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
    return (
        os.getenv("PLC_IP", str(conf["ip"])),
        int(os.getenv("PLC_RACK", conf["rack"])),
        int(os.getenv("PLC_SLOT", conf["slot"])),
    )


def _decode(val) -> str:
    if isinstance(val, (bytes, bytearray)):
        return bytes(val).split(b"\x00", 1)[0].decode("latin-1", errors="replace").strip()
    return str(val or "").strip()


class Plc:
    def __init__(self, ip: str, rack: int, slot: int):
        import snap7
        for lname in ("snap7", "snap7.common", "snap7.client"):
            lg = logging.getLogger(lname)
            lg.disabled = True
            lg.propagate = False
        self.snap7 = snap7
        self.args = (ip, rack, slot)
        self.cli = None
        self.reads = 0

    def _connect(self):
        self.cli = self.snap7.client.Client()
        self.cli.connect(*self.args)

    def _call(self, fn_name: str, *args, none_on_nonlink: bool = True):
        for attempt in (1, 2, 3):
            try:
                if self.cli is None:
                    self._connect()
                if fn_name == "db_read":
                    self.reads += 1
                res = getattr(self.cli, fn_name)(*args)
                return bytes(res) if fn_name == "db_read" else res
            except Exception as exc:
                if not is_link_error(exc):
                    if none_on_nonlink:
                        return None
                    raise
                self.cli = None
                time.sleep(0.35 * attempt)
        raise LinkDown(f"PLC link lost during {fn_name}{args[:1]}")

    def read(self, db: int, start: int, size: int):
        return self._call("db_read", db, start, size)

    def read_cap(self, db: int, limit: int):
        buf = bytearray()
        pos = 0
        while pos < limit:
            step = min(200, limit - pos)
            part = self.read(db, pos, step)
            if part is None:
                break
            buf += part
            pos += step
        if len(buf) == limit:
            return bytes(buf)
        for step in (50, 10, 1):
            while len(buf) < limit:
                k = min(step, limit - len(buf))
                part = self.read(db, len(buf), k)
                if part is None:
                    break
                buf += part
        return bytes(buf)

    def detect_db_type(self):
        cands = []
        for mname in ("type", "types"):
            mod = getattr(self.snap7, mname, None)
            blk = getattr(mod, "Block", None) if mod is not None else None
            if blk is not None and hasattr(blk, "DB"):
                cands.append(blk.DB)
        for c in ("DB", 0x41):
            if c not in cands:
                cands.append(c)
        for c in cands:
            try:
                if self._call("get_block_info", c, 1, none_on_nonlink=False) is not None:
                    return c
            except LinkDown:
                raise
            except Exception:
                pass
        return None

    def block_info(self, db_type, db: int):
        if db_type is None:
            return None
        info = self._call("get_block_info", db_type, db)
        if info is None:
            return None
        return {
            "size": int(getattr(info, "MC7Size", getattr(info, "LoadSize", 0)) or 0),
            "family": _decode(getattr(info, "Family", "")),
            "header": _decode(getattr(info, "Header", "")),
        }


def s7_strings(data: bytes, lo: int = 0, hi: int | None = None):
    hi = len(data) if hi is None else min(len(data), hi)
    out = []
    off = max(0, lo)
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


def raw_ascii_hits(data: bytes):
    return [(m.start(), m.group(0).decode("ascii", errors="replace").strip()) for m in RE_RAW_ASCII.finditer(data)]


def load_known_silos() -> set[int]:
    try:
        with open("silo_block_map.json", encoding="utf-8") as f:
            return {int(k) for k in json.load(f).get("map", {})}
    except Exception:
        s = set(range(101, 116)) | set(range(201, 204)) | set(range(301, 323))
        s.discard(313)
        return s | set(range(401, 409)) | set(range(601, 606)) | set(range(801, 849)) | set(range(901, 931))


def load_live_codes(plc: Plc) -> set[str]:
    codes = set()
    for db, lim in ((1, 2256), (2, 2778), (3, 624)):
        d = plc.read_cap(db, lim)
        for _, ml, t in s7_strings(d):
            s = t.strip().upper()
            if ml <= 18 and 3 <= len(s) <= 12 and s.isalnum() and any(c.isdigit() for c in s) and s not in {"NONE", "000"}:
                codes.add(s)
    return codes


def main() -> int:
    t0 = time.time()
    ip, rack, slot = plc_settings()
    print(f"PLC {ip} rack {rack} slot {slot}  (100% READ-ONLY)")
    try:
        plc = Plc(ip, rack, slot)
        plc.read(1, 0, 2)
    except Exception as exc:
        print(f"COULD NOT REACH PLC: {type(exc).__name__}: {exc}")
        return 2
    db_type = plc.detect_db_type()
    live_codes = load_live_codes(plc)
    print(f"snap7={getattr(plc.snap7, '__version__', '?')} db_type={db_type!r} live_codes={len(live_codes)}")

    # 1. Full metadata census (DB2001..11400) + remaining size==80 blocks (2001..6999)
    print("\n1. FULL METADATA CENSUS (DB2001..DB11400) & LOWER SIZE-80 CHECK")
    meta: dict[int, dict] = {}
    for db in range(2001, 11401):
        inf = plc.block_info(db_type, db)
        if inf:
            meta[db] = inf
        if (db - 2001) % 2500 == 2499:
            print(f"   ... metadata up to DB{db}: {len(meta)} found ({time.time() - t0:.1f}s)")
    fam_counts = Counter(m["family"] for m in meta.values())
    scale_dbs = sorted(d for d, m in meta.items() if m["size"] == 37762)
    custom_all = [d for d, m in meta.items() if m["family"] in CUSTOM_FAMS and m["size"] not in SKIP_SIZES]
    cust_sizes = Counter(meta[d]["size"] for d in custom_all)
    print(f"   Total DB2001..11400: {len(meta)} in {time.time() - t0:.1f}s")
    print(f"   Families: {fam_counts.most_common()}")
    print(f"   37762-B dosing-scale DBs ({len(scale_dbs)}): {scale_dbs}")
    print(f"   Top custom sizes (excl standard/skip): {cust_sizes.most_common(25)}")

    known_silos = load_known_silos()
    low_80 = [d for d, m in sorted(meta.items()) if d < 7000 and m["size"] == 80]
    hit_500 = []
    unmapped = []
    for db in low_80:
        d = plc.read(db, 0, 80)
        if not d or len(d) < 78:
            continue
        i16 = {o: struct.unpack(">h", d[o:o + 2])[0] for o in (8, 14, 16)}
        up, lo, q = (struct.unpack(">f", d[o:o + 4])[0] for o in (66, 70, 74))
        s16 = i16[16]
        if any(500 <= v <= 599 for v in i16.values()):
            hit_500.append((db, i16, round(up, 1), round(lo, 1), round(q, 1)))
        elif 100 <= s16 <= 999 and s16 not in known_silos:
            unmapped.append((db, s16, round(up, 1), round(lo, 1), round(q, 1)))
    print(f"   Lower size-80 checked (2001..6999): {len(low_80)}; 500-series={hit_500}; unmapped_100..999={unmapped[:25]}")

    # 2. ALL BATCH (61172 B) headers (0..380)
    batch_dbs = sorted(d for d, m in meta.items() if m["family"] == "BATCH" or m["size"] == 61172)
    print(f"\n2. ALL BATCH UNIT HEADERS ({len(batch_dbs)} DBs, bytes 0..380)")
    batch_rows = []
    for db in batch_dbs:
        d = plc.read_cap(db, min(meta[db]["size"], 380))
        sdict = {o: t for o, _, t in s7_strings(d, 0, len(d))}
        unit = sdict.get(2, "")
        batch = sdict.get(32, "")
        prod = sdict.get(134, "") or sdict.get(202, "")
        code = sdict.get(244, "") or sdict.get(356, "")
        extra = "" if (unit or batch or prod or code) else f" other={list(sdict.items())[:4]}"
        comb = f"{unit} {batch} {prod} {code}"
        prio = 0 if RE_BATCH_PRIO.search(comb) else 1
        batch_rows.append((prio, db, f"DB{db:<5d}: unit={unit!r} batch={batch!r} prod={prod!r} code={code!r}{extra}"))
    batch_rows.sort(key=lambda x: (x[0], x[1]))
    for _, _, line in batch_rows:
        print(f"   {line}")

    # 3. ALL 37762-B Dosing-Scale Tables (first 20 x 90B slots)
    print(f"\n3. ALL DOSING-SCALE BIN TABLES (size=37762, {len(scale_dbs)} DBs, bytes 0..1800)")
    for db in scale_dbs:
        d = plc.read_cap(db, 1800)
        slots = []
        for idx in range(20):
            sl = d[idx * 90:(idx + 1) * 90]
            if len(sl) < 90:
                break
            sd = {o: t for o, _, t in s7_strings(sl)}
            if not sd:
                continue
            if 0 in sd or 18 in sd or 44 in sd:
                slots.append(f"s{idx}:({sd.get(0,'')},{sd.get(18,'')},{sd.get(44,'')})")
            else:
                slots.append(f"s{idx}:{list(sd.items())[:3]}")
        print(f"   DB{db}: {'; '.join(slots)}")

    # 4. ALL remaining custom DBs
    print(f"\n4. ALL REMAINING CUSTOM DBs (count={len(custom_all)}, in {time.time() - t0:.1f}s)")
    custom_ge1k = sorted((d for d in custom_all if meta[d]["size"] >= 1000), key=lambda d: (-meta[d]["size"], d))
    print(f"   Custom DBs >= 1000 B ({len(custom_ge1k)}): {[(d, meta[d]['size'], meta[d]['family'], meta[d]['header']) for d in custom_ge1k]}")

    def cust_prio(db: int):
        m = meta[db]
        f = m["family"]
        sz = m["size"]
        if f == "" and sz >= 500:
            return (0, -sz, db)
        if f == "" and sz >= 100:
            return (1, -sz, db)
        if f in ("Dosage", "RFID"):
            return (2, -sz, db)
        return (3, -sz, db)

    work = sorted(custom_all, key=cust_prio)
    dosage_samples = []
    hits = []
    scanned = 0
    stopped = None
    target_56 = set(range(501, 506)) | set(range(601, 606))

    for db in work:
        if time.time() - t0 > SOFT_CAP_SEC:
            stopped = db
            break
        m = meta[db]
        data = plc.read_cap(db, min(m["size"], 16384))
        scanned += 1
        strs = [(o, t) for o, _, t in s7_strings(data)]
        if m["family"] == "Dosage" and len(dosage_samples) < 2:
            raw_d = [x for _, x in raw_ascii_hits(data) if len(x) >= 3][:10]
            dosage_samples.append((db, len(data), strs[:12], raw_d))

        raw_h = [x for x in raw_ascii_hits(data)]
        s7_mat = [(o, t) for o, t in strs if RE_MAT.search(t) or t.strip().upper() in live_codes]
        s7_bt = [(o, t) for o, t in strs if RE_BIN_TANK.search(t)]
        raw_mat = [(o, x) for o, x in raw_h if RE_MAT.search(x)]
        raw_bt = [(o, x) for o, x in raw_h if RE_BIN_TANK.search(x)]
        ints_56 = sorted({
            struct.unpack(">h", data[o:o + 2])[0]
            for o in range(0, len(data) - 1, 2)
            if struct.unpack(">h", data[o:o + 2])[0] in target_56
        })
        txt_all = " ".join([t for _, t in strs] + [x for _, x in raw_h])
        has_500 = any(501 <= v <= 505 for v in ints_56) or bool(RE_500.search(txt_all))
        has_600 = any(601 <= v <= 605 for v in ints_56) or bool(RE_600.search(txt_all))
        has_bin_oil = bool(s7_bt or raw_bt)
        distinct_mats = {t.strip().upper() for _, t in s7_mat} | {x.strip().upper() for _, x in raw_mat}

        if has_500 or has_600 or has_bin_oil or len(distinct_mats) >= 1:
            rank = (
                0 if (has_500 or has_600 or has_bin_oil) else (1 if len(distinct_mats) >= 2 else 2),
                -(len(s7_bt) + len(s7_mat) + len(raw_mat)),
                -len(data),
                db,
            )
            hits.append((
                rank, db, len(data), m["family"],
                (has_500, has_600, has_bin_oil, len(distinct_mats)),
                ints_56[:8],
                list(dict.fromkeys(s7_bt + s7_mat))[:10],
                list(dict.fromkeys(raw_bt + raw_mat))[:6],
            ))

    print(f"   Custom scan: {scanned}/{len(work)} DBs ({time.time() - t0:.1f}s)" + (f" (STOPPED at DB{stopped})" if stopped else " (COMPLETE)"))
    print(f"   First 2 Dosage samples:")
    for db, ln, strs, raw_d in dosage_samples:
        print(f"     DB{db} len={ln} s7={strs} raw={raw_d}")

    hits.sort(key=lambda x: x[0])
    print(f"   Custom hit DBs ({len(hits)} total, showing top 60):")
    for _, db, ln, fam, flags, i56, s_samp, r_samp in hits[:60]:
        h5, h6, hbo, nmat = flags
        print(f"     DB{db} len={ln} fam={fam!r} flags(500={h5},600={h6},BIN={hbo},mats={nmat}) int56={i56}")
        print(f"       s7={s_samp} raw={r_samp}")

    print(f"\nDone: {plc.reads} PLC reads in {time.time() - t0:.1f}s (100% read-only, nothing written).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
'@
[IO.File]::WriteAllText($tmp, $code, (New-Object Text.UTF8Encoding($false)))
$dir = 'C:\ProgramData\FakiehHercules\checks'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$out = Join-Path $dir ('silo_57_exact_' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')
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

