# Runs the whole project in the documented order and saves each output in .\results
# Usage:   powershell -ExecutionPolicy Bypass -File .\run_all.ps1 -Reset
# -Reset deletes the database OlistDW_Project first (needed when it already exists).
param(
    [string]$Server = '.',
    [switch]$Reset
)

$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
New-Item -ItemType Directory -Force results | Out-Null

$scripts = @(
    'sql\01_setup.sql', 'sql\02_tables.sql', 'sql\03_etl.sql', 'sql\04_views.sql',
    'sql\05_load.sql', 'sql\06_tests.sql', 'sql\07_analysis.sql', 'sql\08_track_b.sql'
)
if ($Reset) { $scripts = @('sql\00_reset.sql') + $scripts }

foreach ($script in $scripts) {
    $output = Join-Path 'results' ([IO.Path]::GetFileNameWithoutExtension($script) + '.txt')
    Write-Host "Running $script"
    # -I: QUOTED_IDENTIFIER on. -b: stop on error. -C: trust the local server certificate.
    sqlcmd -S $Server -E -C -I -b -f 65001 -W -s '|' -i $script -o $output
    if ($LASTEXITCODE -ne 0) {
        Write-Host "FAILED: $script  (see $output)" -ForegroundColor Red
        Get-Content $output -Tail 20
        exit 1
    }
}
Write-Host 'ALL SCRIPTS PASSED' -ForegroundColor Green
