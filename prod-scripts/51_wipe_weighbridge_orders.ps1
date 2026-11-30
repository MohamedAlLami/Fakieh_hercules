# 51_wipe_weighbridge_orders
# Removes every order from Management > Orders (table public.weighbridge_orders in database Faikeh),
# so the monthly planning sheet can be imported into an empty list.
#
# Step 1: run it as it is. It only SHOWS what is there. Nothing is deleted.
# Step 2: change  $Delete = $false  to  $Delete = $true  below and run it again.
#         It saves a backup of the orders first, deletes them, and writes UNDO_WIPE.ps1 next to the backup.
#
# Only the orders list is touched: clients, trucks, drivers, the weighbridge log (truck trips keep
# their own copy of the order number), pallet and live orders are left as they are.
# Paste into an Administrator PowerShell on the server, or save as a .ps1 and run it.
& {
$Delete = $false
$AllowInProgress = $false   # $true = delete even if a truck on site is using an order

$ErrorActionPreference = 'Stop'
# Database settings: the Fakieh_backend service's own, else the app's defaults (Backend\config.py).
$Db = @{ DB_HOST = 'localhost'; DB_PORT = '5432'; DB_USERNAME = 'postgres'; DB_PASSWORD = 'Hercules' }
try {
  $extra = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\Fakieh_backend\Parameters' -ErrorAction Stop).AppEnvironmentExtra
  foreach ($line in $extra) { if ($line -match '^(DB_HOST|DB_PORT|DB_USERNAME|DB_PASSWORD)=(.*)$') { $Db[$matches[1]] = $matches[2] } }
} catch {}
foreach ($k in @($Db.Keys)) { $v = [Environment]::GetEnvironmentVariable("FAKIEH_$k"); if ($v) { $Db[$k] = $v } }
$DbName = 'Faikeh'

$bin = Get-ChildItem 'C:\Program Files\PostgreSQL\*\bin\psql.exe' -ErrorAction SilentlyContinue |
  Sort-Object { [int](($_.Directory.Parent.Name -split '\.')[0]) } -Descending | Select-Object -First 1
if (-not $bin) { Write-Host 'STOP: psql.exe not found under C:\Program Files\PostgreSQL. Nothing changed.' -ForegroundColor Red; return }
$psql = $bin.FullName
$pgdump = Join-Path $bin.DirectoryName 'pg_dump.exe'
$env:PGPASSWORD = $Db.DB_PASSWORD
$conn = @('-h', $Db.DB_HOST, '-p', $Db.DB_PORT, '-U', $Db.DB_USERNAME, '-d', $DbName)
function Invoke-Sql([string]$Sql) {
  $out = & $psql @conn -X -q -A -t -F ' | ' -v ON_ERROR_STOP=1 -c $Sql
  if ($LASTEXITCODE -ne 0) { throw "psql failed ($LASTEXITCODE) on: $Sql" }
  return $out
}
Write-Host "Database: $DbName on $($Db.DB_HOST):$($Db.DB_PORT) as $($Db.DB_USERNAME)  (psql: $psql)"

if ((Invoke-Sql "SELECT to_regclass('public.weighbridge_orders') IS NOT NULL") -ne 't') { Write-Host 'STOP: no weighbridge_orders table. Nothing changed.' -ForegroundColor Red; return }
$total = [int](Invoke-Sql 'SELECT count(*) FROM public.weighbridge_orders')
Write-Host "Orders now: $total"
Invoke-Sql "SELECT '  ' || status || ': ' || count(*) FROM public.weighbridge_orders GROUP BY status ORDER BY status" | ForEach-Object { Write-Host $_ }
$busy = @(Invoke-Sql "SELECT 'order ' || order_no || ', trip ' || coalesce(trip_id::text, '-') || ', ' || client_name FROM public.weighbridge_orders WHERE status = 'in_progress' ORDER BY order_no")
$busy = @($busy | Where-Object { $_ })
if ($busy.Count -gt 0) {
  Write-Host "A truck on site is using $($busy.Count) order(s):" -ForegroundColor Yellow
  $busy | ForEach-Object { Write-Host "  $_" -ForegroundColor Yellow }
  if (-not $AllowInProgress) { Write-Host 'STOP: finish or cancel those trips first, or set $AllowInProgress = $true. Nothing changed.' -ForegroundColor Red; return }
}
if ($total -eq 0) { Write-Host 'The orders list is already empty. Nothing to do.' -ForegroundColor Green; return }
if (-not $Delete) { Write-Host 'Nothing deleted (check only). To delete: set $Delete = $true at the top and run again.' -ForegroundColor Cyan; return }

# Backup first: the rows only, so UNDO can put them back into the same table.
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$bk = Join-Path 'C:\ProgramData\FakiehHercules\backups' ('51_wipe_weighbridge_orders-' + $stamp)
New-Item -ItemType Directory -Force -Path $bk | Out-Null
$dump = Join-Path $bk 'weighbridge_orders.sql'
& $pgdump @conn --data-only --table=public.weighbridge_orders --file=$dump
if ($LASTEXITCODE -ne 0 -or -not (Test-Path $dump) -or -not (Select-String -Path $dump -Pattern 'COPY public.weighbridge_orders' -Quiet)) {
  Write-Host "STOP: the backup failed ($dump). Nothing deleted." -ForegroundColor Red; return
}
$undo = @(
  '& {',
  "`$env:PGPASSWORD = '$($Db.DB_PASSWORD)'",
  "& '$psql' -h '$($Db.DB_HOST)' -p '$($Db.DB_PORT)' -U '$($Db.DB_USERNAME)' -d '$DbName' -X -q -1 -v ON_ERROR_STOP=1 -c 'DELETE FROM public.weighbridge_orders' -f '$dump'",
  "if (`$LASTEXITCODE -eq 0) { Write-Host 'Undo done: the orders list is back as it was before the wipe.' -ForegroundColor Green } else { Write-Host 'UNDO FAILED: nothing was changed by it.' -ForegroundColor Red }",
  '}'
)
Set-Content -Path (Join-Path $bk 'UNDO_WIPE.ps1') -Value $undo -Encoding UTF8
Write-Host "Backup: $dump"

$deleted = Invoke-Sql 'WITH d AS (DELETE FROM public.weighbridge_orders RETURNING 1) SELECT count(*) FROM d'
$left = [int](Invoke-Sql 'SELECT count(*) FROM public.weighbridge_orders')
if ($left -ne 0) { Write-Host "CHECK FAILED: $left orders are still there. To undo: run $bk\UNDO_WIPE.ps1" -ForegroundColor Red; return }
Write-Host "Deleted $deleted orders. The orders list is empty. To undo: run $bk\UNDO_WIPE.ps1" -ForegroundColor Green
}

