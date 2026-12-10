#
# 星海通信 · 客户经营分析场景 —— 一键重建（PowerShell）
#
# 用法：
#   .\run.ps1                 # M 档，seed 42，库名 telecom_demo
#   .\run.ps1 S               # S 档
#   .\run.ps1 M 7             # M 档，seed 7
#   .\run.ps1 L 42 my_db      # L 档，指定库名
#
# 连接参数沿用 libpq 环境变量（PGHOST、PGPORT、PGUSER、PGPASSWORD）。
# 需要 PG 18.6 的 data grant 分支（含身份模型），且当前用户是超级用户。
#
param(
    [string]$Scale = 'M',
    [string]$Seed = '42',
    [string]$Db = 'telecom_demo'
)

$ErrorActionPreference = 'Stop'

switch ($Scale) {
    'S' { $Cust = 20000 }
    'M' { $Cust = 105000 }
    'L' { $Cust = 500000 }
    default { Write-Error "unknown scale: $Scale (use S, M or L)" }
}

$Psql = if ($env:PSQL) { $env:PSQL } else { 'psql' }
$Dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$env:PGOPTIONS = '-c client_min_messages=warning'

Write-Host "== scale=$Scale cust=$Cust seed=$Seed db=$Db"

& $Psql -d $Db -c 'SELECT 1' *> $null
if ($LASTEXITCODE -ne 0) {
    Write-Host "== creating database $Db"
    & $Psql -d postgres -c "CREATE DATABASE `"$Db`""
}

foreach ($f in @('00_schema.sql', '05_comments.sql', '10_dimensions.sql', '20_generate.sql',
                 '30_legacy.sql', '25_indexes.sql', '40_verify.sql', 'permissions.sql')) {
    Write-Host "== $f"
    & $Psql -X -q -v ON_ERROR_STOP=1 -d $Db -v cust=$Cust -v seed=$Seed -v scenario_dir=$Dir -f (Join-Path $Dir $f)
    if ($LASTEXITCODE -ne 0) { throw "failed: $f" }
}

Write-Host "== done: $Db"
