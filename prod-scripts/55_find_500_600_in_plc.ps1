# 55_find_500_600_in_plc (100% READ-ONLY: reads PLC DBs and Hercules Postgres SELECT only; writes nothing)
# Paste into PowerShell on the Fakieh production server (or run via clipboard). Takes ~1.5-3 min.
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
$tmp = Join-Path $env:TEMP 'fakieh_silo_500_600_deep.py'
$code = @'
"""Read-only deep scan of main PLC DBs for 500-series tanks and 600-series material codes/names."""
from __future__ import annotations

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
SEED_KW = (
    "MAIZE", "SOYA", "LIMESTONE", "BR-GR", "BR-ST", "BR-FN", "LY-ST", "LY-GR",
    "LY-PL", "LY-PR", "CM-BR", "WHEAT", "SALT", "OIL", "WATER",
)
IGNORE_STR = {"NONE", "EMPTY", "NOT USED", "OUT OF SERVICE", "TEST"}
REF_DBS = (
    (1, "DB1"), (2, "DB2"), (3, "DB3"), (5, "DB5"),
    (6202, "silo 101"), (4348, "silo 401"), (4784, "silo 801"),
    (6783, "silo 601"), (6991, "silo 602"), (6797, "silo 603"),
    (7716, "silo 604"), (6784, "silo 605"), (6419, "silo 901"),
)
NEIGHBOR_CENTERS = (6783, 6991, 6797, 7716, 6784, 6202, 4348, 4784, 6419)
KNOWN_600_DBS = {6783, 6991, 6797, 7716, 6784}
RE_1020 = re.compile(rb"1020[0-9]{5}")
RE_500_TXT = re.compile(r"(?<!\d)50[1-5](?!\d)")
RE_600_TXT = re.compile(r"(?<!\d)60[1-5](?!\d)")
RE_RAW_KW = re.compile(rb"1020[0-9]{5}|BR-(?:GR|ST|FN)|LY-(?:ST|GR|PL|PR)|CM-BR|MAIZE|SOYA|LIMESTONE", re.I)
SOFT_CAP_SEC = 220.0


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


def _decode_field(val) -> str:
    if isinstance(val, (bytes, bytearray)):
        return bytes(val).split(b"\x00", 1)[0].decode("latin-1", errors="replace").strip()
    return str(val or "").strip()


class Plc:
    def __init__(self, ip: str, rack: int, slot: int):
        import snap7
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
                time.sleep(0.4 * attempt)
        raise LinkDown(f"PLC link lost during {fn_name}{args[:1]}")

    def read(self, db: int, start: int, size: int):
        return self._call("db_read", db, start, size)

    def read_full(self, db: int, limit: int = 20000, hint_size: int | None = None):
        buf = bytearray()
        if hint_size and 0 < hint_size <= limit:
            pos = 0
            while pos < hint_size:
                step = min(200, hint_size - pos)
                part = self.read(db, pos, step)
                if part is None:
                    break
                buf += part
                pos += step
            if len(buf) == hint_size:
                return bytes(buf)
        for size in (200, 50, 10, 1):
            while len(buf) < limit:
                step = min(size, limit - len(buf))
                part = self.read(db, len(buf), step)
                if part is None:
                    break
                buf += part
        return bytes(buf)

    def db_type_candidates(self):
        out = []
        for mod_name in ("type", "types"):
            mod = getattr(self.snap7, mod_name, None)
            if mod is not None:
                blk = getattr(mod, "Block", None)
                if blk is not None and hasattr(blk, "DB"):
                    out.append(blk.DB)
        for cand in ("DB", 0x41):
            if cand not in out:
                out.append(cand)
        return out

    def detect_db_type(self):
        for cand in self.db_type_candidates():
            try:
                info = self._call("get_block_info", cand, 1, none_on_nonlink=False)
                if info is not None:
                    return cand, True
            except LinkDown:
                raise
            except Exception:
                pass
        for cand in self.db_type_candidates():
            try:
                res = self._call("list_blocks_of_type", cand, 100, none_on_nonlink=False)
                if res is not None:
                    return cand, False
            except LinkDown:
                raise
            except Exception:
                pass
        return None, False

    def block_info(self, db_type, db: int):
        if db_type is None:
            return None
        info = self._call("get_block_info", db_type, db)
        if info is None:
            return None
        return {
            "size": int(getattr(info, "MC7Size", getattr(info, "LoadSize", 0)) or 0),
            "author": _decode_field(getattr(info, "Author", "")),
            "family": _decode_field(getattr(info, "Family", "")),
            "header": _decode_field(getattr(info, "Header", "")),
        }


def s7_strings(data: bytes, lo: int = 0, hi: int | None = None):
    hi = len(data) if hi is None else min(len(data), hi)
    out = []
    off = max(0, lo)
    while off < hi - 2:
        max_len, act = data[off], data[off + 1]
        if 2 <= max_len <= 64 and 1 <= act <= max_len and off + 2 + act <= hi:
            raw = data[off + 2:off + 2 + act]
            if all(32 <= b < 127 for b in raw):
                out.append((off, max_len, raw.decode("ascii")))
                off += 2 + max_len
                continue
        off += 1
    return out


def compress_ranges(nums: list[int]) -> str:
    if not nums:
        return "(none)"
    runs = []
    s = p = nums[0]
    for x in nums[1:]:
        if x == p + 1:
            p = x
        else:
            runs.append((s, p))
            s = p = x
    runs.append((s, p))
    parts = [f"{a}-{b}" if a != b else str(a) for a, b in runs]
    return ", ".join(parts[:35]) + (f" ... ({len(runs)} ranges)" if len(runs) > 35 else "")


def ints_16_at(data: bytes, offsets=(8, 14, 16)):
    res = {}
    for o in offsets:
        if o + 2 <= len(data):
            res[o] = struct.unpack(">h", data[o:o + 2])[0]
    return res


def reals_at(data: bytes, offsets=(66, 70, 74)):
    res = {}
    for o in offsets:
        if o + 4 <= len(data):
            v = struct.unpack(">f", data[o:o + 4])[0]
            res[o] = round(v, 2) if math.isfinite(v) else None
    return res


def scan_int16_silos(data: bytes, target_set: set[int]) -> list[int]:
    hits = []
    seen = set()
    for off in range(0, len(data) - 1, 2):
        val = struct.unpack(">h", data[off:off + 2])[0]
        if val in target_set and val not in seen:
            seen.add(val)
            hits.append(val)
    return hits


def main() -> int:
    t0 = time.time()
    ip, rack, slot = plc_settings()
    print(f"PLC {ip} rack {rack} slot {slot}  (100% READ-ONLY)")
    try:
        plc = Plc(ip, rack, slot)
        plc.read(1, 0, 2)
    except LinkDown as exc:
        print(f"COULD NOT REACH PLC: {exc}")
        return 2
    except Exception as exc:
        print(f"COULD NOT START: {type(exc).__name__}: {exc}")
        return 2

    ver = getattr(plc.snap7, "__version__", "unknown")
    print(f"snap7 version: {ver}")
    try:
        ci = plc._call("get_cpu_info")
        if ci is not None:
            print(f"CPU: {_decode_field(getattr(ci, 'ModuleTypeName', ''))} | {_decode_field(getattr(ci, 'ModuleName', ''))}")
    except Exception:
        pass

    db_count = fb_count = fc_count = None
    try:
        lb = plc._call("list_blocks")
        if lb is not None:
            db_count = int(getattr(lb, "DBCount", lb.get("DBCount", 0) if isinstance(lb, dict) else 0))
            fb_count = int(getattr(lb, "FBCount", lb.get("FBCount", 0) if isinstance(lb, dict) else 0))
            fc_count = int(getattr(lb, "FCCount", lb.get("FCCount", 0) if isinstance(lb, dict) else 0))
            print(f"list_blocks: DBCount={db_count} FBCount={fb_count} FCCount={fc_count}")
    except Exception as exc:
        print(f"list_blocks unavailable: {exc}")

    # Stage 1: DB1-DB7 tails + live anchors
    print("\n1. LIVE ANCHORS & HAND-OFF DB1-DB7")
    anchor_codes: set[str] = set()
    anchor_names: set[str] = set(SEED_KW)
    live_names: list[str] = []
    handoff = {}
    for db in (1, 2, 3, 4, 5, 6, 7):
        try:
            data = plc.read_full(db, 20000)
        except LinkDown:
            data = b""
            print(f"   DB{db}: link dropped")
        handoff[db] = data
        if not data:
            continue
        strs = s7_strings(data)
        if db in (1, 2, 3):
            for _, max_l, txt in strs:
                s = txt.strip()
                su = s.upper()
                if not s or su in IGNORE_STR or su.startswith("SILO"):
                    continue
                if max_l <= 18 and len(s) >= 3 and s.isalnum() and any(ch.isdigit() for ch in s):
                    anchor_codes.add(su)
                elif len(s) >= 4 and sum(ch.isalpha() for ch in s) >= 2 and not s.isdigit():
                    anchor_names.add(su)
                    if su not in live_names:
                        live_names.append(su)
        if db == 3:
            tail = [(o, t) for o, _, t in strs if o >= 446]
            print(f"   DB3 len={len(data)} strings@446+: {tail[:12] or '(none)'}")
        elif db in (4, 5, 6, 7):
            print(f"   DB{db} len={len(data)} strings: {[(o, t) for o, _, t in strs][:12] or '(none)'}")
    sample_codes = sorted(anchor_codes)[:6]
    sample_names = live_names[:6]
    print(f"   Live anchors from DB1-DB3: {len(anchor_codes)} codes {sample_codes}, {len(live_names)} names {sample_names}")

    # Stage 2: Full DB directory
    print("\n2. FULL DB DIRECTORY (1..65535)")
    db_type, has_block_info = plc.detect_db_type()
    print(f"   db_type={db_type!r} get_block_info={has_block_info}")
    dbs: list[int] = []
    list_ok = False
    if db_type is not None:
        want = min(max((db_count or 0) + 100, 1000), 8192)
        try:
            raw_list = plc._call("list_blocks_of_type", db_type, want, none_on_nonlink=False)
            if raw_list is not None:
                dbs = sorted({int(x) for x in raw_list if int(x) > 0})
                list_ok = len(dbs) > 0
        except Exception as exc:
            print(f"   list_blocks_of_type failed: {exc}")
    print(f"   list_blocks_of_type: {len(dbs)} DBs (DBCount={db_count}): {compress_ranges(dbs)}")
    truncated = (db_count is not None and len(dbs) < db_count) or (len(dbs) >= 8192)
    if not list_ok or truncated:
        if not list_ok:
            print("   probing 8..2000 & 2001..12000 via db_read(db,0,1) ...")
            ranges = (range(8, 2001), range(2001, 12001))
        else:
            start_hi = max(dbs) + 1
            print(f"   list truncated at {max(dbs)}; probing {start_hi}..16000 via db_read(db,0,1) ...")
            has_mid = any(8 <= d <= 2000 for d in dbs)
            ranges = (range(start_hi, 16001),) if (has_mid or min([d for d in dbs if d > 7], default=9999) >= 2001) else (range(8, 2001), range(start_hi, 16001))
        extra = []
        for r in ranges:
            for db in r:
                if time.time() - t0 > SOFT_CAP_SEC - 40:
                    print(f"   directory probe stopped at DB{db} (time budget)")
                    break
                if plc.read(db, 0, 1) is not None:
                    extra.append(db)
        dbs = sorted(set(dbs) | set(extra))
        print(f"   combined DB count: {len(dbs)}: {compress_ranges(dbs)}")

    # Stage 3: Block metadata + neighborhoods
    print("\n3. BLOCK METADATA & 600s/REF NEIGHBORHOODS")
    for db, label in REF_DBS:
        inf = plc.block_info(db_type, db) if has_block_info else None
        if inf:
            print(f"   DB{db:<5d} ({label:<8s}): size={inf['size']:<6d} fam={inf['family']!r} hdr={inf['header']!r} auth={inf['author']!r}")
        else:
            sz = len(handoff.get(db, b"") or (plc.read_full(db, 4096) or b""))
            print(f"   DB{db:<5d} ({label:<8s}): read_len={sz}")

    seen_nb = set()
    nb_hits = []
    for c in NEIGHBOR_CENTERS:
        for db in range(max(8, c - 8), c + 9):
            if db in seen_nb:
                continue
            seen_nb.add(db)
            if list_ok and not truncated and db not in dbs:
                continue
            inf = plc.block_info(db_type, db) if has_block_info else None
            hint = inf["size"] if inf else None
            data = plc.read_full(db, 4096, hint_size=hint)
            if not data:
                continue
            strs = s7_strings(data)
            i16 = ints_16_at(data)
            interesting = (len(data) > 80) or bool(strs) or any(v in range(500, 610) for v in i16.values())
            if db in KNOWN_600_DBS:
                print(f"   600-block DB{db}: actual_len={len(data)} ints@8/14/16={i16} strs={[(o, t) for o, _, t in strs]}")
            elif interesting:
                nb_hits.append((c, db, len(data), i16, [(o, t) for o, _, t in strs[:4]]))
    if nb_hits:
        print(f"   interesting neighbors ({len(nb_hits)}):")
        for c, db, ln, i16, strs in nb_hits[:25]:
            print(f"     near {c}: DB{db} len={ln} ints={i16} strs={strs}")
    else:
        print("   no unusual neighbor blocks (>80 B / strings / 5xx-6xx IDs) around +/-8 of ref/600 blocks")

    # Stage 4: Main PLC scan across DBs > 7
    print("\n4. MAIN PLC SCAN (DB > 7)")
    high_dbs = [d for d in dbs if d > 7]
    meta: dict[int, dict] = {}
    if has_block_info:
        for idx, db in enumerate(high_dbs):
            if time.time() - t0 > 95.0:
                print(f"   4a metadata stopped at {idx}/{len(high_dbs)} (time budget)")
                break
            inf = plc.block_info(db_type, db)
            if inf:
                meta[db] = inf
            if idx % 1000 == 999:
                print(f"   ... metadata {idx + 1}/{len(high_dbs)} ({time.time() - t0:.0f}s)")
        sz_counts = Counter(m["size"] for m in meta.values())
        fh_counts = Counter((m["family"], m["header"]) for m in meta.values() if m["family"] or m["header"])
        large_dbs = sorted((db for db, m in meta.items() if m["size"] >= 1000), key=lambda d: (-meta[d]["size"], d))
        print(f"   4a metadata for {len(meta)} DBs; top sizes: {sz_counts.most_common(15)}")
        if fh_counts:
            print(f"   4a non-empty (Family, Header): {fh_counts.most_common(25)}")
        print(f"   4a DBs >= 1000 bytes ({len(large_dbs)} total): {[(d, meta[d]['size']) for d in large_dbs[:35]]}")

    def priority(db: int):
        in_gap = (8 <= db <= 2000) or (db > 11366)
        sz = meta[db]["size"] if db in meta else 200
        if in_gap:
            return (0, -sz, db)
        if sz >= 250:
            return (1, -sz, db)
        if sz >= 60:
            return (2, -sz, db)
        return (3, -sz, db)

    work_dbs = [d for d in sorted(high_dbs, key=priority) if (8 <= d <= 2000) or (d > 11366) or meta.get(d, {}).get("size", 200) >= 60]
    bucket_a = []
    bucket_b = []
    bucket_c = []
    bucket_d = []
    scanned = 0
    stopped_db = None
    target_500 = set(range(501, 511))
    target_600 = set(range(601, 606))
    target_all_silo = set(range(500, 610)) | set(range(901, 931))

    for db in work_dbs:
        if time.time() - t0 > SOFT_CAP_SEC:
            stopped_db = db
            break
        if db not in meta and has_block_info:
            inf = plc.block_info(db_type, db)
            if inf:
                meta[db] = inf
        sz_hint = meta[db]["size"] if db in meta else None
        try:
            if sz_hint and sz_hint < 60 and not (8 <= db <= 2000 or db > 11366):
                continue
            if sz_hint and 60 <= sz_hint < 250:
                data = plc.read(db, 0, sz_hint)
            elif sz_hint:
                data = plc.read_full(db, min(sz_hint, 65536), hint_size=sz_hint)
            else:
                cap = 4096 if (8 <= db <= 2000 or db > 11366) else 200
                data = plc.read(db, 0, 200)
                if data is not None:
                    if cap > 200 and plc.read(db, 200, 1) is not None:
                        data = plc.read_full(db, cap)
                else:
                    d80 = plc.read(db, 0, 80)
                    if d80 is not None and plc.read(db, 80, 1) is None:
                        data = d80
                    else:
                        data = plc.read_full(db, cap)
        except LinkDown:
            stopped_db = db
            print(f"   link dropped during 4b at DB{db}")
            break
        if not data:
            continue
        scanned += 1
        if scanned % 500 == 0:
            print(f"   ... scanned {scanned}/{len(work_dbs)} DBs ({time.time() - t0:.0f}s)")

        strs = s7_strings(data)
        mat_hits = []
        for off, _, txt in strs:
            su = txt.strip().upper()
            if (len(su) >= 3 and su in anchor_codes) or any(kw in su for kw in anchor_names) or RE_1020.search(txt.encode("latin-1")):
                lo_n = max(0, (off - 16) & ~1)
                hi_n = min(len(data) - 1, off + len(txt) + 18)
                near = [v for o in range(lo_n, hi_n, 2) for v in (struct.unpack(">h", data[o:o + 2])[0],) if 100 <= v <= 999]
                mat_hits.append((off, txt, near[:4]))
        raw_kw = [(m.start(), m.group(0).decode("ascii", errors="replace")) for m in RE_RAW_KW.finditer(data)][:6]
        if mat_hits or raw_kw:
            i_flags = scan_int16_silos(data, target_all_silo)
            txt_all = " ".join(t for _, _, t in strs) + " " + " ".join(w for _, w in raw_kw)
            has_500 = any(s in target_500 for s in i_flags) or bool(RE_500_TXT.search(txt_all))
            has_600 = any(s in target_600 for s in i_flags) or bool(RE_600_TXT.search(txt_all))
            has_900 = any(901 <= s <= 930 for s in i_flags) or bool(re.search(r"(?<!\d)9[0-2]\d|930(?!\d)", txt_all))
            inf = meta.get(db, {})
            bucket_a.append((db, len(data), inf.get("family", ""), inf.get("header", ""), len(mat_hits) + len(raw_kw), mat_hits[:6], raw_kw, i_flags[:10], has_500, has_600, has_900))

        i16 = ints_16_at(data)
        c500 = sum(1 for v in i16.values() if v in target_500)
        s500 = [(o, t) for o, _, t in strs if RE_500_TXT.search(t)]
        if (len(data) == 80 and i16.get(16) in target_500) or c500 >= 2 or s500:
            bucket_b.append((db, len(data), i16, reals_at(data), [(o, t) for o, _, t in strs[:6]]))

        if db not in KNOWN_600_DBS:
            c600 = sum(1 for v in i16.values() if v in target_600)
            s600 = [(o, t) for o, _, t in strs if RE_600_TXT.search(t)]
            if c600 >= 2 or s600:
                bucket_c.append((db, len(data), i16, [(o, t) for o, _, t in strs[:6]]))

        if len(data) > 80 and len(data) >= 78:
            silo16 = i16.get(16, 0)
            r = reals_at(data)
            up, lo, qty = r.get(66), r.get(70), r.get(74)
            if 100 <= silo16 <= 999 and up is not None and lo is not None and qty is not None and up >= 100.0 and lo <= 0.0:
                bucket_d.append((db, len(data), silo16, qty, [(o, t) for o, _, t in strs[:12]]))

    print(f"   4b done: scanned {scanned}/{len(work_dbs)} DBs in {time.time() - t0:.0f}s" + (f" (STOPPED at DB{stopped_db})" if stopped_db else ""))
    print(f"\n   [Bucket A] Material string DBs found: {len(bucket_a)}")
    for db, ln, fam, hdr, cnt, hits, rkw, iflags, h5, h6, h9 in bucket_a[:35]:
        print(f"     DB{db} len={ln} fam={fam!r} hdr={hdr!r} hits={cnt} flags(500={h5},600={h6},900={h9}) siloInt={iflags}")
        print(f"       s7_samples={hits} raw_kw={rkw}")
    print(f"\n   [Bucket B] Relaxed 500-series candidates found: {len(bucket_b)}")
    for db, ln, i16, r, s in bucket_b[:25]:
        print(f"     DB{db} len={ln} ints={i16} reals={r} strs={s}")
    print(f"\n   [Bucket C] Extra 600-series candidates found: {len(bucket_c)}")
    for db, ln, i16, s in bucket_c[:25]:
        print(f"     DB{db} len={ln} ints={i16} strs={s}")
    print(f"\n   [Bucket D] Longer (>80B) silo-header blocks found: {len(bucket_d)}")
    for db, ln, s16, qty, s in bucket_d[:25]:
        print(f"     DB{db} len={ln} silo={s16} qty={qty} strs={s}")

    # Stage 5: Hercules Postgres check
    print("\n5. HERCULES POSTGRES (Faikeh.silo_status)")
    try:
        import psycopg2
        user, pw = os.getenv("DB_USERNAME", "postgres"), os.getenv("DB_PASSWORD", "Hercules")
        host, port = os.getenv("DB_HOST", "localhost"), os.getenv("DB_PORT", "5432")
        with psycopg2.connect(host=host, port=port, user=user, password=pw, dbname="Faikeh") as conn:
            cur = conn.cursor()
            cur.execute("SELECT silo_no, db_no, material_code, material_name, quantity_kg FROM silo_status WHERE silo_no BETWEEN 500 AND 699 ORDER BY 1")
            rows = cur.fetchall()
            print(f"   silo_status 500-699 ({len(rows)} rows):")
            for row in rows:
                print(f"     {row}")
            cur.execute(
                "SELECT COUNT(*), COUNT(*) FILTER (WHERE COALESCE(TRIM(material_code), '') NOT IN ('', '0', 'None')) "
                "FROM silo_status WHERE silo_no BETWEEN 900 AND 999"
            )
            tot9, mat9 = cur.fetchone()
            print(f"   silo_status 900-999: {tot9} rows, {mat9} with non-empty material_code")
    except Exception as exc:
        print(f"   could not query Faikeh DB: {type(exc).__name__}: {exc}")

    print(f"\nDone: {plc.reads} PLC reads in {time.time() - t0:.1f}s (100% read-only, nothing written).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
'@
[IO.File]::WriteAllText($tmp, $code, (New-Object Text.UTF8Encoding($false)))
$dir = 'C:\ProgramData\FakiehHercules\checks'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$out = Join-Path $dir ('silo_500_600_deep_' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')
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
$lines.Add('')
$lines.Add('PORT 102 CONNECTIONS:')
try {
  $conns = Get-NetTCPConnection -RemotePort 102 -ErrorAction SilentlyContinue | ForEach-Object { "$($_.RemoteAddress) <- $((Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue).ProcessName)" } | Sort-Object -Unique
  if ($conns) { foreach ($c in $conns) { $lines.Add("  $c"); Write-Host "Port 102: $c" } } else { $lines.Add('  (none)'); Write-Host 'Port 102: (none)' }
} catch { $lines.Add("  error: $_") }
[IO.File]::WriteAllLines($out, $lines, (New-Object Text.UTF8Encoding($false)))
$clip = ''
try { Set-Clipboard -Value ($lines -join "`r`n"); $clip = ' (also copied to clipboard)' } catch {}
Write-Host ""
Write-Host "Saved to $out$clip  (exit code $($rc): 0 = checked, 2 = PLC unreachable)" -ForegroundColor Green
}

