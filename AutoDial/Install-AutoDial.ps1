[CmdletBinding()]
param(
    # 由脚本自身在请求管理员权限后传入，不需要手动指定。
    [switch]$Elevated,

    # 保留已安装的账号和加密密码，只升级程序、调度方式和优化参数。
    [switch]$PreserveCredentials
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$taskName = 'AutoDialPPPoE'
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function ConvertFrom-SecureStringToPlainText {
    param([Parameter(Mandatory = $true)][Security.SecureString]$SecureString)

    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecureString)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringUni($pointer)
    }
    finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
    }
}

function Get-OptionalProperty {
    param(
        [Parameter(Mandatory = $true)]$Object,
        [Parameter(Mandatory = $true)][string]$Name,
        $Default
    )

    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) {
        return $Default
    }
    return $property.Value
}

function Resolve-ScriptDataPath {
    param(
        [Parameter(Mandatory = $true)][string]$Directory,
        [Parameter(Mandatory = $true)][string]$Path
    )

    if ([IO.Path]::IsPathRooted($Path)) {
        return [IO.Path]::GetFullPath($Path)
    }
    return [IO.Path]::GetFullPath((Join-Path $Directory $Path))
}

function Build-Config {
    param(
        [Parameter(Mandatory = $true)][string]$ConnectionName,
        [Parameter(Mandatory = $true)][string]$UserName,
        [Parameter(Mandatory = $true)][string]$PasswordFile,
        $ExistingConfig
    )

    $keepExistingTiming = $false
    if ($null -ne $ExistingConfig) {
        $schemaVersion = [int](Get-OptionalProperty -Object $ExistingConfig -Name 'schemaVersion' -Default 0)
        $keepExistingTiming = ($schemaVersion -ge 2)
    }

    $defaults = [ordered]@{
        schemaVersion          = 2
        connectionName         = $ConnectionName
        username               = $UserName
        passwordFile           = $PasswordFile
        startupDelaySeconds    = 2
        checkIntervalSeconds   = 3
        maxCheckIntervalSeconds = 30
        dialTimeoutSeconds     = 45
        retryDelaySeconds      = 5
        maxRetryDelaySeconds   = 300
        logFile                = 'autodial.log'
        logMaxBytes            = 1048576
    }

    if ($keepExistingTiming) {
        foreach ($name in @(
            'startupDelaySeconds',
            'checkIntervalSeconds',
            'maxCheckIntervalSeconds',
            'dialTimeoutSeconds',
            'retryDelaySeconds',
            'maxRetryDelaySeconds',
            'logFile',
            'logMaxBytes'
        )) {
            $defaults[$name] = Get-OptionalProperty -Object $ExistingConfig -Name $name -Default $defaults[$name]
        }
    }
    elseif ($null -ne $ExistingConfig) {
        # 从旧版升级时保留日志位置，但启用新的低负载时序。
        $defaults.logFile = Get-OptionalProperty -Object $ExistingConfig -Name 'logFile' -Default $defaults.logFile
        $defaults.logMaxBytes = Get-OptionalProperty -Object $ExistingConfig -Name 'logMaxBytes' -Default $defaults.logMaxBytes
    }

    return $defaults
}

function Compile-Daemon {
    $frameworkCsc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if (-not (Test-Path -LiteralPath $frameworkCsc)) {
        $frameworkCsc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework\v4.0.30319\csc.exe'
    }
    if (-not (Test-Path -LiteralPath $frameworkCsc)) {
        throw '找不到 Windows 自带的 .NET Framework 编译器，无法生成轻量守护程序。'
    }

    $sourcePath = Join-Path $PSScriptRoot 'AutoDialDaemon.cs'
    $outputPath = Join-Path $PSScriptRoot 'AutoDialDaemon.new.exe'
    if (-not (Test-Path -LiteralPath $sourcePath)) {
        throw "找不到守护程序源代码：$sourcePath"
    }
    if (Test-Path -LiteralPath $outputPath) {
        Remove-Item -LiteralPath $outputPath -Force
    }

    $compilerArguments = @(
        '/nologo',
        '/optimize+',
        '/debug-',
        '/target:winexe',
        '/platform:anycpu',
        '/codepage:65001',
        "/out:$outputPath",
        '/reference:System.dll',
        '/reference:System.Core.dll',
        '/reference:System.Security.dll',
        '/reference:System.Runtime.Serialization.dll',
        $sourcePath
    )

    $previousErrorAction = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $compilerOutput = & $frameworkCsc @compilerArguments 2>&1
        $compilerExitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousErrorAction
    }

    if ($compilerExitCode -ne 0 -or -not (Test-Path -LiteralPath $outputPath)) {
        $details = ($compilerOutput | ForEach-Object { [string]$_ }) -join [Environment]::NewLine
        throw "编译轻量守护程序失败（退出码 $compilerExitCode）。$details"
    }

    return $outputPath
}

function Stop-ExistingDialer {
    $existingTask = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if ($null -ne $existingTask) {
        Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    }

    $pidPath = Join-Path $PSScriptRoot 'autodial.pid'
    if (Test-Path -LiteralPath $pidPath) {
        $savedPid = 0
        if ([int]::TryParse((Get-Content -LiteralPath $pidPath -Raw).Trim(), [ref]$savedPid)) {
            $process = Get-CimInstance Win32_Process -Filter "ProcessId = $savedPid" -ErrorAction SilentlyContinue
            if ($null -ne $process) {
                $isOldWorker = $process.CommandLine -like '*Start-AutoDial.ps1*'
                $isDaemon = $process.Name -ieq 'AutoDialDaemon.exe'
                if ($isOldWorker -or $isDaemon) {
                    Stop-Process -Id $savedPid -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    Start-Sleep -Milliseconds 700
}

if (-not (Test-IsAdministrator)) {
    if ($Elevated) {
        Write-Host '错误：未能取得管理员权限。' -ForegroundColor Red
        exit 1
    }

    $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Elevated' -f $PSCommandPath
    if ($PreserveCredentials) {
        $arguments += ' -PreserveCredentials'
    }

    try {
        $process = Start-Process -FilePath $windowsPowerShell -Verb RunAs -ArgumentList $arguments -PassThru -Wait
    }
    catch {
        Write-Host '安装已取消，或无法请求管理员权限。' -ForegroundColor Red
        exit 1
    }

    if ($process.ExitCode -eq 0) {
        Write-Host '安装程序已完成。' -ForegroundColor Green
        exit 0
    }

    Write-Host "安装失败（退出码 $($process.ExitCode)）。请查看安装窗口中显示的错误。" -ForegroundColor Red
    exit $process.ExitCode
}

$succeeded = $false
$newDaemonPath = $null
try {
    Import-Module ScheduledTasks -ErrorAction Stop
    Add-Type -AssemblyName System.Security
    Add-Type -Path (Join-Path $PSScriptRoot 'RasNative.cs')

    $entries = @([AutoDial.Native.Ras]::GetPhonebookEntries())
    if ($entries.Count -eq 0) {
        throw 'Windows 中还没有拨号连接。请先在「设置 > 网络和 Internet」中创建宽带（PPPoE）连接。'
    }

    $configPath = Join-Path $PSScriptRoot 'config.json'
    $existingConfig = $null
    $encryptedPasswordBytes = $null
    $passwordPath = $null

    if ($PreserveCredentials) {
        if (-not (Test-Path -LiteralPath $configPath)) {
            throw '找不到现有 config.json，无法保留凭据。请改用 Install.cmd 重新安装。'
        }

        $existingConfig = [IO.File]::ReadAllText($configPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
        $connectionName = [string](Get-OptionalProperty -Object $existingConfig -Name 'connectionName' -Default '')
        $userName = [string](Get-OptionalProperty -Object $existingConfig -Name 'username' -Default '')
        $passwordFile = [string](Get-OptionalProperty -Object $existingConfig -Name 'passwordFile' -Default 'password.dpapi')
        $passwordPath = Resolve-ScriptDataPath -Directory $PSScriptRoot -Path $passwordFile

        if ([string]::IsNullOrWhiteSpace($connectionName) -or [string]::IsNullOrWhiteSpace($userName)) {
            throw '现有配置缺少连接名称或账号，无法无损升级。'
        }
        if (-not (Test-Path -LiteralPath $passwordPath)) {
            throw "找不到现有加密密码文件：$passwordPath"
        }
        if (-not ($entries -contains $connectionName)) {
            throw "系统中找不到现有配置使用的拨号连接「$connectionName」。"
        }

        $config = Build-Config -ConnectionName $connectionName -UserName $userName -PasswordFile $passwordFile -ExistingConfig $existingConfig
        Write-Host "保留现有账号与加密密码，升级连接「$connectionName」。" -ForegroundColor Cyan
    }
    else {
        Write-Host ''
        Write-Host '检测到以下 Windows 拨号连接：' -ForegroundColor Cyan
        foreach ($entry in $entries) {
            Write-Host "  - $entry"
        }

        $preferred = if ($entries -contains '宽带连接') { '宽带连接' } elseif ($entries.Count -eq 1) { $entries[0] } else { '' }
        $prompt = if ($preferred) { "连接名称（直接回车使用「$preferred」）" } else { '连接名称' }
        $typedName = (Read-Host $prompt).Trim()
        $connectionName = if ([string]::IsNullOrWhiteSpace($typedName)) { $preferred } else { $typedName }

        $matchedName = @($entries | Where-Object { $_ -eq $connectionName }) | Select-Object -First 1
        if ($null -eq $matchedName) {
            throw "找不到名为「$connectionName」的拨号连接。连接名称必须与上面列出的名称完全一致。"
        }
        $connectionName = [string]$matchedName

        $userName = (Read-Host '宽带账号').Trim()
        if ([string]::IsNullOrWhiteSpace($userName)) {
            throw '宽带账号不能为空。'
        }
        if ($userName.Length -gt 256) {
            throw '宽带账号长度不能超过 256 个字符。'
        }

        $password = $null
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            $firstSecure = Read-Host '宽带密码（输入时不显示）' -AsSecureString
            $secondSecure = Read-Host '再次输入宽带密码' -AsSecureString
            $firstPlain = ConvertFrom-SecureStringToPlainText $firstSecure
            $secondPlain = ConvertFrom-SecureStringToPlainText $secondSecure

            if ($firstPlain.Length -gt 0 -and $firstPlain -ceq $secondPlain) {
                $password = $firstPlain
                $firstSecure.Dispose()
                $secondSecure.Dispose()
                $secondPlain = $null
                break
            }

            $firstSecure.Dispose()
            $secondSecure.Dispose()
            $firstPlain = $null
            $secondPlain = $null
            Write-Host '两次密码不一致或密码为空，请重新输入。' -ForegroundColor Yellow
        }

        if ($null -eq $password) {
            throw '未获得有效的宽带密码。'
        }

        $plainBytes = $null
        try {
            $plainBytes = [Text.Encoding]::UTF8.GetBytes($password)
            $encryptedPasswordBytes = [Security.Cryptography.ProtectedData]::Protect(
                $plainBytes,
                $null,
                [Security.Cryptography.DataProtectionScope]::CurrentUser)
        }
        finally {
            if ($null -ne $plainBytes) {
                [Array]::Clear($plainBytes, 0, $plainBytes.Length)
            }
            $password = $null
        }

        $passwordFile = 'password.dpapi'
        $passwordPath = Join-Path $PSScriptRoot $passwordFile
        $config = Build-Config -ConnectionName $connectionName -UserName $userName -PasswordFile $passwordFile
    }

    # 编译成功后才停止旧进程，避免编译失败导致现有自动拨号失效。
    $newDaemonPath = Compile-Daemon
    Stop-ExistingDialer

    $daemonPath = Join-Path $PSScriptRoot 'AutoDialDaemon.exe'
    if ($null -ne $encryptedPasswordBytes) {
        [IO.File]::WriteAllBytes($passwordPath, $encryptedPasswordBytes)
        [Array]::Clear($encryptedPasswordBytes, 0, $encryptedPasswordBytes.Length)
        $encryptedPasswordBytes = $null
    }

    $json = $config | ConvertTo-Json -Depth 3
    [IO.File]::WriteAllText($configPath, $json + [Environment]::NewLine, $script:Utf8NoBom)

    if (Test-Path -LiteralPath $daemonPath) {
        Remove-Item -LiteralPath $daemonPath -Force
    }
    Move-Item -LiteralPath $newDaemonPath -Destination $daemonPath
    $newDaemonPath = $null

    $currentUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $taskArguments = '--config "{0}"' -f $configPath
    $action = New-ScheduledTaskAction -Execute $daemonPath -Argument $taskArguments -WorkingDirectory $PSScriptRoot
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $currentUser
    $principal = New-ScheduledTaskPrincipal -UserId $currentUser -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -StartWhenAvailable `
        -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -RestartCount 3 `
        -RestartInterval (New-TimeSpan -Minutes 1) `
        -MultipleInstances IgnoreNew `
        -Priority 7

    Register-ScheduledTask `
        -TaskName $taskName `
        -Action $action `
        -Trigger $trigger `
        -Principal $principal `
        -Settings $settings `
        -Description '登录 Windows 后以低负载模式自动拨号，并在断线时重连。' `
        -Force | Out-Null

    Start-ScheduledTask -TaskName $taskName
    Start-Sleep -Seconds 3
    $task = Get-ScheduledTask -TaskName $taskName
    $taskInfo = Get-ScheduledTaskInfo -TaskName $taskName
    if ($task.State -ne 'Running') {
        throw "轻量守护进程没有保持运行。任务结果码：$($taskInfo.LastTaskResult)；请查看 $(Join-Path $PSScriptRoot 'autodial.log')。"
    }

    $succeeded = $true
    Write-Host ''
    Write-Host '安装成功，已启用轻量守护模式。' -ForegroundColor Green
    Write-Host "  拨号连接：$($config.connectionName)"
    Write-Host "  计划任务：$taskName（用户 $currentUser 登录时启动）"
    Write-Host "  启动时序：登录后约 $($config.startupDelaySeconds) 秒首次检查"
    Write-Host "  在线检查：从 $($config.checkIntervalSeconds) 秒逐步放缓到 $($config.maxCheckIntervalSeconds) 秒"
    Write-Host "  失败重试：从 $($config.retryDelaySeconds) 秒逐步延长到 $($config.maxRetryDelaySeconds) 秒"
    Write-Host "  运行日志：$(Join-Path $PSScriptRoot 'autodial.log')"
    Write-Host '  常驻部分不再依赖 PowerShell，且密码仍使用当前 Windows 用户的 DPAPI 密钥加密。'
}
catch {
    Write-Host ''
    Write-Host "安装失败：$($_.Exception.Message)" -ForegroundColor Red
}
finally {
    if ($null -ne $newDaemonPath -and (Test-Path -LiteralPath $newDaemonPath)) {
        Remove-Item -LiteralPath $newDaemonPath -Force -ErrorAction SilentlyContinue
    }
}

if ($succeeded) {
    exit 0
}
exit 1
