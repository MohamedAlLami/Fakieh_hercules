& {
$prm = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\Fakieh_backend\Parameters' -ErrorAction SilentlyContinue
$py = $null; $backend = $null
if ($prm) { $py = $prm.Application; $backend = $prm.AppDirectory }
if ($env:FAKIEH_BACKEND_DIR) { $backend = $env:FAKIEH_BACKEND_DIR }
if (-not $backend -or -not (Test-Path (Join-Path $backend 'app.py'))) { $backend = 'C:\Users\Hercu\OneDrive\Desktop\main_code\fakieh_27aug\fakieh_27aug\Backend' }
if (-not $py -or -not (Test-Path $py) -or ((Split-Path $py -Leaf) -notmatch '^python')) { $py = (Get-Command python -ErrorAction SilentlyContinue).Source }
$tmp = Join-Path $env:TEMP 'fakieh_check317.py'
$code = @'
import sys, os
sys.path.insert(0, os.getcwd())
import json, os, struct, urllib.request
SILO = int(os.getenv("CHECK_SILO", "317"))
conf = {"ip": "192.168.0.100", "rack": 0, "slot": 3}
try:
    conf.update(json.load(open("config.json", encoding="utf-8")).get("plc", {}))
except Exception:
    pass
try:
    m = json.load(open("silo_block_map.json", encoding="utf-8"))
    block = m["map"].get(str(SILO)); saved = m.get("saved_at")
except Exception as e:
    block, saved = None, f"no map file ({e})"
print(f"Silo {SILO}: Hercules block map says DB{block} (map saved {saved})")
import snap7
c = snap7.client.Client(); c.connect(conf["ip"], int(conf["rack"]), int(conf["slot"]))
if block:
    d = bytes(c.db_read(int(block), 0, 80))
    no, qty = struct.unpack(">h", d[16:18])[0], struct.unpack(">f", d[74:78])[0]
    print(f"  DB{block}.DBW16 silo number = {no}   DB{block}.DBD74 quantity = {qty:,.1f} kg")
try:
    from routes.silo_qty_map import QTY_MAP_DB5
    off = QTY_MAP_DB5.get(SILO, (None,))[0]
except Exception:
    off = None
if off is not None:
    v = struct.unpack(">f", bytes(c.db_read(5, off, 4)))[0]
    print(f"  DB5.DBD{off} (fallback copy) = {v:,.1f} kg")
try:
    rows = json.load(urllib.request.urlopen("http://127.0.0.1:5000/api/silos", timeout=15))
    r = next((x for x in rows if int(x.get("siloNo", x.get("silo_no", 0))) == SILO), None)
    print(f"  Storage page (backend /api/silos) shows: {r.get('quantityKg', r.get('quantity_kg')) if r else 'not listed'}")
except Exception as e:
    print(f"  could not ask the backend: {e}")
print("Read only: nothing written.")
'@
Set-Content -Path $tmp -Value $code -Encoding UTF8
$ErrorActionPreference = 'Continue'
Push-Location $backend
try { & $py $tmp 2>&1 | ForEach-Object { "$_" } } finally { Pop-Location; Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
}

