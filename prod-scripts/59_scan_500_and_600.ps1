# 59_scan_500_and_600 (100% READ-ONLY: 600s decode + zero-blind-spot 500s PLC hunt; ~85s 1st run, ~30s cached)
# Paste into PowerShell on Fakieh server (or run: iex (Get-Clipboard -Raw)).
# Optional env: $env:LIVE_500_VALS = "42500,31200"  |  $env:REFRESH_CENSUS = "1"
& {
$prm = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\Fakieh_backend\Parameters' -ErrorAction SilentlyContinue
$py = $null; $backend = $null
if ($prm) { $py = $prm.Application; $backend = $prm.AppDirectory }
if ($env:FAKIEH_BACKEND_DIR) { $backend = $env:FAKIEH_BACKEND_DIR }
if (-not $backend -or -not (Test-Path (Join-Path $backend 'app.py'))) { $backend = 'C:\Users\Hercu\OneDrive\Desktop\main_code\fakieh_27aug\fakieh_27aug\Backend' }
if (-not (Test-Path (Join-Path $backend 'app.py'))) { Write-Host "STOP: cannot find Backend ($backend)." -ForegroundColor Red; return }
if (-not $py -or -not (Test-Path $py) -or ((Split-Path $py -Leaf) -notmatch '^python')) { $py = (Get-Command python -ErrorAction SilentlyContinue).Source }
if (-not $py) { Write-Host 'STOP: cannot find python.exe.' -ForegroundColor Red; return }
if ($prm -and $prm.AppEnvironmentExtra) { foreach ($line in $prm.AppEnvironmentExtra) { if ($line -match '^([A-Za-z_][A-Za-z0-9_]*)=(.*)$') { Set-Item -Path ("env:" + $matches[1]) -Value $matches[2] } } }
Write-Host "Python: $py"; Write-Host "Backend: $backend"
$tmp = Join-Path $env:TEMP 'fakieh_silo_59_scan.py'
$code = @'
"""100% read-only combined 600s decode and zero-blind-spot 500s hunt across CPU 410-5H."""
from __future__ import annotations

import logging
logging.disable(logging.CRITICAL)

import json, math, os, re, socket, struct, sys, time, xml.etree.ElementTree as ET
from collections import Counter

LINK_WORDS = ("tcp", "connect", "socket", "timeout", "timed out", "winerror", "errno",
              "unreachable", "reset", "refused", "broken pipe", "stale", "recv", "send", "iso ", "not initialized", "job pending")
RE_LIQ_500 = re.compile(r"(?<!\d)50[1-5](?!\d)|T50[1-5]|TK\s*50|OIL|SOYA|TERM|LIQ|TANK|WG7|ADDIT|60[1-5]|1020\d{5}", re.I)
RE_500_STRICT = re.compile(r"(?<!\d)50[1-5](?!\d)|T50[1-5]|TK\s*50|SOYA|TERM|LIQ|TANK|ADDIT|\bOIL\b", re.I)
RE_RAW_ASCII = re.compile(rb"[A-Za-z0-9][A-Za-z0-9 _./-]{2,}")
RE_BIN = re.compile(r"BIN\d{3}\w*", re.I)
EXACT_CODES = {"210", "33"}
TANK_SCALES = (20.0, 25.0, 30.0, 40.0, 50.0, 60.0, 80.0, 100.0, 120.0, 150.0, 160.0, 200.0, 250.0,
               10000.0, 20000.0, 25000.0, 30000.0, 40000.0, 50000.0, 60000.0, 80000.0, 100000.0, 120000.0, 150000.0, 160000.0, 200000.0)
PLANT_PLC_IPS = ("192.168.0.100", "192.120.85.201", "192.120.85.202", "192.120.85.203", "192.120.85.204", "192.120.85.229")
SKIP_LARGE_SIZES = {61172, 37762, 21562, 20942, 1786, 1470}
SOFT_CAP_SEC = 180.0


class LinkDown(Exception):
    pass


def is_link_error(exc: Exception) -> bool:
    if isinstance(exc, (OSError, TimeoutError, ConnectionError)):
        return True
    n, m = type(exc).__name__.lower(), str(exc).lower()
    return "connection" in n or "timeout" in n or any(w in m for w in LINK_WORDS)


def _dec(val) -> str:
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
        self.snap7, self.args, self.cli, self.reads = snap7, (ip, rack, slot), None, 0

    def _call(self, fn: str, *args, none_on_nonlink: bool = True):
        for attempt in (1, 2, 3):
            try:
                if self.cli is None:
                    self.cli = self.snap7.client.Client()
                    self.cli.connect(*self.args)
                if fn == "db_read":
                    self.reads += 1
                res = getattr(self.cli, fn)(*args)
                return bytes(res) if fn == "db_read" else res
            except Exception as exc:
                if not is_link_error(exc):
                    if none_on_nonlink:
                        return None
                    raise
                self.cli = None
                time.sleep(0.35 * attempt)
        raise LinkDown(f"PLC link lost during {fn}{args[:1]}")

    def read(self, db: int, start: int, size: int):
        return self._call("db_read", db, start, size)

    def read_cap(self, db: int, limit: int, exact_probe: bool = False) -> bytes:
        buf = bytearray()
        for step in ((200, 50, 10, 1) if exact_probe else (200,)):
            while len(buf) < limit:
                k = min(step, limit - len(buf))
                part = self.read(db, len(buf), k)
                if not part:
                    break
                buf += part
                if len(part) < k:
                    break
        return bytes(buf)

    def detect_db_type(self):
        cands = []
        for mname in ("type", "types"):
            blk = getattr(getattr(self.snap7, mname, None), "Block", None)
            if blk is not None and hasattr(blk, "DB"):
                cands.append(blk.DB)
        for c in (*cands, "DB", 0x41):
            try:
                if self._call("get_block_info", c, 1, none_on_nonlink=False) is not None:
                    return c
            except LinkDown:
                raise
            except Exception:
                pass
        return None

    def block_info(self, db_type, db: int):
        info = self._call("get_block_info", db_type, db) if db_type is not None else None
        if info is None:
            return None
        return {"size": int(getattr(info, "MC7Size", getattr(info, "LoadSize", 0)) or 0),
                "family": _dec(getattr(info, "Family", "")), "author": _dec(getattr(info, "Author", "")), "header": _dec(getattr(info, "Header", ""))}


def s7_strings(data: bytes, lo: int = 0, hi: int | None = None):
    hi, out, off = (len(data) if hi is None else min(len(data), hi)), [], max(0, lo)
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


def raw_ascii(data: bytes):
    return [(m.start(), m.group(0).decode("ascii", errors="replace").strip()) for m in RE_RAW_ASCII.finditer(data)]


def is_scale_val(v: float):
    for s in TANK_SCALES:
        if abs(v - s) <= max(1e-3, s * 1e-4):
            return s
    return None


def analyze(db: int, data: bytes, live_targets: list, live_hits: list):
    strs, raw = s7_strings(data), raw_ascii(data)
    skip = {b for off, ml, _ in strs for b in range(off, min(len(data), off + 2 + ml))}
    nz_i, i500, d500, reals = [], [], [], []
    n = len(data)
    for o in range(0, n - 1, 2):
        v = struct.unpack(">h", data[o:o + 2])[0]
        if v != 0 and o not in skip:
            nz_i.append((o, v))
            if 501 <= v <= 505:
                i500.append((o, v))
    for o in range(0, n - 3, 2):
        if o in skip or (o + 2) in skip:
            continue
        iv = struct.unpack(">i", data[o:o + 4])[0]
        if 501 <= iv <= 505:
            d500.append((o, iv))
        fv = struct.unpack(">f", data[o:o + 4])[0]
        if math.isfinite(fv) and 0.001 <= abs(fv) <= 1e8:
            reals.append((o, fv))
            for tok, cands in live_targets:
                for tgt in cands:
                    if abs(fv - tgt) <= max(0.5, 0.01 * abs(tgt)):
                        live_hits.append((db, o, round(fv, 3), tok, tgt))
    s_h = [(o, t) for o, _, t in strs if RE_500_STRICT.search(t) or t.strip() in EXACT_CODES]
    r_h = [(o, t) for o, t in raw if RE_500_STRICT.search(t)]
    return strs, raw, nz_i, i500, d500, reals, s_h, r_h


def fmt_r(reals: list, n: int):
    return [(o, round(v, 2)) for o, v in reals[:n]]


def check_local_sources() -> dict[int, list[int]]:
    xml_p = os.getenv("MATERIALS_XML_PATH") or r"C:\ProgramData\FakiehHercules\Materials.xml"
    if os.path.exists(xml_p):
        try:
            by_code = {(el.get("Code") or "").strip(): (el.get("Name") or "").strip() for el in ET.parse(xml_p).getroot().iter("Material")}
            chk = {c: by_code.get(c) for c in ("102030001", "102030002", "102030003", "102030006", "210", "33")}
            oil_xml = {c: n for c, n in by_code.items() if "OIL" in n.upper() or "TERM" in n.upper()}
            print(f"   Materials.xml ({xml_p}): {len(by_code)} entries; check={chk}; oil_term={oil_xml}")
        except Exception as exc:
            print(f"   Materials.xml error: {exc}")
    else:
        print(f"   Materials.xml missing at {xml_p}")
    try:
        import psycopg2
        with psycopg2.connect(host=os.getenv("DB_HOST", "localhost"), port=os.getenv("DB_PORT", "5432"),
                              user=os.getenv("DB_USERNAME", "postgres"), password=os.getenv("DB_PASSWORD", "Hercules"), dbname="Faikeh") as conn:
            cur = conn.cursor()
            cur.execute("SELECT COUNT(*), COUNT(*) FILTER (WHERE active) FROM public.material_master")
            tot, act = cur.fetchone()
            cur.execute("SELECT code, name, active FROM public.material_master WHERE code = ANY(%s) OR UPPER(name) LIKE '%%OIL%%' OR UPPER(name) LIKE '%%TERM%%' ORDER BY code",
                        (["102030001", "102030002", "102030003", "102030006", "210", "33", "12", "31", "74", "111", "130", "144"],))
            print(f"   material_master: total={tot} active={act} rows={cur.fetchall()}")
            cur.execute("SELECT silo_no, db_no, material_code, material_name, quantity_kg, hl_active, lock_active FROM public.silo_status WHERE silo_no BETWEEN 400 AND 699 ORDER BY silo_no")
            print(f"   silo_status 400..699: {cur.fetchall()}")
    except Exception as exc:
        print(f"   Postgres skipped/error: {type(exc).__name__}: {exc}")
    mapped_dbs: dict[int, list[int]] = {}
    try:
        with open("silo_block_map.json", encoding="utf-8-sig") as f:
            mp = {int(k): int(v) for k, v in json.load(f).get("map", {}).items()}
        for s, dbn in mp.items():
            mapped_dbs.setdefault(dbn, []).append(s)
        p4 = [s for s in range(401, 409) if s in mp]
        p5 = [s for s in range(501, 506) if s in mp]
        p6 = {s: mp.get(s) for s in range(601, 606)}
        print(f"   silo_block_map.json: keys={len(mp)} 401-408={p4} 501-505={p5} 601-605={p6}")
    except Exception as exc:
        print(f"   silo_block_map.json error: {exc}")
    try:
        eds = sorted(os.listdir(r"\\Os1\batch\EDS"))
        print(f"   \\\\Os1\\batch\\EDS ({len(eds)} entries): {eds[:30]}")
    except Exception as exc:
        print(f"   \\\\Os1\\batch\\EDS skipped/error: {type(exc).__name__}: {exc}")
    return mapped_dbs


def load_census(plc: Plc, db_type, ip: str, cache_dir: str, t0: float) -> dict[int, dict]:
    cache_path = os.path.join(cache_dir, "plc_db_census_cache.json")
    if os.getenv("REFRESH_CENSUS", "") != "1" and os.path.exists(cache_path):
        try:
            with open(cache_path, encoding="utf-8-sig") as f:
                cobj = json.load(f)
            raw_m = cobj.get("meta") or {}
            if cobj.get("ip") == ip and len(raw_m) >= 9000 and "author" in next(iter(raw_m.values()), {}):
                print(f"   Loaded cached census: {len(raw_m)} DBs from {cache_path} (REFRESH_CENSUS=1 forces rescan)")
                return {int(k): v for k, v in raw_m.items()}
        except Exception:
            pass
    meta = {}
    for db in range(2001, 11401):
        inf = plc.block_info(db_type, db)
        if inf:
            meta[db] = inf
        if (db - 2001) % 2500 == 2499:
            print(f"   ... metadata up to DB{db}: {len(meta)} found ({time.time() - t0:.1f}s)")
    try:
        os.makedirs(cache_dir, exist_ok=True)
        with open(cache_path, "w", encoding="utf-8") as f:
            json.dump({"ip": ip, "saved_at": time.strftime("%Y-%m-%d %H:%M:%S"), "meta": meta}, f)
        print(f"   Saved census cache ({len(meta)} DBs) to {cache_path}")
    except Exception as exc:
        print(f"   Cache write skipped: {exc}")
    return meta


def main() -> int:
    t0 = time.time()
    conf = {"ip": "192.168.0.100", "rack": 0, "slot": 3}
    try:
        with open("config.json", encoding="utf-8-sig") as f:
            conf.update(json.load(f).get("plc", {}))
    except Exception:
        pass
    ip, rack, slot = os.getenv("PLC_IP", str(conf["ip"])), int(os.getenv("PLC_RACK", conf["rack"])), int(os.getenv("PLC_SLOT", conf["slot"]))
    live_targets = [(t, [float(t), float(t) * 1000.0, float(t) / 1000.0])
                    for t in re.split(r"[,;\s]+", os.getenv("LIVE_500_VALS", "").strip()) if re.fullmatch(r"[-+]?\d+(?:\.\d+)?", t) and abs(float(t)) > 1e-4]
    live_hits, cache_dir = [], os.getenv("CHECK_CACHE_DIR", r"C:\ProgramData\FakiehHercules\checks")
    print(f"PLC {ip} rack {rack} slot {slot}  (100% READ-ONLY; LIVE_500_VALS={len(live_targets)})")
    try:
        plc = Plc(ip, rack, slot)
        plc.read(1, 0, 2)
    except Exception as exc:
        print(f"COULD NOT REACH PLC: {type(exc).__name__}: {exc}")
        return 2
    db_type = plc.detect_db_type()
    print(f"snap7={getattr(plc.snap7, '__version__', '?')} db_type={db_type!r}")

    # SECTION 1: 600s Full Decode + DB4/DB6 + Local Sources
    print("\n1. 600s FULL DECODE (DB2510/2515/3504), DB4/DB6, MATERIALS, MAP & EDS")
    dumps = {}
    for db in (2510, 2515, 3504):
        d = plc.read_cap(db, 1024, exact_probe=True)
        dumps[db] = d
        strs, _, _, i500, _, reals, _, _ = analyze(db, d, [], live_hits)
        i_rng = [(o, struct.unpack(">h", d[o:o + 2])[0]) for o in range(0, len(d) - 1, 2) if 100 <= struct.unpack(">h", d[o:o + 2])[0] <= 999]
        print(f"   DB{db} len={len(d)} s7={[(o, t) for o, _, t in strs]}\n     ints_100..999={i_rng} i500={i500} reals={fmt_r(reals, 25)}")
    d0 = dumps.get(2510, b"")
    if d0:
        print("   DB2510 full hex:")
        for off in range(0, len(d0), 32):
            print(f"     {off:03d}: {d0[off:off + 32].hex(' ')}")
        diffs = [(o, d0[o], dumps[2515][o] if o < len(dumps.get(2515, b"")) else None, dumps[3504][o] if o < len(dumps.get(3504, b"")) else None)
                 for o in range(len(d0))]
        diffs = [x for x in diffs if len({x[1], x[2], x[3]}) > 1]
        print(f"   Byte diffs (off, 2510, 2515, 3504) ({len(diffs)} total): {diffs[:60]}")
    for db in (4, 6):
        d = plc.read_cap(db, 512, exact_probe=True)
        strs, raw, nz_i, _, _, reals, _, _ = analyze(db, d, [], live_hits)
        i_rng = [(o, v) for o, v in nz_i if 100 <= v <= 999]
        print(f"   DB{db} len={len(d)} s7={[(o, t) for o, _, t in strs]} raw={raw[:12]}\n     ints_100..999={i_rng[:25]} nz_i={nz_i[:16]} reals={fmt_r(reals, 20)}")
    mapped_dbs = check_local_sources()

    # SECTION 2: Other Plant PLCs Port-102
    print("\n2. OTHER PLANT PLCs TCP PORT-102 REACHABILITY")
    plc_reach = []
    for host in PLANT_PLC_IPS:
        try:
            with socket.create_connection((host, 102), timeout=0.4):
                plc_reach.append((host, "OPEN"))
        except Exception as exc:
            plc_reach.append((host, type(exc).__name__))
    print(f"   Port 102 results: {plc_reach}")

    # SECTION 3: Cached Full DB2001..11400 Census
    print("\n3. FULL METADATA CENSUS (DB2001..DB11400, WITH AUTHOR)")
    meta = load_census(plc, db_type, ip, cache_dir, t0)
    print(f"   Total DB2001..11400: {len(meta)} ({time.time() - t0:.1f}s)")
    print(f"   Families: {Counter(m['family'] for m in meta.values()).most_common()}")
    print(f"   Top (Family, Author, Header): {Counter((m['family'], m['author'], m['header']) for m in meta.values()).most_common(25)}")
    for fam in ("", "Monitor", "Operate", "Count", "LogicAn", "SEL", "POOL", "Drives", "Channel"):
        print(f"   Sizes fam={fam!r:<8s}: {Counter(m['size'] for m in meta.values() if m['family'] == fam).most_common(8)}")

    # SECTION 4: ES_MAP DBs & Unmapped size==80 DBs
    print("\n4. AUTHOR='ES_MAP' DBs & ALL UNMAPPED size=80 DBs")
    es_dbs = sorted(d for d, m in meta.items() if m["author"].upper() == "ES_MAP")
    print(f"   ES_MAP count={len(es_dbs)} sizes={Counter(meta[d]['size'] for d in es_dbs).most_common()}")
    for d in es_dbs:
        if meta[d]["size"] != 80:
            raw_d = plc.read_cap(d, min(meta[d]["size"], 2048))
            strs, raw, nz_i, _, _, reals, _, _ = analyze(d, raw_d, live_targets, live_hits)
            print(f"   ES_MAP non-80 DB{d} len={len(raw_d)} s7={[(o, t) for o, _, t in strs]} nz_i={nz_i[:16]} reals={fmt_r(reals, 16)}")

    unmapped_80 = [d for d in sorted(d for d, m in meta.items() if m["size"] == 80) if d not in mapped_dbs]
    print(f"   Total size=80 DBs={sum(1 for m in meta.values() if m['size'] == 80)}; mapped={len(mapped_dbs)}; unmapped={len(unmapped_80)}")
    zero_80, shown_80 = [], 0
    for db in unmapped_80:
        d = plc.read(db, 0, 80)
        if not d or len(d) < 78:
            continue
        strs, _, nz_i, _, _, reals, _, _ = analyze(db, d, live_targets, live_hits)
        i_head = {o: struct.unpack(">h", d[o:o + 2])[0] for o in (8, 14, 16)}
        up, lo, q = (round(struct.unpack(">f", d[o:o + 4])[0], 2) for o in (66, 70, 74))
        if not strs and not nz_i and not reals and up == 0.0 and lo == 0.0 and q == 0.0:
            zero_80.append(db)
            continue
        shown_80 += 1
        if mapped_dbs or shown_80 <= 60:
            m = meta[db]
            print(f"   DB{db:<5d} fam={m['family']!r} auth={m['author']!r} i8/14/16={i_head} up/lo/qty=({up},{lo},{q}) nz_i={nz_i[:8]} reals={fmt_r(reals, 6)} s7={[(o, t) for o, _, t in strs]}")
    if zero_80:
        print(f"   All-zero unmapped size=80 DBs ({len(zero_80)}): {zero_80}")

    # SECTION 5: Untruncated Large DBs + WG7/Additives + 1786B + Medium Custom DBs
    print("\n5. UNTRUNCATED LARGE DBs (>=1500B), WG7/ADDITIVES, 1786B BINs & MEDIUM CUSTOM DBs")
    large_dbs = sorted((d for d, m in meta.items() if m["size"] >= 1500 and m["size"] not in SKIP_LARGE_SIZES), key=lambda d: (-meta[d]["size"], d))
    print(f"   5a. Large DBs untruncated: {len(large_dbs)}")
    for db in large_dbs:
        m = meta[db]
        d = plc.read_cap(db, min(m["size"], 40000))
        strs, raw, nz_i, i500, d500, reals, s_h, r_h = analyze(db, d, live_targets, live_hits)
        s_all = [(o, t) for o, _, t in strs]
        l_hits = list(dict.fromkeys(s_h + r_h))
        ex_hits = [(o, t) for o, t in s_all if t.strip() in EXACT_CODES]
        tail_hits = [(o, t) for o, t in s_all + raw if o >= 16300 and RE_LIQ_500.search(t)]
        sc_hi = [(o, sv) for o, v in reals for sv in (is_scale_val(v),) if sv and sv >= 120.0]
        print(f"     DB{db:<5d} len={len(d)}/{m['size']} fam={m['family']!r} auth={m['author']!r} hdr={m['header']!r} s7={len(s_all)} first6={s_all[:6]}")
        if l_hits or ex_hits or i500 or d500 or tail_hits or sc_hi or (not s_all and (nz_i or reals)):
            print(f"       500/liq={l_hits[:10]} exact210_33={ex_hits[:8]} i500={i500[:8]} d500={d500[:6]} tail16k={tail_hits[:8]} hi_scales={sc_hi[:6]}")
            if not s_all:
                print(f"       nz_i={nz_i[:10]} reals={fmt_r(reals, 12)}")

    print("   5b. WG7 / Additives / Pellet BATCH headers & neighbors (bytes 0..2048)")
    for db in (5732, 5754, 5755, 9313, 9314, 10028, 10079, 10168):
        if db in meta:
            d = plc.read_cap(db, min(meta[db]["size"], 2048))
            strs, _, _, _, _, _, _, r_h = analyze(db, d, live_targets, live_hits)
            l_s = [(o, t) for o, _, t in strs if RE_LIQ_500.search(t) or t.strip() in EXACT_CODES]
            print(f"     DB{db:<5d}: first10={[(o, t) for o, _, t in strs[:10]]} liq={l_s[:10]} raw_liq={r_h[:8]}")
    print(f"     Neighbor meta (5750..60, 9310..15): {[(d, meta[d]['size'], meta[d]['family']) for d in list(range(5750, 5761)) + list(range(9310, 9316)) if d in meta]}")

    b1786 = sorted(d for d, m in meta.items() if m["size"] == 1786)
    bins_found, non_std_bins, liq_1786 = set(), [], []
    for db in b1786:
        for o, _, t in s7_strings(plc.read_cap(db, 240)):
            for bn in RE_BIN.findall(t):
                u = bn.upper()
                bins_found.add(u)
                if not re.match(r"BIN[349]\d{2}", u):
                    non_std_bins.append((db, o, u))
            if RE_500_STRICT.search(t) or t.strip() in EXACT_CODES:
                liq_1786.append((db, o, t))
    print(f"   5c. 1786-B DBs ({len(b1786)}): unique BINs ({len(bins_found)})={sorted(bins_found)}; non_3/4/9={non_std_bins}; strict_500_s7={liq_1786}")

    med_dbs = sorted(d for d, m in meta.items() if ((m["family"] == "" and 44 <= m["size"] < 1500 and m["size"] not in (80, 606)) or m["family"] in ("@SYSTEM", "Math", "SFC_SYST")))
    print(f"   5d. Medium/System DBs ({len(med_dbs)})")
    samp_need = {186: 2, 520: 2, 198: 2, 60: 2, 56: 2}
    for db in med_dbs:
        m, sz = meta[db], meta[db]["size"]
        strs, _, nz_i, i500, d500, reals, s_h, r_h = analyze(db, plc.read_cap(db, min(sz, 2048)), live_targets, live_hits)
        if sz in samp_need and samp_need[sz] > 0 and (strs or reals or nz_i):
            samp_need[sz] -= 1
            print(f"     Sample size={sz} DB{db}: s7={[(o, t) for o, _, t in strs[:8]]} nz_i={nz_i[:10]} reals={fmt_r(reals, 10)}")
        elif m["family"] in ("@SYSTEM", "Math", "SFC_SYST") and (strs or reals):
            print(f"     {m['family']} DB{db} len={sz}: s7={[(o, t) for o, _, t in strs[:6]]} reals={fmt_r(reals, 8)}")
        sc_hits = [(o, round(v, 2), sv) for o, v in reals for sv in (is_scale_val(v),) if sv and sv >= 120]
        if s_h or r_h or i500 or d500 or sc_hits:
            print(f"     HIT DB{db:<5d} len={sz} fam={m['family']!r}: s500={s_h[:6]} r500={r_h[:6]} i500={i500} d500={d500} scales={sc_hits[:6]} reals={fmt_r(reals, 8)}")

    # SECTION 6: Monitor / Operate / Count / LogicAn / SEL
    ops_fams = ("Monitor", "Operate", "Count", "LogicAn", "SEL")
    ops_dbs = sorted(d for d, m in meta.items() if m["family"] in ops_fams)
    print(f"\n6. SCANNING ALL {len(ops_dbs)} {ops_fams} DBs (time={time.time() - t0:.1f}s)")
    top_fs = {fs for fs, _ in Counter((meta[d]["family"], meta[d]["size"]) for d in ops_dbs).most_common(6)}
    fs_sampled, ops_records, pct_scale_cnt, stopped_ops = set(), [], Counter(), None
    for db in ops_dbs:
        if time.time() - t0 > SOFT_CAP_SEC:
            stopped_ops = db
            break
        m = meta[db]
        fs = (m["family"], m["size"])
        strs, _, nz_i, i500, d500, reals, s_h, r_h = analyze(db, plc.read_cap(db, min(m["size"], 2048)), live_targets, live_hits)
        if fs in top_fs and fs not in fs_sampled and (len(reals) >= 2 or strs):
            fs_sampled.add(fs)
            print(f"   Layout sample {fs} DB{db}: s7={[(o, t) for o, _, t in strs[:6]]} nz_i={nz_i[:12]} reals={fmt_r(reals, 22)}")
        if s_h or r_h or i500 or d500:
            print(f"   STR/ID HIT DB{db:<5d} {fs}: s={s_h[:6]} r={r_h[:6]} i500={i500} d500={d500}")
        scales = [(o, sv) for o, v in reals for sv in (is_scale_val(v),) if sv is not None]
        max_sc = max((sv for _, sv in scales), default=1e7)
        live_r = [(o, round(v, 2)) for o, v in reals if 0.1 < v < max_sc and is_scale_val(v) is None]
        if any(sv == 100.0 for _, sv in scales) and live_r:
            pct_scale_cnt[fs] += 1
        hi_scales = [(o, sv) for o, sv in scales if sv >= 120.0]
        if hi_scales:
            ops_records.append(("HI", db, fs, hi_scales[:4], live_r[:8]))
        elif m["family"] in ("Monitor", "Operate") and live_r:
            ops_records.append(("ACT", db, fs, scales[:4], live_r[:8]))

    hi_rows = sorted((r for r in ops_records if r[0] == "HI"), key=lambda r: (0 if r[4] else 1, r[1]))
    print(f"   Ops complete={stopped_ops is None} (stopped={stopped_ops}); active_scale100={pct_scale_cnt.most_common()}; scale>=120={len(hi_rows)}")
    for _, db, fs, sc, lv in hi_rows[:50]:
        print(f"     SCALE>=120 DB{db:<5d} {fs}: scales={sc} live={lv}")

    by_fs: dict[tuple, list] = {}
    for _, db, fs, sc, lv in ops_records:
        by_fs.setdefault(fs, []).append((db, sc, lv))
    print("   Active Monitor/Operate clusters (4..12 DBs, gap<=12):")
    shown_cl = 0
    for fs, items in sorted(by_fs.items()):
        items.sort(key=lambda x: x[0])
        clusters, cur = [], [items[0]]
        for item in items[1:]:
            if item[0] - cur[-1][0] <= 12:
                cur.append(item)
            else:
                clusters.append(cur)
                cur = [item]
        clusters.append(cur)
        for cl in clusters:
            if 4 <= len(cl) <= 12:
                shown_cl += 1
                if shown_cl <= 20:
                    print(f"     Cluster {fs} len={len(cl)} DBs={[x[0] for x in cl]}:")
                    for db, sc, lv in cl:
                        print(f"       DB{db:<5d}: scales={sc[:3]} live={lv[:6]}")
            elif len(cl) > 12:
                print(f"     Long run {fs} len={len(cl)} range=DB{cl[0][0]}..DB{cl[-1][0]}")

    if live_targets:
        ch_92 = sorted(d for d, m in meta.items() if m["family"] == "Channel" and m["size"] == 92)
        print(f"   6d. LIVE_500_VALS Channel(92B) scan ({len(ch_92)} DBs)")
        for db in ch_92:
            if time.time() - t0 > SOFT_CAP_SEC + 30:
                break
            d = plc.read(db, 0, 92)
            if d:
                analyze(db, d, live_targets, live_hits)

    # SECTION 7: Dosage + DB4571 Liquid Context
    dos_dbs = sorted(d for d, m in meta.items() if m["family"] == "Dosage")
    print(f"\n7. DOSAGE ({len(dos_dbs)} DBs) & DB4571 LIQUID CODE CONTEXT")
    dos_samp, dos_hits = 0, []
    for db in dos_dbs:
        if time.time() - t0 > SOFT_CAP_SEC + 45:
            break
        d = plc.read_cap(db, min(meta[db]["size"], 2048))
        strs, _, nz_i, i500, d500, reals, s_h, r_h = analyze(db, d, live_targets, live_hits)
        if dos_samp < 2 and (len(reals) >= 2 or strs):
            dos_samp += 1
            print(f"   Dosage sample DB{db} len={len(d)}: s7={[(o, t) for o, _, t in strs[:10]]} nz_i={nz_i[:12]} reals={fmt_r(reals, 15)}")
        if s_h or r_h or i500 or d500:
            dos_hits.append((db, s_h[:6], r_h[:6], i500, d500))
    print(f"   Dosage 500/liq hits ({len(dos_hits)}): {dos_hits[:25]}")

    if 4571 in meta:
        d4571 = plc.read_cap(4571, meta[4571]["size"])
        s45 = s7_strings(d4571)
        print(f"   DB4571 (len={len(d4571)}, s7={len(s45)}) liquid records:")
        seen_rec, shown_45 = set(), 0
        for off, _, txt in s45:
            u = txt.strip().upper()
            if u in EXACT_CODES or "OIL" in u or "TERM" in u or "LIQ" in u:
                rec_base = (off // 52) * 52
                if rec_base in seen_rec:
                    continue
                seen_rec.add(rec_base)
                shown_45 += 1
                if shown_45 <= 16:
                    sl = d4571[max(0, off - 20):min(len(d4571), off + 64)]
                    sl_s, _, _, _, _, sl_r, _, _ = analyze(4571, sl, [], [])
                    print(f"     @{off}: s7={[(o, t) for o, _, t in sl_s]} reals={fmt_r(sl_r, 8)}")

    if live_targets:
        print(f"\n   LIVE_500_VALS matches across all scanned DBs ({len(live_hits)}): {live_hits[:50]}")
    print(f"\nDone: {plc.reads} PLC reads in {time.time() - t0:.1f}s (100% read-only, nothing written).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
'@
[IO.File]::WriteAllText($tmp, $code, (New-Object Text.UTF8Encoding($false)))
$dir = 'C:\ProgramData\FakiehHercules\checks'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$out = Join-Path $dir ('silo_59_scan_' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')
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

