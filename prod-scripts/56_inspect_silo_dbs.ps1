# 56_inspect_silo_dbs (100% READ-ONLY: surgical decode of DB8502, DB2391, DB8, DB4571 and DB7000-11400)
# Paste into PowerShell on the Fakieh production server (or run via clipboard). Takes ~45-60 s.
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
$tmp = Join-Path $env:TEMP 'fakieh_silo_56_inspect.py'
$code = @'
"""100% read-only surgical decode of DB8, DB8502, DB2391, DB4571 and upper PLC DB7000..11400."""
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
RE_SERIES = re.compile(r"(?<!\d)([1-9]\d{2})(?!\d)")
RE_INTEREST = re.compile(
    r"BIN\d{3}|(?<!\d)(?:50[1-5]|60[1-5]|9[0-2]\d|930)(?!\d)|Soya Oil|BR-(?:GR|ST|FN)|MAIZE|SOYA",
    re.I,
)
RE_OIL_HINT = re.compile(r"OIL|LIQ|TANK|(?<!\d)(?:210|50[1-5])(?!\d)", re.I)
RE_RAW_ASCII = re.compile(rb"[A-Za-z0-9][A-Za-z0-9 _./-]{2,}")
SOFT_CAP_SEC = 150.0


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

    def read_exact_or_step(self, db: int, size_hint: int | None = None, limit: int = 65536):
        buf = bytearray()
        if size_hint and 0 < size_hint <= limit:
            pos = 0
            while pos < size_hint:
                step = min(200, size_hint - pos)
                part = self.read(db, pos, step)
                if part is None:
                    break
                buf += part
                pos += step
            if len(buf) == size_hint:
                return bytes(buf)
        for step in (200, 50, 10, 1):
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


def nonzero_ints_reals(slot: bytes):
    ints = []
    for o in range(0, len(slot) - 1, 2):
        v = struct.unpack(">h", slot[o:o + 2])[0]
        if v != 0:
            ints.append((o, v))
    reals = []
    for o in range(0, len(slot) - 3, 2):
        v = struct.unpack(">f", slot[o:o + 4])[0]
        if math.isfinite(v) and 0.001 <= abs(v) <= 1e8:
            reals.append((o, round(v, 2)))
    return ints, reals


def load_known_silos() -> set[int]:
    try:
        with open("silo_block_map.json", encoding="utf-8") as f:
            return {int(k) for k in json.load(f).get("map", {})}
    except Exception:
        s = set(range(101, 116)) | set(range(201, 204)) | set(range(301, 323))
        s.discard(313)
        return s | set(range(401, 409)) | set(range(601, 606)) | set(range(801, 849)) | set(range(901, 931))


def read_live_ref(plc: Plc):
    samples = []
    db1 = plc.read_exact_or_step(1, limit=4096)
    db2 = plc.read_exact_or_step(2, limit=4096)
    db3 = plc.read_exact_or_step(3, limit=2048)
    for silo, off_c, off_n in ((401, 28, 46), (404, 184, 202)):
        c = dict((o, t) for o, _, t in s7_strings(db3, off_c, off_c + 20)).get(off_c, "")
        n = dict((o, t) for o, _, t in s7_strings(db3, off_n, off_n + 36)).get(off_n, "")
        samples.append((silo, c, n))
    for silo in (801, 802):
        oc = 90 + (silo - 801) * 52
        c = dict((o, t) for o, _, t in s7_strings(db2, oc, oc + 20)).get(oc, "")
        n = dict((o, t) for o, _, t in s7_strings(db2, oc + 18, oc + 52)).get(oc + 18, "")
        samples.append((silo, c, n))
    db1_strs = [(o, t) for o, _, t in s7_strings(db1)[:12]]
    return samples, db1_strs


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
    print(f"snap7={getattr(plc.snap7, '__version__', '?')} db_type={db_type!r}")

    # 1. DB8 + DB1/2/3 live reference
    print("\n1. DB8 & LIVE DB1/DB2/DB3 REFERENCE")
    inf8 = plc.block_info(db_type, 8)
    d8 = plc.read_exact_or_step(8, inf8["size"] if inf8 else None, limit=4096)
    print(f"   DB8 info={inf8} actual_len={len(d8)}")
    if d8:
        print(f"   DB8 hex[0:128]: {d8[:128].hex(' ')}")
        print(f"   DB8 s7_strs: {[(o, t) for o, _, t in s7_strings(d8)[:20]]}")
        print(f"   DB8 raw_ascii: {raw_ascii_hits(d8)[:20]}")
    samples, db1_strs = read_live_ref(plc)
    print(f"   Live ref DB2/DB3: {samples}")
    print(f"   Live DB1 first strings: {db1_strs}")

    # 2. Full decode of DB8502
    print("\n2. FULL DECODE OF DB8502 (90-byte records)")
    inf8502 = plc.block_info(db_type, 8502)
    d8502 = plc.read_exact_or_step(8502, inf8502["size"] if inf8502 else None, limit=65536)
    print(f"   DB8502 info={inf8502} read_len={len(d8502)} (slots={len(d8502) // 90}, rem={len(d8502) % 90})")
    for idx in (0, 1):
        sl = d8502[idx * 90:(idx + 1) * 90]
        if sl:
            ints, reals = nonzero_ints_reals(sl)
            print(f"   Slot {idx} raw[0:90]: {sl.hex(' ')}")
            print(f"     strs={[(o, ml, t) for o, ml, t in s7_strings(sl)]} ints={ints[:10]} reals={reals[:8]}")

    series_counts: Counter[str] = Counter()
    rows_569 = []
    sample_other = []
    oil_hits = []
    for base in range(0, len(d8502), 90):
        sl = d8502[base:base + 90]
        strs = [(o, t) for o, _, t in s7_strings(sl)]
        joined = " ".join(t for _, t in strs)
        nums = [int(x) for x in RE_SERIES.findall(joined)]
        ints, reals = nonzero_ints_reals(sl)
        ser = "other"
        target_hit = False
        for n in nums:
            if 100 <= n <= 999:
                ser = f"{(n // 100) * 100}s"
                if (500 <= n <= 599) or (600 <= n <= 699) or (900 <= n <= 930):
                    target_hit = True
                break
        if any((500 <= v <= 599) or (600 <= v <= 699) or (900 <= v <= 930) for _, v in ints):
            target_hit = True
        series_counts[ser] += 1
        rec = (base // 90, base, strs, ints[:8], reals[:6])
        if target_hit:
            rows_569.append(rec)
        elif strs and ser in ("100s", "200s", "300s", "400s", "800s") and len(sample_other) < 8:
            sample_other.append(rec)
        if RE_OIL_HINT.search(joined) and len(oil_hits) < 20:
            oil_hits.append(rec)
    print(f"   Series counts across 90-byte slots: {dict(sorted(series_counts.items()))}")
    print(f"   500/600/900-930 slot matches ({len(rows_569)}):")
    for idx, off, strs, ints, reals in rows_569:
        print(f"     slot={idx:3d} @{off:5d}: strs={strs} ints={ints} reals={reals}")
    if sample_other:
        print(f"   Sample 100-400/800 slots: {sample_other}")
    if oil_hits:
        print(f"   OIL/210/LIQ/TANK/50x hints ({len(oil_hits)}): {oil_hits[:12]}")

    # 3. Siblings DB8482..DB8522
    print("\n3. SIBLINGS AROUND DB8502 (DB8482..DB8522)")
    for db in range(8482, 8523):
        inf = plc.block_info(db_type, db)
        if not inf:
            continue
        head = plc.read_exact_or_step(db, min(inf["size"], 400), limit=400)
        strs = [(o, t) for o, _, t in s7_strings(head)]
        if inf["size"] >= 500 or any("BIN" in t.upper() for _, t in strs):
            print(f"   DB{db} size={inf['size']} fam={inf['family']!r} hdr={inf['header']!r} strs={strs[:6]}")

    # 4. Full decode of DB2391
    print("\n4. FULL DECODE OF DB2391 (256-byte slots)")
    inf2391 = plc.block_info(db_type, 2391)
    d2391 = plc.read_exact_or_step(2391, inf2391["size"] if inf2391 else None, limit=65536)
    print(f"   DB2391 info={inf2391} read_len={len(d2391)}")
    if d2391:
        print(f"   DB2391 hex[0:128]: {d2391[:128].hex(' ')}")
        print(f"   DB2391 hex[128:256]: {d2391[128:256].hex(' ')}")
        nz = []
        for idx, base in enumerate(range(0, len(d2391), 256)):
            sl = d2391[base:base + 256]
            if not any(sl):
                continue
            strs = [(o, t) for o, _, t in s7_strings(sl)]
            raw = raw_ascii_hits(sl)
            ints, reals = nonzero_ints_reals(sl)
            s_ints = [(o, v) for o, v in ints if 100 <= v <= 999]
            nz.append((idx, base, strs, raw[:6], s_ints[:8], reals[:6]))
        print(f"   Non-empty 256-byte slots ({len(nz)}):")
        for idx, base, strs, raw, s_ints, reals in nz[:75]:
            print(f"     slot={idx:2d} @{base:5d}: ints100..999={s_ints} reals={reals} strs={strs} raw={raw}")

    # 5. Quick check of DB4571 & DB5401
    print("\n5. QUICK CHECK DB4571 & DB5401")
    for db in (4571, 5401):
        inf = plc.block_info(db_type, db)
        data = plc.read_exact_or_step(db, inf["size"] if inf else None, limit=65536)
        strs = s7_strings(data)
        hits = [(o, t) for o, _, t in strs if RE_INTEREST.search(t) or RE_OIL_HINT.search(t)]
        print(f"   DB{db} size={len(data)} first6={[(o, t) for o, _, t in strs[:6]]} matches={hits[:15]}")

    # 6. Finish DB7000..DB11400
    print("\n6. UPPER PLC SCAN (DB7000..DB11400)")
    upper_meta: dict[int, dict] = {}
    for db in range(7000, 11401):
        inf = plc.block_info(db_type, db)
        if inf:
            upper_meta[db] = inf
    sz_counts = Counter(m["size"] for m in upper_meta.values())
    fh_counts = Counter((m["family"], m["header"]) for m in upper_meta.values() if m["family"] or m["header"])
    large = sorted((d for d, m in upper_meta.items() if m["size"] >= 1000), key=lambda d: (-upper_meta[d]["size"], d))
    print(f"   Existing DBs 7000..11400: {len(upper_meta)} (in {time.time() - t0:.1f}s)")
    print(f"   Top sizes: {sz_counts.most_common(15)}")
    print(f"   (Family, Header): {fh_counts.most_common(25)}")
    print(f"   DBs >= 1000 B ({len(large)}): {[(d, upper_meta[d]['size'], upper_meta[d]['family'], upper_meta[d]['header']) for d in large[:50]]}")

    known_silos = load_known_silos()
    size80 = [d for d, m in sorted(upper_meta.items()) if m["size"] == 80]
    hit_500_80 = []
    unmapped_80 = []
    for db in size80:
        d = plc.read(db, 0, 80)
        if not d or len(d) < 78:
            continue
        s16 = struct.unpack(">h", d[16:18])[0]
        i16 = {o: struct.unpack(">h", d[o:o + 2])[0] for o in (8, 14, 16)}
        up, lo, q = (struct.unpack(">f", d[o:o + 4])[0] for o in (66, 70, 74))
        if 500 <= s16 <= 599 or any(500 <= v <= 599 for v in i16.values()):
            hit_500_80.append((db, i16, round(up, 1), round(lo, 1), round(q, 1)))
        elif 100 <= s16 <= 999 and s16 not in known_silos:
            unmapped_80.append((db, s16, round(up, 1), round(lo, 1), round(q, 1)))
    print(f"   Size-80 blocks checked: {len(size80)}; 500-series={hit_500_80}; unmapped_100..999={unmapped_80[:20]}")

    ge500 = sorted((d for d, m in upper_meta.items() if m["size"] >= 500), key=lambda d: (-upper_meta[d]["size"], d))
    ge500_hits = []
    checked_500 = 0
    for db in ge500:
        if time.time() - t0 > SOFT_CAP_SEC:
            print(f"   >=500 B sweep stopped at {checked_500}/{len(ge500)} (time cap)")
            break
        if db == 8502:
            continue
        m = upper_meta[db]
        data = plc.read_exact_or_step(db, min(m["size"], 65536), limit=65536) if m["size"] >= 1000 else plc.read_exact_or_step(db, m["size"], limit=1000)
        checked_500 += 1
        strs = [(o, t) for o, _, t in s7_strings(data)]
        matches = [(o, t) for o, t in strs if RE_INTEREST.search(t)]
        raw_m = [x for _, x in raw_ascii_hits(data) if RE_INTEREST.search(x)][:5]
        if matches or raw_m:
            ge500_hits.append((db, len(data), m["family"], m["header"], matches[:8], raw_m))
    print(f"   >=500 B blocks checked: {checked_500}/{len(ge500)}; interesting ({len(ge500_hits)}):")
    for db, ln, fam, hdr, matches, raw_m in ge500_hits[:35]:
        print(f"     DB{db} len={ln} fam={fam!r} hdr={hdr!r} s7={matches} raw={raw_m}")

    print(f"\nDone: {plc.reads} PLC reads in {time.time() - t0:.1f}s (100% read-only, nothing written).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
'@
[IO.File]::WriteAllText($tmp, $code, (New-Object Text.UTF8Encoding($false)))
$dir = 'C:\ProgramData\FakiehHercules\checks'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$out = Join-Path $dir ('silo_56_inspect_' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')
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

