param([int]$Port = 18081, [int]$MaxAssets = 30, [switch]$Foreground)
$ErrorActionPreference = 'Stop'
if ($Port -lt 1024 -or $Port -gt 65535) {throw 'Invalid port'}
if ($MaxAssets -lt 1 -or $MaxAssets -gt 200) {throw 'Invalid MaxAssets (1-200)'}
# 调试会话允许选择的照片张数上限，server.cjs 读这个环境变量。
# 必须与 App 侧 kMaxDebugAssets 一致（App 用 --dart-define=DEBUG_MAX_ASSETS=N 覆盖）。
$env:PB_MAX_ASSETS = [string]$MaxAssets
$taskNode = (Get-Command node -ErrorAction Stop).Source
$taskData = Join-Path $PSScriptRoot ('data\live-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Path $taskData -Force | Out-Null
$taskServer = Join-Path $PSScriptRoot 'server.cjs'
$taskConnection = Join-Path $taskData 'connection.json'

# 前台模式：不开隐藏进程，直接在当前窗口跑 node。
# 好处是能看见输出、Ctrl+C 就能停；代价是窗口不能关，关了服务就没了。
if ($Foreground) {
    # 连接码先在这里生成，再通过环境变量交给 server.cjs ——
    # 屏幕上印的码必须与服务实际校验的码是同一个。
    $pairCode = Get-Random -Minimum 100000 -Maximum 1000000
    $controlHex = -join (1..64 | ForEach-Object { '0123456789abcdef'[(Get-Random -Maximum 16)] })
    $env:PB_PAIR_TOKEN = [string]$pairCode
    $env:PB_CONTROL_TOKEN = $controlHex
    # 先把 latest.json 指到本次会话，电脑端的工具/脚本才找得到连接文件
    $taskLatest = @{connectionFile=$taskConnection;pid=$PID} | ConvertTo-Json
    [IO.File]::WriteAllText((Join-Path $PSScriptRoot 'data\latest.json'), $taskLatest, [Text.UTF8Encoding]::new($false))
    $taskAddresses = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object {$_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*'} | Select-Object -ExpandProperty IPAddress)
    Write-Output 'Debug bridge (foreground mode) - keep this window open.'
    foreach ($taskAddress in $taskAddresses) {Write-Output ('Phone address: http://' + $taskAddress + ':' + $Port)}
    Write-Output ('Connection code: ' + $pairCode)
    Write-Output ('Max assets: ' + $MaxAssets)
    Write-Output ('Connection file: ' + $taskConnection)
    Write-Output 'Press Ctrl+C to stop.'
    Write-Output ''
    & $taskNode $taskServer $Port $taskData
    exit $LASTEXITCODE
}

$taskProcess = Start-Process -FilePath $taskNode -ArgumentList @(('"' + $taskServer + '"'), $Port, ('"' + $taskData + '"')) -WindowStyle Hidden -PassThru -RedirectStandardOutput (Join-Path $taskData 'bridge.log') -RedirectStandardError (Join-Path $taskData 'bridge-error.log')
for ($taskTry = 0; $taskTry -lt 25; $taskTry++) {
    if (Test-Path -LiteralPath $taskConnection) {break}
    Start-Sleep -Milliseconds 200
}
if (!(Test-Path -LiteralPath $taskConnection)) {throw ('Debug bridge did not start. See ' + (Join-Path $taskData 'bridge-error.log'))}
$taskInfo = Get-Content -LiteralPath $taskConnection -Raw | ConvertFrom-Json
$taskLatest = @{connectionFile=$taskConnection;pid=$taskProcess.Id} | ConvertTo-Json
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'data\latest.json'), $taskLatest, [Text.UTF8Encoding]::new($false))
$taskAddresses = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object {$_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*'} | Select-Object -ExpandProperty IPAddress)
Write-Output 'Debug bridge started (separate from the backup receiver).'
foreach ($taskAddress in $taskAddresses) {Write-Output ('Phone address: http://' + $taskAddress + ':' + $Port)}
Write-Output ('Connection code: ' + $taskInfo.pairToken)
Write-Output ('Connection file: ' + $taskConnection)
Write-Output ('Expires: ' + [DateTimeOffset]::FromUnixTimeMilliseconds($taskInfo.expiresAt).ToLocalTime())
