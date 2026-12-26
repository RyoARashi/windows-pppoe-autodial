[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.json'),

    # 只检查/拨号一次，适合手动诊断；正常自启时不使用此参数。
    [switch]$Once
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:LogPath = Join-Path $PSScriptRoot 'autodial.log'
$script:LogMaxBytes = 1MB
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Get-Setting {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)]$Default
    )

    $property = $Config.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) {
        return $Default
    }

    return $property.Value
}

function Get-IntegerSetting {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][int]$Default,
        [Parameter(Mandatory = $true)][int]$Minimum,
        [Parameter(Mandatory = $true)][int]$Maximum
    )

    $value = Get-Setting -Config $Config -Name $Name -Default $Default
    try {
        $number = [long]$value
    }
    catch {
        throw "配置项 $Name 必须是整数。"
    }

    if ($number -lt $Minimum -or $number -gt $Maximum) {
        throw "配置项 $Name 必须在 $Minimum 到 $Maximum 之间。"
    }

    return [int]$number
}

function Resolve-LocalPath {
    param(
        [Parameter(Mandatory = $true)][string]$BaseDirectory,
        [Parameter(Mandatory = $true)][string]$Path
    )

    if ([System.IO.Path]::IsPathRooted($Path)) {
        return [System.IO.Path]::GetFullPath($Path)
    }

    return [System.IO.Path]::GetFullPath((Join-Path $BaseDirectory $Path))
}

function ConvertTo-LogText {
    param([AllowNull()][string]$Value)

    if ($null -eq $Value) {
        return ''
    }

    return (($Value -replace '[\r\n\t]+', ' ').Trim())
}

function Write-Log {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level,
        [Parameter(Mandatory = $true)][string]$Message
    )

    try {
        $logDirectory = [System.IO.Path]::GetDirectoryName($script:LogPath)
        if (-not [System.IO.Directory]::Exists($logDirectory)) {
            [System.IO.Directory]::CreateDirectory($logDirectory) | Out-Null
        }

        if ([System.IO.File]::Exists($script:LogPath)) {
            $logFile = New-Object System.IO.FileInfo($script:LogPath)
            if ($logFile.Length -ge $script:LogMaxBytes) {
                [System.IO.File]::Copy($script:LogPath, "$($script:LogPath).old", $true)
                [System.IO.File]::WriteAllText($script:LogPath, '', $script:Utf8NoBom)
            }
        }

        $line = '[{0}] [{1}] {2}{3}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, (ConvertTo-LogText $Message), [Environment]::NewLine
        [System.IO.File]::AppendAllText($script:LogPath, $line, $script:Utf8NoBom)
    }
    catch {
        # 日志失败不能中止重拨；计划任务会隐藏运行，因此这里不向控制台写错误。
    }
}

function ConvertTo-NativeArgument {
    param([AllowEmptyString()][string]$Value)

    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') {
        return $Value
    }

    # 按 Windows C 运行库规则转义反斜杠和双引号。
    $escaped = $Value -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}

function Invoke-RasDial {
    param(
        [Parameter(Mandatory = $true)][string]$EntryName,
        [Parameter(Mandatory = $true)][string]$UserName,
        [Parameter(Mandatory = $true)][string]$Password,
        [Parameter(Mandatory = $true)][int]$TimeoutSeconds
    )

    $rasdialPath = Join-Path $env:SystemRoot 'System32\rasdial.exe'
    if (-not [System.IO.File]::Exists($rasdialPath)) {
        throw "找不到系统拨号程序：$rasdialPath"
    }

    $arguments = @(
        (ConvertTo-NativeArgument $EntryName),
        (ConvertTo-NativeArgument $UserName),
        (ConvertTo-NativeArgument $Password)
    ) -join ' '

    $oemEncoding = [System.Text.Encoding]::GetEncoding(
        [System.Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage)

    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $rasdialPath
    $startInfo.Arguments = $arguments
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = $oemEncoding
    $startInfo.StandardErrorEncoding = $oemEncoding

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $startInfo
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()

    try {
        if (-not $process.Start()) {
            throw '无法启动 rasdial.exe。'
        }

        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            try {
                $process.Kill()
                $process.WaitForExit(5000) | Out-Null
            }
            catch {
                # 进程可能刚好在这时退出。
            }

            return [pscustomobject]@{
                Success  = $false
                TimedOut = $true
                ExitCode = $null
                Seconds  = [Math]::Round($stopwatch.Elapsed.TotalSeconds, 1)
                Output   = "拨号超过 $TimeoutSeconds 秒，已终止本次尝试。"
            }
        }

        $standardOutput = $process.StandardOutput.ReadToEnd()
        $standardError = $process.StandardError.ReadToEnd()
        $output = (@($standardOutput, $standardError) -join ' ').Trim()

        return [pscustomobject]@{
            Success  = ($process.ExitCode -eq 0)
            TimedOut = $false
            ExitCode = $process.ExitCode
            Seconds  = [Math]::Round($stopwatch.Elapsed.TotalSeconds, 1)
            Output   = $output
        }
    }
    finally {
        $stopwatch.Stop()
        $process.Dispose()
    }
}

function Get-DialPassword {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not [System.IO.File]::Exists($Path)) {
        throw "找不到加密密码文件：$Path。请重新运行 Install-AutoDial.ps1。"
    }

    $encryptedBytes = [System.IO.File]::ReadAllBytes($Path)
    try {
        $plainBytes = [System.Security.Cryptography.ProtectedData]::Unprotect(
            $encryptedBytes,
            $null,
            [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
    }
    finally {
        [Array]::Clear($encryptedBytes, 0, $encryptedBytes.Length)
    }

    try {
        return [System.Text.Encoding]::UTF8.GetString($plainBytes)
    }
    finally {
        [Array]::Clear($plainBytes, 0, $plainBytes.Length)
    }
}

$mutex = $null
$hasMutex = $false
$exitCode = 0
$pidPath = Join-Path $PSScriptRoot 'autodial.pid'

try {
    Add-Type -AssemblyName System.Security
    Add-Type -Path (Join-Path $PSScriptRoot 'RasNative.cs')

    $ConfigPath = [System.IO.Path]::GetFullPath($ConfigPath)
    if (-not [System.IO.File]::Exists($ConfigPath)) {
        throw "找不到配置文件：$ConfigPath。请先运行 Install-AutoDial.ps1。"
    }

    $configDirectory = [System.IO.Path]::GetDirectoryName($ConfigPath)
    $config = [System.IO.File]::ReadAllText($ConfigPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    if ($null -eq $config) {
        throw '配置文件为空或格式不正确。'
    }

    $connectionName = [string](Get-Setting -Config $config -Name 'connectionName' -Default '')
    $userName = [string](Get-Setting -Config $config -Name 'username' -Default '')
    $passwordFileName = [string](Get-Setting -Config $config -Name 'passwordFile' -Default 'password.dpapi')
    $logFileName = [string](Get-Setting -Config $config -Name 'logFile' -Default 'autodial.log')

    if ([string]::IsNullOrWhiteSpace($connectionName)) {
        throw '配置项 connectionName 不能为空。'
    }
    if ([string]::IsNullOrWhiteSpace($userName)) {
        throw '配置项 username 不能为空。'
    }
    if ([string]::IsNullOrWhiteSpace($passwordFileName)) {
        throw '配置项 passwordFile 不能为空。'
    }
    if ([string]::IsNullOrWhiteSpace($logFileName)) {
        throw '配置项 logFile 不能为空。'
    }

    $settings = [pscustomobject]@{
        StartupDelaySeconds    = Get-IntegerSetting -Config $config -Name 'startupDelaySeconds' -Default 10 -Minimum 0 -Maximum 600
        CheckIntervalSeconds   = Get-IntegerSetting -Config $config -Name 'checkIntervalSeconds' -Default 5 -Minimum 1 -Maximum 3600
        DialTimeoutSeconds     = Get-IntegerSetting -Config $config -Name 'dialTimeoutSeconds' -Default 45 -Minimum 5 -Maximum 600
        RetryDelaySeconds      = Get-IntegerSetting -Config $config -Name 'retryDelaySeconds' -Default 10 -Minimum 1 -Maximum 3600
        MaxRetryDelaySeconds   = Get-IntegerSetting -Config $config -Name 'maxRetryDelaySeconds' -Default 120 -Minimum 1 -Maximum 86400
        LogMaxBytes            = Get-IntegerSetting -Config $config -Name 'logMaxBytes' -Default 1MB -Minimum 65536 -Maximum 104857600
    }

    if ($settings.MaxRetryDelaySeconds -lt $settings.RetryDelaySeconds) {
        throw '配置项 maxRetryDelaySeconds 不能小于 retryDelaySeconds。'
    }

    $passwordPath = Resolve-LocalPath -BaseDirectory $configDirectory -Path $passwordFileName
    $script:LogPath = Resolve-LocalPath -BaseDirectory $configDirectory -Path $logFileName
    $script:LogMaxBytes = $settings.LogMaxBytes

    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hashBytes = $sha256.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($ConfigPath.ToLowerInvariant()))
        $mutexSuffix = ([BitConverter]::ToString($hashBytes)).Replace('-', '').Substring(0, 16)
    }
    finally {
        $sha256.Dispose()
    }

    $mutex = New-Object System.Threading.Mutex($false, "Local\AutoDial-$mutexSuffix")
    try {
        $hasMutex = $mutex.WaitOne(0)
    }
    catch [System.Threading.AbandonedMutexException] {
        $hasMutex = $true
    }

    if (-not $hasMutex) {
        Write-Log -Level INFO -Message '已有一个拨号守护进程在运行，本次启动直接退出。'
        $exitCode = 0
    }
    else {
        [System.IO.File]::WriteAllText($pidPath, [string]$PID, $script:Utf8NoBom)
        Write-Log -Level INFO -Message "拨号程序启动；连接=$connectionName；用户=$userName；PID=$PID。"

        if (-not $Once -and $settings.StartupDelaySeconds -gt 0) {
            Start-Sleep -Seconds $settings.StartupDelaySeconds
        }

        $wasConnected = $false
        $failures = 0
        $firstPass = $true

        while ($firstPass -or -not $Once) {
            $firstPass = $false

            if ([AutoDial.Native.Ras]::IsConnected($connectionName)) {
                if (-not $wasConnected) {
                    Write-Log -Level INFO -Message "连接「$connectionName」当前在线。"
                    $wasConnected = $true
                }

                $failures = 0
                if ($Once) {
                    $exitCode = 0
                    break
                }

                Start-Sleep -Seconds $settings.CheckIntervalSeconds
                continue
            }

            if ($wasConnected) {
                Write-Log -Level WARN -Message "检测到「$connectionName」已断开，准备自动重拨。"
            }
            else {
                Write-Log -Level INFO -Message "「$connectionName」未连接，准备拨号。"
            }
            $wasConnected = $false

            try {
                $password = Get-DialPassword -Path $passwordPath
                try {
                    $dialResult = Invoke-RasDial -EntryName $connectionName -UserName $userName -Password $password -TimeoutSeconds $settings.DialTimeoutSeconds
                }
                finally {
                    $password = $null
                }
            }
            catch {
                $dialResult = [pscustomobject]@{
                    Success  = $false
                    TimedOut = $false
                    ExitCode = $null
                    Seconds  = 0
                    Output   = $_.Exception.Message
                }
            }

            if ($dialResult.Success) {
                Write-Log -Level INFO -Message "拨号命令执行成功，用时 $($dialResult.Seconds) 秒。"
                $wasConnected = $true
                $failures = 0
                if ($Once) {
                    $exitCode = 0
                    break
                }

                Start-Sleep -Seconds 1
                continue
            }

            $failures = [Math]::Min($failures + 1, 8)
            $delay = [int][Math]::Min(
                $settings.MaxRetryDelaySeconds,
                $settings.RetryDelaySeconds * [Math]::Pow(2, $failures - 1))

            $exitDescription = if ($null -eq $dialResult.ExitCode) { '无退出码' } else { "退出码 $($dialResult.ExitCode)" }
            $detail = ConvertTo-LogText $dialResult.Output
            if ($detail.Length -gt 500) {
                $detail = $detail.Substring(0, 500) + '…'
            }
            Write-Log -Level ERROR -Message "拨号失败（$exitDescription，用时 $($dialResult.Seconds) 秒）：$detail；$delay 秒后重试。"

            if ($Once) {
                $exitCode = 1
                break
            }

            Start-Sleep -Seconds $delay
        }
    }
}
catch {
    Write-Log -Level ERROR -Message "程序遇到无法恢复的错误：$($_.Exception.Message)"
    $exitCode = 1
}
finally {
    if ($hasMutex -and $null -ne $mutex) {
        try {
            if ([System.IO.File]::Exists($pidPath) -and
                ([System.IO.File]::ReadAllText($pidPath).Trim() -eq [string]$PID)) {
                [System.IO.File]::Delete($pidPath)
            }
        }
        catch {
        }

        try {
            $mutex.ReleaseMutex()
        }
        catch {
        }
    }

    if ($null -ne $mutex) {
        $mutex.Dispose()
    }
}

exit $exitCode
