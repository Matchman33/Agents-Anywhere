[CmdletBinding()]
param([switch]$CheckOnly)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$project = Join-Path $repo 'connector'

function Find-AppShortcut([string]$shortcutName, [string]$executableName) {
    $shell = New-Object -ComObject WScript.Shell
    foreach ($folder in 'Programs', 'CommonPrograms', 'DesktopDirectory', 'CommonDesktopDirectory') {
        $dir = [Environment]::GetFolderPath($folder)
        if (!$dir -or !(Test-Path -LiteralPath $dir)) { continue }
        foreach ($link in Get-ChildItem -LiteralPath $dir -Recurse -Filter $shortcutName -ErrorAction SilentlyContinue) {
            $exe = $shell.CreateShortcut($link.FullName).TargetPath
            if ($exe -and (Split-Path -Leaf $exe) -eq $executableName -and (Test-Path -LiteralPath $exe -PathType Leaf)) {
                return $exe
            }
        }
    }
}

function Get-RunningApps {
    # Electron single-instance handoff would otherwise keep the old environment.
    foreach ($exe in $desktopExe, $workbenchExe, $plusExe) {
        if (!$exe) { continue }
        $name = [IO.Path]::GetFileNameWithoutExtension($exe)
        if (Get-Process -Name $name -ErrorAction SilentlyContinue | Where-Object {
            $_.SessionId -eq $sessionId -and $_.Path -eq $exe
        }) {
            [IO.Path]::GetFileNameWithoutExtension($exe).Replace('ChatGPT', 'Codex Desktop').Replace('codex-plus-plus', 'Codex++')
        }
    }
}

function Initialize-Connector {
    $python = Join-Path $project '.venv\Scripts\python.exe'
    $cli = Join-Path $project '.venv\Scripts\anywhere-cli.exe'
    if (!(Test-Path -LiteralPath (Join-Path $project 'connector\runtimes\codex\sdk\shared_transport.py'))) {
        throw '请从包含共享连接修复的 Agents Anywhere 仓库运行此脚本。'
    }
    $uv = Get-ChildItem -Path (Join-Path (Split-Path -Parent $workbenchExe) 'resources\uv\win32-*\uv.exe') -ErrorAction SilentlyContinue | Select-Object -First 1
    if (!$uv) { $uv = Get-Command uv.exe -ErrorAction SilentlyContinue }
    if (!$uv) { throw '缺少 uv，请用官网安装包修复 Agents Anywhere 后再运行。' }
    $uvPath = if ($uv -is [IO.FileInfo]) { $uv.FullName } else { $uv.Source }
    $env:UV_PROJECT_ENVIRONMENT = Join-Path $project '.venv'
    Write-Host '正在检查本机 Connector，首次运行可能需要下载依赖。'
    & $uvPath sync --project $project --inexact --no-dev --quiet
    if ($LASTEXITCODE -ne 0 -or !(Test-Path -LiteralPath $cli)) {
        throw 'Connector 初始化失败。请检查上方下载或安装错误后重试。'
    }
    & $python -I -c "from pathlib import Path; import sys; from connector.runtimes.codex.sdk import shared_transport; assert Path(shared_transport.__file__).resolve().is_relative_to(Path(sys.argv[1]).resolve())" $project
    if ($LASTEXITCODE -ne 0) { throw '本机 Python 环境未加载此仓库里的新版 Connector。' }
    Remove-Item Env:UV_PROJECT_ENVIRONMENT
    $env:WORKBENCH_CONNECTOR_CLI = $cli
    $env:WORKBENCH_CONNECTOR_DIR = $project
}

function Start-SharedServer {
    # Select an unused loopback port; verify the new process owns it before launching either app.
    $reservation = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $reservation.Start()
    try { $port = $reservation.LocalEndpoint.Port } finally { $reservation.Stop() }
    $url = "ws://127.0.0.1:$port"
    $child = Start-Process -FilePath $codexCli -ArgumentList @('app-server', '--listen', $url) -WindowStyle Hidden -PassThru
    try {
        $deadline = [DateTime]::UtcNow.AddSeconds(30)
        do {
            if ($child.HasExited) { throw "Codex app-server 启动失败（退出码 $($child.ExitCode)）。" }
            $listener = Get-NetTCPConnection -LocalAddress '127.0.0.1' -LocalPort $port -State Listen -ErrorAction SilentlyContinue
            if ($listener.OwningProcess -eq $child.Id) {
                $env:CODEX_APP_SERVER_WS_URL = $url
                return $child
            }
            Start-Sleep -Milliseconds 200
        } while ([DateTime]::UtcNow -lt $deadline)
        throw '等待 Codex app-server 开始监听超时。'
    } catch {
        if (!$child.HasExited) { $child.Kill() }
        throw
    }
}

function Start-ActivationEnvironment {
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = Join-Path $project '.venv\Scripts\python.exe'
    $info.Arguments = '-I "' + (Join-Path $repo 'scripts\codex-package-environment.py') + '"'
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $helper = [Diagnostics.Process]::Start($info)
    try {
        $ready = $helper.StandardOutput.ReadLineAsync()
        if (!$ready.Wait(10000) -or $ready.Result -ne 'ready') { throw '无法为 Windows 打包应用准备临时共享地址。' }
        return $helper
    } catch {
        $helper.StandardInput.Close()
        $helper.Dispose()
        throw
    }
}

function Wait-AppConnection([string]$label, [string]$exe, [int]$port) {
    $deadline = [DateTime]::UtcNow.AddMinutes(3)
    Write-Host "正在等 $label 连接共享服务。"
    do {
        if ($server.HasExited) { throw '等待客户端时共享服务已退出。' }
        $connections = Get-NetTCPConnection -RemoteAddress '127.0.0.1' -RemotePort $port -State Established -ErrorAction SilentlyContinue
        foreach ($connection in $connections) {
            $processId = $connection.OwningProcess
            # Desktop uses an Electron utility process. The Connector uses a Python
            # bridge below the workbench process. Check the actual client-side socket.
            while ($processId -gt 0) {
                $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$processId" -ErrorAction SilentlyContinue
                if (!$proc -or $proc.SessionId -ne $sessionId) { break }
                if ($proc.ExecutablePath -eq $exe) { Write-Host "$label 已连接共享服务。"; return }
                if ($proc.ParentProcessId -eq $processId) { break }
                $processId = $proc.ParentProcessId
            }
        }
        Start-Sleep -Seconds 1
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "$label 在三分钟内没有连接共享服务。请查看应用启动提示。"
}

$sessionId = (Get-Process -Id $PID).SessionId
$mutex = [Threading.Mutex]::new($false, 'Local\AgentsAnywhere-SharedCodexLauncher')
$ownsMutex = $false
$server = $null
try {
    try { $ownsMutex = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $ownsMutex = $true }
    if (!$ownsMutex) { Write-Host '共享启动器已打开，请使用原来的窗口。'; return }
    $workbenchExe = Find-AppShortcut 'Agents Anywhere.lnk' 'Agents Anywhere.exe'
    if (!$workbenchExe) { throw '请安装官网 Windows 版 Agents Anywhere，保留开始菜单快捷方式，再双击本脚本。' }
    $plusExe = Find-AppShortcut 'Codex++.lnk' 'codex-plus-plus.exe'
    if ($plusExe) { Write-Host "将通过 Codex++ 打开 Codex Desktop  $plusExe" }
    $package = Get-AppxPackage -Name OpenAI.Codex | Select-Object -First 1
    if (!$package) { throw '请先安装 Windows 版 Codex Desktop，再双击本脚本。' }
    $app = (Get-AppxPackageManifest $package).Package.Applications.Application | Where-Object Id -eq 'App' | Select-Object -First 1
    if (!$app.Executable) { throw 'Codex Desktop 安装包中缺少桌面程序入口。' }
    $desktopExe = Join-Path $package.InstallLocation $app.Executable
    $codexCli = Join-Path (Split-Path -Parent $desktopExe) 'resources\codex.exe'
    if (!(Test-Path -LiteralPath $codexCli)) { throw '缺少 Codex Desktop 自带的 codex.exe，请修复安装后重试。' }

    if (!$CheckOnly) {
        $running = @(Get-RunningApps)
        if ($running.Count) {
            Write-Host "请先保存当前工作，然后退出 $($running -join ' 和 ')。Agents Anywhere 请右键托盘图标选择「退出」。"
            Write-Host '启动器会等待，退出完成后自动继续。'
            while (@(Get-RunningApps).Count) { Start-Sleep -Seconds 1 }
        }
    }
    Initialize-Connector
    Remove-Item Env:CODEX_APP_SERVER_FORCE_CLI -ErrorAction SilentlyContinue
    $server = Start-SharedServer
    Write-Host "共享服务已启动  $env:CODEX_APP_SERVER_WS_URL"
    @'
import json
import os
from websockets.sync.client import connect

url = os.environ["CODEX_APP_SERVER_WS_URL"]
with connect(url, proxy=None) as first, connect(url, proxy=None) as second:
    for index, client in enumerate((first, second)):
        info = {"name": f"aa_launcher_check_{index}", "version": "1"}
        client.send(json.dumps({"id": 1, "method": "initialize", "params": {"clientInfo": info}}))
        response = json.loads(client.recv(timeout=10))
        if response.get("id") != 1 or "result" not in response:
            raise RuntimeError(response.get("error", "unexpected app-server response"))
'@ | & (Join-Path $project '.venv\Scripts\python.exe') -I -
    if ($LASTEXITCODE -ne 0) { throw '共享服务协议自检失败。' }
    if ($CheckOnly) {
        Write-Host 'Codex、Agents Anywhere、Connector 和共享服务自检通过。'
        return
    }
    Write-Host '首次使用时，请按两个应用内的提示登录，并在 Agents Anywhere 中连接本机设备。'
    $port = ([Uri]$env:CODEX_APP_SERVER_WS_URL).Port
    $activation = $null
    try {
        if ($plusExe) {
            $activation = Start-ActivationEnvironment
            Start-Process -FilePath $plusExe -WorkingDirectory (Split-Path -Parent $plusExe)
            Write-Host '如果 Codex++ 显示管理窗口，请照常在里面启动 Codex。'
        } else {
            Start-Process -FilePath $desktopExe -WorkingDirectory (Split-Path -Parent $desktopExe)
        }
        Wait-AppConnection 'Codex Desktop' $desktopExe $port
    } finally {
        if ($activation) {
            $activation.StandardInput.Close()
            $activation.WaitForExit()
            $cleanupFailed = $activation.ExitCode -ne 0
            $activation.Dispose()
            if ($cleanupFailed) { throw '恢复 Windows 临时启动环境失败。' }
        }
    }
    Start-Process -FilePath $workbenchExe -WorkingDirectory (Split-Path -Parent $workbenchExe)
    Wait-AppConnection 'Agents Anywhere Connector' $workbenchExe $port
    Write-Host '使用期间请保留此窗口，可以最小化。相关应用都退出后，共享服务会自动关闭。'
    Start-Sleep -Seconds 3
    while (@(Get-RunningApps).Count) {
        if ($server.HasExited) { throw "共享服务意外退出（退出码 $($server.ExitCode)），请重新运行启动器。" }
        Start-Sleep -Seconds 2
    }
} catch {
    Write-Host $_.Exception.Message -ForegroundColor Red
    exit 1
} finally {
    if ($server -and !$server.HasExited) { $server.Kill(); $server.WaitForExit() }
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
