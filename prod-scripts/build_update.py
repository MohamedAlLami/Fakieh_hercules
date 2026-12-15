"""Build a paste-proof PowerShell update script for Fakieh production.

    python prod-scripts/build_update.py [--profile orders|weighbridge|reports] <name> <out.ps1> <base-commit>[,<base-commit>...] <file> [<file> ...]

Each <file> (path from the repo root) is shipped as it is in the working tree. The script only writes
when every file on the server equals that file at one of the base commits (line endings ignored), or
already equals the new version (a second run changes nothing). Anything else: it stops, changes nothing,
and prints the server's hashes.

The server's state is backed up first and a rollback script is written next to the backup.
"""
from __future__ import annotations

import argparse
import base64
import gzip
import hashlib
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def norm_hash(data: bytes) -> str:
    return hashlib.sha256(data.replace(b"\r\n", b"\n").lstrip(b"\xef\xbb\xbf")).hexdigest()


def at_commit(commit: str, path: str):
    out = subprocess.run(["git", "show", f"{commit}:{path}"], cwd=ROOT, capture_output=True)
    return out.stdout if out.returncode == 0 else None


def chunks(text: str, width: int = 120):
    return "\n".join(text[i:i + width] for i in range(0, len(text), width))


def _verify_lines(profile: str, name: str) -> list[str]:
    base = [
        "# 5. Ask the running backend.",
        "$Api = 'http://127.0.0.1:5000/api'; if ($env:FAKIEH_API_PORT) { $Api = \"http://127.0.0.1:$($env:FAKIEH_API_PORT)/api\" }",
        "$ok = $false",
    ]
    if profile == "weighbridge":
        return base + [
            "for ($i = 0; $i -lt 60 -and -not $ok; $i++) {",
            "  Start-Sleep -Seconds 2",
            "  try { $r = Invoke-WebRequest -UseBasicParsing -TimeoutSec 5 -Uri \"$Api/truck-entry/scales\"; $ok = ($r.StatusCode -eq 200) } catch {}",
            "}",
            "if (-not $ok) { Write-Host \"CHECK FAILED: the backend does not answer at $Api. To undo: & '$bk\\ROLLBACK.ps1'\" -ForegroundColor Red; return }",
            "$sc = Invoke-RestMethod -Method Get -TimeoutSec 10 -Uri \"$Api/truck-entry/scales\"",
            "$s1 = ($sc.scales | Where-Object { $_.scale -eq 1 }).ip",
            "$s2 = ($sc.scales | Where-Object { $_.scale -eq 2 }).ip",
            "if ($s1 -ne '192.168.1.220' -or $s2 -ne '192.168.1.200') { Write-Host \"CHECK FAILED: unexpected scale IPs (Scale 1=$s1, Scale 2=$s2). To undo: & '$bk\\ROLLBACK.ps1'\" -ForegroundColor Red; return }",
            "$op = Invoke-WebRequest -UseBasicParsing -TimeoutSec 10 -Uri \"$Api/truck-entry/orders/open\"",
            "if ($op.StatusCode -ne 200) { Write-Host \"CHECK FAILED: open trips check failed ($($op.StatusCode)). To undo: & '$bk\\ROLLBACK.ps1'\" -ForegroundColor Red; return }",
            "$badTruckStatus = 0",
            "try { Invoke-WebRequest -UseBasicParsing -Method Post -TimeoutSec 10 -ContentType 'application/json' -Uri \"$Api/trucks/\" -Body '{}' | Out-Null; $badTruckStatus = 200 } catch { if ($_.Exception.Response) { $badTruckStatus = [int]$_.Exception.Response.StatusCode } }",
            "if ($badTruckStatus -ne 400) { Write-Host \"CHECK FAILED: truck validation probe returned HTTP $badTruckStatus (expected 400). To undo: & '$bk\\ROLLBACK.ps1'\" -ForegroundColor Red; return }",
            "Write-Host 'Backend weighbridge checks passed (Scale 1=.220, Scale 2=.200, open trips ok, quick-truck validation ok).' -ForegroundColor Green",
            f"Write-Host \"{name}: installed. To undo at any time, run: & '$bk\\ROLLBACK.ps1'\" -ForegroundColor Green",
            "}",
        ]
    if profile == "reports":
        return base + [
            "$sDate = (Get-Date).AddDays(-7).ToString('yyyy-MM-dd')",
            "$eDate = (Get-Date).AddDays(1).ToString('yyyy-MM-dd')",
            "$calUrl = \"$Api/kpi_calendar/product-summary?startDate=$sDate&endDate=$eDate\"",
            "$repUrl = \"$Api/reports/product-summary?startDate=${sDate}T00:00:00Z&endDate=${eDate}T00:00:00Z\"",
            "for ($i = 0; $i -lt 60 -and -not $ok; $i++) {",
            "  Start-Sleep -Seconds 2",
            "  try { $r = Invoke-WebRequest -UseBasicParsing -TimeoutSec 10 -Uri $calUrl; $ok = ($r.StatusCode -eq 200) } catch {}",
            "}",
            "if (-not $ok) { Write-Host \"CHECK FAILED: the backend does not answer at $Api. To undo: & '$bk\\ROLLBACK.ps1'\" -ForegroundColor Red; return }",
            "$cal = Invoke-RestMethod -Method Get -TimeoutSec 20 -Uri $calUrl",
            "$rep = Invoke-RestMethod -Method Get -TimeoutSec 20 -Uri $repUrl",
            "$codes = @($cal.products | Select-Object -First 10 | ForEach-Object { if ($_.productCode) { $_.productCode } else { '(empty)' } })",
            "Write-Host (\"Backend report checks passed (calendar products={0}, report products={1}, first codes=[{2}]).\" -f @($cal.products).Count, @($rep.products).Count, ($codes -join ', ')) -ForegroundColor Green",
            f"Write-Host \"{name}: installed. To undo at any time, run: & '$bk\\ROLLBACK.ps1'\" -ForegroundColor Green",
            "}",
        ]
    return base + [
        "for ($i = 0; $i -lt 60 -and -not $ok; $i++) {",
        "  Start-Sleep -Seconds 2",
        "  try { $r = Invoke-WebRequest -UseBasicParsing -TimeoutSec 5 -Uri \"$Api/weighbridge-orders?status=open\"; $ok = ($r.StatusCode -eq 200) } catch {}",
        "}",
        "if (-not $ok) { Write-Host \"CHECK FAILED: the backend does not answer at $Api. To undo: run $bk\\ROLLBACK.ps1\" -ForegroundColor Red; return }",
        "$probe = '{\"dry_run\": true, \"rows\": [{\"row\": 7, \"farm_code\": 34, \"farm_name\": \"Check\", \"quantity_exp\": 15, \"feed_code\": 102010008, \"feed_name\": \"Check\", \"production_num\": 1}]}'",
        "$r = Invoke-RestMethod -Method Post -TimeoutSec 20 -ContentType 'application/json' -Uri \"$Api/weighbridge-orders/import\" -Body $probe",
        "if ($r.dry_run -and $r.rows -eq 1 -and $r.error_count -eq 0) { Write-Host 'Backend import check passed (dry run, nothing saved).' -ForegroundColor Green } else { Write-Host \"CHECK FAILED: $($r | ConvertTo-Json -Compress)\" -ForegroundColor Red; return }",
        f"Write-Host '{name}: installed. Open Management > Orders and import the .xlsm sheet.' -ForegroundColor Green",
        "}",
    ]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--profile", choices=("orders", "weighbridge", "reports"), default="orders")
    parser.add_argument("name")
    parser.add_argument("out", type=Path)
    parser.add_argument("bases")
    parser.add_argument("files", nargs="+")
    ns = parser.parse_args()
    name, out, bases, files = ns.name, ns.out, ns.bases.split(","), ns.files
    head = subprocess.run(["git", "rev-parse", "--short", "HEAD"], cwd=ROOT, capture_output=True, text=True).stdout.strip()
    entries = []
    for rel in files:
        new = (ROOT / rel).read_bytes().replace(b"\r\n", b"\n")
        accepted = sorted({norm_hash(b) for b in (at_commit(c, rel) for c in bases) if b is not None})
        if not accepted:
            print(f"{rel}: not found at any base commit")
            return 2
        entries.append((rel, norm_hash(new), accepted, base64.b64encode(gzip.compress(new, 9, mtime=0)).decode()))

    lines = [
        f"# {name}",
        f"# Built from Fakieh_hercules {head} on bases {', '.join(bases)}. Paste into an Administrator",
        "# PowerShell on the server, or save as a .ps1 and run it. Safe to run twice.",
        "& {",
        "$ErrorActionPreference = 'Stop'",
        "# The app folder: from the Fakieh_backend service, else the known path.",
        "$App = ''",
        "try { $d = (Get-ItemProperty 'HKLM:\\SYSTEM\\CurrentControlSet\\Services\\Fakieh_backend\\Parameters' "
        "-ErrorAction Stop).AppDirectory; if ($d -and ((Split-Path $d -Leaf) -eq 'Backend')) { $App = Split-Path $d -Parent } } catch {}",
        "if (-not $App) { $App = 'C:\\Users\\Hercu\\OneDrive\\Desktop\\main_code\\fakieh_27aug\\fakieh_27aug' }",
        "if ($env:FAKIEH_APP_DIR) { $App = $env:FAKIEH_APP_DIR }",
        "Write-Host \"App folder: $App\"",
        "if (-not (Test-Path (Join-Path $App 'Backend\\app.py'))) { Write-Host 'STOP: Backend\\app.py is not in that folder. Nothing changed.' -ForegroundColor Red; return }",
        "function Get-NormHash([string]$Path) { return (Get-BytesHash ([IO.File]::ReadAllBytes($Path))) }",
        "function Get-BytesHash([byte[]]$b) {",
        "  if ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) { $b = $b[3..($b.Length - 1)] }",
        "  $t = [Text.Encoding]::UTF8.GetString($b).Replace(\"`r`n\", \"`n\")",
        "  $s = [Security.Cryptography.SHA256]::Create()",
        "  return (($s.ComputeHash([Text.Encoding]::UTF8.GetBytes($t)) | ForEach-Object { $_.ToString('x2') }) -join '')",
        "}",
        "$Files = @(",
    ]
    for i, (rel, new_hash, accepted, b64) in enumerate(entries):
        sep = "," if i < len(entries) - 1 else ""
        lines += [
            "  @{ Path = '" + rel.replace("/", "\\") + "'; New = '" + new_hash + "'; Base = @('" + "','".join(accepted) + "'); Data = @'",
            chunks(b64),
            "'@ }" + sep,
        ]
    lines += [
        ")",
        "# 1. Check every file before touching any.",
        "$todo = @(); $bad = 0",
        "foreach ($f in $Files) {",
        "  $p = Join-Path $App $f.Path",
        "  if (-not (Test-Path $p)) { Write-Host \"  MISSING  $($f.Path)\" -ForegroundColor Red; $bad++; continue }",
        "  $h = Get-NormHash $p",
        "  if ($h -eq $f.New) { Write-Host \"  already new  $($f.Path)\" }",
        "  elseif ($f.Base -contains $h) { Write-Host \"  will update  $($f.Path)\"; $todo += $f }",
        "  else { Write-Host \"  UNEXPECTED  $($f.Path)  sha256=$h\" -ForegroundColor Red; $bad++ }",
        "}",
        "if ($bad -gt 0) { Write-Host 'STOP: the server has a version of these files this update was not built for. Nothing changed. Send this output back.' -ForegroundColor Red; return }",
        f"if ($todo.Count -eq 0) {{ Write-Host '{name}: already installed, nothing to do.' -ForegroundColor Green; return }}",
        "# 1b. Unpack every new file in memory and check it, so a damaged copy-paste changes nothing.",
        "foreach ($f in $todo) {",
        "  try {",
        "    $zip = New-Object IO.MemoryStream(,[Convert]::FromBase64String(($f.Data -replace '\\s', '')))",
        "    $gz = New-Object IO.Compression.GZipStream($zip, [IO.Compression.CompressionMode]::Decompress)",
        "    $raw = New-Object IO.MemoryStream; $gz.CopyTo($raw); $gz.Close()",
        "    $f.Bytes = $raw.ToArray()",
        "  } catch { $f.Bytes = $null }",
        "  if ($null -eq $f.Bytes -or (Get-BytesHash $f.Bytes) -ne $f.New) { Write-Host \"STOP: the pasted text for $($f.Path) is damaged. Copy the whole block again. Nothing changed.\" -ForegroundColor Red; return }",
        "}",
        "Write-Host '  pasted files check out'",
        "# 2. Back up the server's files and write the rollback script next to them.",
        "$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'",
        f"$bk = Join-Path 'C:\\ProgramData\\FakiehHercules\\backups' (\"{name}-\" + $stamp)",
        "New-Item -ItemType Directory -Force -Path $bk | Out-Null",
        "$rb = @('& {', \"`$ErrorActionPreference = 'Stop'\")",
        "foreach ($f in $todo) {",
        "  $src = Join-Path $App $f.Path; $dst = Join-Path $bk $f.Path",
        "  New-Item -ItemType Directory -Force -Path (Split-Path $dst -Parent) | Out-Null",
        "  Copy-Item -LiteralPath $src -Destination $dst -Force",
        "  $rb += \"Copy-Item -LiteralPath '$dst' -Destination '$src' -Force\"",
        "}",
        "$rb += \"foreach (`$s in 'Fakieh_backend','Fakieh_frontend') { if (Get-Service `$s -ErrorAction SilentlyContinue) { Restart-Service `$s -Force; Write-Host \"\"restarted `$s\"\" } }\"",
        "$rb += \"Write-Host 'Rollback done: the files are back as they were before the update.' -ForegroundColor Green\"",
        "$rb += '}'",
        "Set-Content -Path (Join-Path $bk 'ROLLBACK.ps1') -Value $rb -Encoding UTF8",
        "Write-Host \"Backup: $bk\"",
        "# 3. Write the new files and check them.",
        "foreach ($f in $todo) {",
        "  $p = Join-Path $App $f.Path",
        "  [IO.File]::WriteAllBytes($p, $f.Bytes)",
        "  if ((Get-NormHash $p) -ne $f.New) { Write-Host \"FAILED to write $($f.Path). Run $bk\\ROLLBACK.ps1\" -ForegroundColor Red; return }",
        "  Write-Host \"  updated  $($f.Path)\"",
        "}",
        "# 4. Restart the app so the backend loads the new code.",
        "foreach ($s in 'Fakieh_backend','Fakieh_frontend') {",
        "  if (Get-Service $s -ErrorAction SilentlyContinue) { Restart-Service $s -Force; Write-Host \"restarted $s\" } else { Write-Host \"service $s not found (not restarted)\" -ForegroundColor Yellow }",
        "}",
    ]
    lines += _verify_lines(ns.profile, name)
    # The blank line at the end runs the block when it is pasted into a console.
    out.write_text("\n".join(lines) + "\n\n", encoding="utf-8")
    print(f"wrote {out} ({out.stat().st_size} bytes) for {len(entries)} files")
    for rel, new_hash, accepted, _ in entries:
        print(f"  {rel}: accepts {len(accepted)} base version(s)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
