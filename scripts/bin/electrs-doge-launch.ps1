#!/usr/bin/env pwsh
# Start electrs-doge (Electrum + Esplora HTTP) against local Dogecoin Core.
# Index DB: %DOGECOIN_DATA_DIR%\electrs\mainnet  (default F:\DogecoinData\electrs\mainnet)
# Blocks/RPC cookie: %DOGECOIN_DATA_DIR%  (same tree as dogecoind — read-only; never stop Core)
#
# HTTP default is :3003 (not :3000 — that is command.dog/api).
# Electrum TCP :50001 is what dogexplorer DOGEXP_ELECTRUM_SERVERS uses.

param(
    [switch] $Build,
    [switch] $FullMode,   # full index (more disk); default is light until you opt in
    [switch] $NoWindow,   # run in this process (blocking)
    [switch] $Logged      # F:\DogecoinData\dogestack\logs\electrs-doge.log via dogestack-start-logged
)

$ErrorActionPreference = 'Stop'

$ScriptDir = $PSScriptRoot
. (Join-Path $ScriptDir 'dogecoin-env.ps1')

if (-not $env:ELECTRS_REPO) {
    $env:ELECTRS_REPO = (Resolve-Path (Join-Path $ScriptDir '..\..')).Path
}

$repo = $env:ELECTRS_REPO
if (-not (Test-Path -LiteralPath $repo)) {
    Write-Error "ELECTRS_REPO not found: $repo"
}

if (-not $env:DOGECOIN_DATA_DIR) {
    Write-Error 'DOGECOIN_DATA_DIR is not set and F:\DogecoinData was not found. Set DOGECOIN_DATA_DIR before launching.'
}

if (-not $env:ELECTRS_DB_DIR) {
    $env:ELECTRS_DB_DIR = Join-Path $env:DOGECOIN_DATA_DIR 'electrs'
}

function Get-ListenPort([string] $Addr, [int] $Fallback) {
    if ($Addr -match ':(\d+)\s*$') { return [int]$Matches[1] }
    return $Fallback
}

function Test-PortListen([int] $Port) {
    try {
        return [bool](Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1)
    } catch {
        return $false
    }
}

$network = if ($env:ELECTRS_NETWORK) { $env:ELECTRS_NETWORK } else { 'mainnet' }
$daemonDir = $env:DOGECOIN_DATA_DIR
$dbDir = $env:ELECTRS_DB_DIR
$daemonRpc = if ($env:ELECTRS_DAEMON_RPC_ADDR) { $env:ELECTRS_DAEMON_RPC_ADDR } else { '127.0.0.1:22555' }
$electrumAddr = if ($env:ELECTRS_ELECTRUM_ADDR) { $env:ELECTRS_ELECTRUM_ADDR } else { '127.0.0.1:50001' }
$httpAddr = if ($env:ELECTRS_HTTP_ADDR) { $env:ELECTRS_HTTP_ADDR } else { '127.0.0.1:3003' }
$verbosity = if ($env:ELECTRS_VERBOSE) { $env:ELECTRS_VERBOSE } else { '-vvvv' }
$cors = if ($env:ELECTRS_CORS) { $env:ELECTRS_CORS } else { '*' }

# :3000 is command.dog/api — never bind electrs there.
if ($httpAddr -match ':3000\s*$') {
    Write-Host 'ELECTRS_HTTP_ADDR :3000 collides with command.dog API — using 127.0.0.1:3003' -ForegroundColor Yellow
    $httpAddr = '127.0.0.1:3003'
}

function Use-LocalhostBind([string]$Addr, [string]$Fallback) {
    $trimmed = $Addr.Trim()
    if ($trimmed -match '^(?<bindHost>.+):(?<port>\d+)$') {
        $name = $Matches['bindHost'].Trim('[', ']')
        if ($name -eq '0.0.0.0' -or $name -eq '::' -or $name -eq '*') {
            $rewritten = "127.0.0.1:$($Matches['port'])"
            Write-Host "electrs binds localhost only — $trimmed -> $rewritten" -ForegroundColor Yellow
            return $rewritten
        }
        return $trimmed
    }
    return $Fallback
}

$electrumAddr = Use-LocalhostBind $electrumAddr '127.0.0.1:50001'
$httpAddr = Use-LocalhostBind $httpAddr '127.0.0.1:3003'

$electrumPort = Get-ListenPort $electrumAddr 50001
$httpPort = Get-ListenPort $httpAddr 3003
$rpcPort = Get-ListenPort $daemonRpc 22555
$exe = Join-Path $repo 'target\release\electrs.exe'
$daemonSrc = Join-Path $repo 'src\daemon.rs'

function Write-ElectrsPreflight {
    $coreUp = Test-PortListen $rpcPort
    if (-not $coreUp) {
        Write-Host "Dogecoin Core RPC is NOT listening on $daemonRpc" -ForegroundColor Red
        Write-Host "electrs will retry every 3s and index NOTHING until dogecoin-qt is up." -ForegroundColor Yellow
        Write-Host "Leave Core running. Do not stop or reindex Core from this script." -ForegroundColor Yellow
    } else {
        Write-Host "Core RPC $daemonRpc is listening (electrs waits out -28 warmup on its own)." -ForegroundColor DarkGray
    }

    if (Test-Path -LiteralPath $exe) {
        $exeTime = (Get-Item -LiteralPath $exe).LastWriteTime
        if (Test-Path -LiteralPath $daemonSrc) {
            $srcTime = (Get-Item -LiteralPath $daemonSrc).LastWriteTime
            if ($exeTime -lt $srcTime) {
                Write-Host "STALE electrs.exe ($exeTime) is older than src\daemon.rs ($srcTime)" -ForegroundColor Red
                Write-Host "This binary still uses Bitcoin-sized 50k AuxPoW getblockheader gulps and never finishes on Dogecoin Core 1.14." -ForegroundColor Yellow
                Write-Host "Compile, then bounce electrs only (not Core):" -ForegroundColor Yellow
                Write-Host "  cd $repo" -ForegroundColor Cyan
                Write-Host "  cargo build --release" -ForegroundColor Cyan
                Write-Host "  dogestack kill electrs" -ForegroundColor Cyan
                Write-Host "  dogestack launch electrs" -ForegroundColor Cyan
            }
        }
    } else {
        Write-Host "Missing $exe -- compile once before launch." -ForegroundColor Red
    }
}

Write-ElectrsPreflight

function Get-PortOwner([int] $Port) {
    try {
        $conn = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
            Select-Object -First 1
    } catch {
        return $null
    }
    if (-not $conn) { return $null }
    try {
        return Get-Process -Id $conn.OwningProcess -ErrorAction Stop
    } catch {
        return $null
    }
}

$owners = @()
foreach ($owner in @((Get-PortOwner $electrumPort), (Get-PortOwner $httpPort))) {
    if ($null -ne $owner) { $owners += $owner }
}
$foreign = @($owners | Where-Object { $_.ProcessName -ne 'electrs' } | Sort-Object Id -Unique)
if ($foreign.Count -gt 0) {
    $names = ($foreign | ForEach-Object { "$($_.ProcessName) pid $($_.Id)" }) -join ', '
    Write-Error "Electrum :$electrumPort or HTTP :$httpPort is held by $names, not electrs. Refusing to report electrs as already running. This script does not stop that process or Dogecoin Core."
}

$existing = Get-Process -Name electrs -ErrorAction SilentlyContinue
if ($existing -or $owners.Count -gt 0) {
    $pids = @($existing | ForEach-Object { $_.Id }) -join ','
    Write-Host "electrs-doge already running (Electrum :$electrumPort / HTTP :$httpPort) pid=$pids" -ForegroundColor DarkGray
    if ($existing -and (Test-Path -LiteralPath $daemonSrc) -and (Test-Path -LiteralPath $exe)) {
        $exeTime = (Get-Item -LiteralPath $exe).LastWriteTime
        $srcTime = (Get-Item -LiteralPath $daemonSrc).LastWriteTime
        if ($exeTime -lt $srcTime) {
            Write-Host "That process is the stale binary. Kill + relaunch after cargo build --release." -ForegroundColor Red
        }
    }
    exit 0
}

New-Item -ItemType Directory -Path $dbDir -Force | Out-Null
if ($Build) {
    Write-Host 'Building electrs (release)...' -ForegroundColor Yellow
    Push-Location $repo
    cargo build --release
    if ($LASTEXITCODE -ne 0) { Pop-Location; exit $LASTEXITCODE }
    Pop-Location
}

if (-not (Test-Path -LiteralPath $exe)) {
    Write-Error @"
Binary missing: $exe
Compile once (operator): cd $repo && cargo build --release
Or: electrs-doge-launch -Build
"@
}

$cookieArg = @()
if ($env:DOGE_RPC_USERNAME -and $env:DOGE_RPC_PASSWORD) {
    $cookieArg = @('--cookie', "$($env:DOGE_RPC_USERNAME):$($env:DOGE_RPC_PASSWORD)")
}

$extraArgs = @()
$useLightMode = -not $FullMode
if ($env:ELECTRS_FULL_MODE -eq '1' -or $env:ELECTRS_FULL_MODE -eq 'true') {
    $useLightMode = $false
}
if ($env:ELECTRS_LIGHTMODE -eq '0' -or $env:ELECTRS_LIGHTMODE -eq 'false') {
    $useLightMode = $false
}
if ($useLightMode) {
    $extraArgs += '--lightmode'
}
if ($cors) {
    $extraArgs += @('--cors', $cors)
}
if ($env:ELECTRS_EXTRA_ARGS) {
    $extraArgs += ($env:ELECTRS_EXTRA_ARGS -split '\s+' | Where-Object { $_ })
}

$electrsArgs = @(
    $verbosity,
    '--timestamp',
    '--network', $network,
    '--daemon-dir', $daemonDir,
    '--blocks-dir', (Join-Path $daemonDir 'blocks'),
    '--db-dir', $dbDir,
    '--daemon-rpc-addr', $daemonRpc,
    '--electrum-rpc-addr', $electrumAddr,
    '--http-addr', $httpAddr
) + $cookieArg + $extraArgs

Write-Host 'Starting electrs-doge...' -ForegroundColor Cyan
Write-Host "  Repo:       $repo" -ForegroundColor DarkGray
Write-Host "  Core dir:   $daemonDir" -ForegroundColor DarkGray
Write-Host "  Index DB:   $(Join-Path $dbDir $network)" -ForegroundColor DarkGray
Write-Host "  Mode:       $(if ($useLightMode) { 'light (less disk, more Core RPC)' } else { 'full index' })" -ForegroundColor $(if ($useLightMode) { 'Yellow' } else { 'Green' })
Write-Host "  Electrum:   tcp://$electrumAddr" -ForegroundColor Green
Write-Host "  HTTP API:   http://$httpAddr  (esplora; public electrs.command.dog)" -ForegroundColor Green
Write-Host "  Tip-ready:  GET http://$httpAddr/blocks/tip/height" -ForegroundColor Green
Write-Host '              UTXO callers use that height only when it is within 6 blocks of Core getblockcount.' -ForegroundColor DarkGray
Write-Host ''
Write-Host 'dogexplorer (backend/.env):' -ForegroundColor Yellow
Write-Host '  DOGEXP_ADDRESS_API=electrum'
Write-Host "  DOGEXP_ELECTRUM_SERVERS=tcp://$electrumAddr"
Write-Host ''

function Format-ArgLine([string[]] $ArgsIn) {
    ($ArgsIn | ForEach-Object {
        if ($_ -match '\s') { "`"$_`"" } else { $_ }
    }) -join ' '
}

function Format-ArgLinePublic([string[]] $ArgsIn) {
    $skip = $false
    $parts = foreach ($a in $ArgsIn) {
        if ($skip) { $skip = $false; '***'; continue }
        if ($a -eq '--cookie') { $skip = $true; '--cookie'; continue }
        if ($a -match '\s') { "`"$a`"" } else { $a }
    }
    $parts -join ' '
}

$argLine = Format-ArgLine $electrsArgs
$argLinePublic = Format-ArgLinePublic $electrsArgs

Write-Host "  Args:       $argLinePublic" -ForegroundColor DarkGray

if ($Logged) {
    $tee = Join-Path $env:USERPROFILE 'bin\dogestack-start-logged.ps1'
    if (-not (Test-Path -LiteralPath $tee)) {
        $tee = 'C:\Users\jheav\dogestack\command.dog\api\devscripts\dogestack-start-logged.ps1'
    }
    if (-not (Test-Path -LiteralPath $tee)) {
        Write-Error "dogestack-start-logged.ps1 not found (expected $tee)"
    }
    & powershell -NoProfile -ExecutionPolicy Bypass -File $tee `
        -Name 'electrs-doge' `
        -FilePath $exe `
        -WorkingDirectory $repo `
        -WindowTitle 'electrs-doge' `
        -ArgLine $argLine
    $logRoot = if ($env:DOGESTACK_LOG_DIR) { $env:DOGESTACK_LOG_DIR } elseif ($env:DOGECOIN_DATA_DIR) { Join-Path $env:DOGECOIN_DATA_DIR 'dogestack\logs' } else { 'F:\DogecoinData\dogestack\logs' }
    Write-Host "Log: $(Join-Path $logRoot 'electrs-doge.log')" -ForegroundColor DarkGray
} elseif ($NoWindow) {
    Push-Location $repo
    & $exe @electrsArgs
    Pop-Location
} else {
    $quick = Join-Path $env:USERPROFILE 'bin\dogestack-no-quickedit.ps1'
    $consoleBat = Join-Path $env:USERPROFILE 'bin\dogestack-console.bat'
    if (Test-Path -LiteralPath $quick) { & $quick -Title 'electrs-doge' -ExePath $exe }
    $lead = if (Test-Path -LiteralPath $consoleBat) { "call `"$consoleBat`" & " } else { '' }
    Start-Process -FilePath 'cmd.exe' -ArgumentList @(
        '/k',
        "${lead}cd /d `"$repo`" && title electrs-doge && `"$exe`" $argLine"
    ) -WindowStyle Normal
    Write-Host 'Launched electrs-doge in a new window.' -ForegroundColor Green
}
