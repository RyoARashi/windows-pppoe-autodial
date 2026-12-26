[CmdletBinding()]
param(
    # 由脚本自身在请求管理员权限后传入，不需要手动指定。
    [switch]$Elevated
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$taskName = 'AutoDialPPPoE'

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-IsAdministrator)) {
    if ($Elevated) {
        Write-Host '错误：未能取得管理员权限。' -ForegroundColor Red
        exit 1
    }

    $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Elevated' -f $PSCommandPath
    try {
        $process = Start-Process -FilePath $windowsPowerShell -Verb RunAs -ArgumentList $arguments -PassThru -Wait
    }
    catch {
        Write-Host '卸载已取消，或无法请求管理员权限。' -ForegroundColor Red
        exit 1
    }

    if ($process.ExitCode -eq 0) {
        Write-Host '卸载程序已完成。' -ForegroundColor Green
        exit 0
    }

    Write-Host "卸载失败（退出码 $($process.ExitCode)）。" -ForegroundColor Red
    exit $process.ExitCode
}

$succeeded = $false
try {
    Import-Module ScheduledTasks -ErrorAction Stop

    $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if ($null -ne $task) {
        Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        Write-Host "已删除计划任务：$taskName"
    }
    else {
        Write-Host '计划任务本来就不存在，继续清理本地文件。'
    }

    $pidPath = Join-Path $PSScriptRoot 'autodial.pid'
    if (Test-Path -LiteralPath $pidPath) {
        $savedPid = [int]((Get-Content -LiteralPath $pidPath -Raw).Trim())
        $process = Get-CimInstance Win32_Process -Filter "ProcessId = $savedPid" -ErrorAction SilentlyContinue
        if ($null -ne $process -and (
                $process.CommandLine -like '*Start-AutoDial.ps1*' -or
                $process.Name -ieq 'AutoDialDaemon.exe')) {
            Stop-Process -Id $savedPid -Force -ErrorAction SilentlyContinue
            Write-Host "已停止拨号进程：PID $savedPid"
        }
    }

    $generatedFiles = @(
        'autodial.pid',
        'password.dpapi',
        'config.json',
        'AutoDialDaemon.exe',
        'AutoDialDaemon.new.exe',
        'autodial.log',
        'autodial.log.old'
    )
    foreach ($name in $generatedFiles) {
        $path = Join-Path $PSScriptRoot $name
        if (Test-Path -LiteralPath $path) {
            Remove-Item -LiteralPath $path -Force
        }
    }

    Write-Host '卸载完成；已删除本脚本生成的加密密码、配置和日志。脚本源文件仍然保留。' -ForegroundColor Green
    $succeeded = $true
}
catch {
    Write-Host "卸载失败：$($_.Exception.Message)" -ForegroundColor Red
}

if ($succeeded) {
    exit 0
}
exit 1
