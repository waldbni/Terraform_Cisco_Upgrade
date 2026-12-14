#Requires -Version 5.1
<#
    Shared functions for the ISR 4K IOS-XE upgrade (Terraform + PowerShell).
    SSH through the OpenSSH client built into Windows (ssh.exe, scp.exe): no modules to install.
    Written for Windows PowerShell 5.1 (also runs in PowerShell 7).

    Rules kept by every function:
      - Logs go to stderr and to the log file, never to stdout
        (stdout carries the JSON answer for Terraform's external data source).
      - Credentials come from ISR_USERNAME / ISR_PASSWORD and are never written anywhere.
#>

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
$WarningPreference     = 'SilentlyContinue'

$script:LogFile = $null

# Image family in the file name, per model.
$script:ModelFamily = @{
    'ISR4221' = 'isr4200'
    'ISR4321' = 'isr4300'
    'ISR4331' = 'isr4300'
    'ISR4351' = 'isr4300'
    'ISR4431' = 'isr4400'
    'ISR4451' = 'isr4400'
    'ISR4461' = 'isr4400v2'
}

# System-info snapshot: every command is saved, before and after the upgrade.
$script:SnapshotCommands = [ordered]@{
    version     = 'show version'
    inventory   = 'show inventory'
    platform    = 'show platform'
    resources   = 'show platform resources'
    environment = 'show environment'
    alarms      = 'show facility-alarm status'
    cpu         = 'show processes cpu sorted | exclude 0.00'
    memory      = 'show memory statistics'
    bootvar     = 'show bootvar'
    bootflash   = 'dir bootflash:'
    licence     = 'show license summary'
    ipint       = 'show ip interface brief'
    routes      = 'show ip route summary'
    ospf        = 'show ip ospf neighbor'
    bgp         = 'show bgp all summary'
    eigrp       = 'show ip eigrp neighbors'
    hsrp        = 'show standby brief'
    crypto      = 'show crypto session'
    cdp         = 'show cdp neighbors'
    logging     = 'show logging'
}

# --------------------------------------------------------------------------- logging and parameters
function Write-Log {
    param([string]$Message, [ValidateSet('INFO', 'WARN', 'ERROR', 'OK')][string]$Level = 'INFO')
    $line = '[{0}] {1,-5} {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    [Console]::Error.WriteLine($line)
    if ($script:LogFile) { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 }
}

function Read-IsrParams {
    <# Terraform external data source: JSON on stdin {"params": "<json>"}. local-exec: env ISR_PARAMS. #>
    param([switch]$External)
    if ($External) {
        $raw = [Console]::In.ReadToEnd()
        $query = $raw | ConvertFrom-Json
        return ($query.params | ConvertFrom-Json)
    }
    if (-not $env:ISR_PARAMS) { throw 'ISR_PARAMS is not set: run this script through Terraform.' }
    return ($env:ISR_PARAMS | ConvertFrom-Json)
}

function Write-TerraformResult {
    <# The external data source needs one flat JSON object of strings on stdout. #>
    param([System.Collections.IDictionary]$Result)
    $flat = [ordered]@{}
    foreach ($key in $Result.Keys) { $flat[$key] = [string]$Result[$key] }
    [Console]::Out.Write(($flat | ConvertTo-Json -Compress))
}

function Initialize-IsrFolders {
    param($P, [string]$Step)
    foreach ($dir in @($P.backup_path, $P.snapshot_path)) {
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $script:LogFile = Join-Path $P.snapshot_path ("{0}_{1}_{2}.log" -f ($P.router_ip -replace '[.:]', '-'), $stamp, $Step)
    return [pscustomobject]@{ Stamp = $stamp; LogFile = $script:LogFile }
}

function ConvertTo-NormalBuild {
    <# 17.09.04a -> 17.9.4a, so "show version" and file names compare equal. #>
    param([string]$Build)
    $parts = foreach ($part in ($Build.Trim().ToLower() -split '\.')) {
        if ($part -match '^(\d+)(\D*)$') { '{0}{1}' -f [int]$Matches[1], $Matches[2] } else { $part }
    }
    return ($parts -join '.')
}

function Get-NamePart {
    param([string]$Text)
    return ($Text -replace '[^A-Za-z0-9_-]', '-')
}

# --------------------------------------------------------------------------- SSH session
# Uses only what Windows ships: the OpenSSH client (ssh.exe, scp.exe) in
# C:\Windows\System32\OpenSSH. The password reaches ssh/scp through askpass.cmd,
# which prints ISR_PASSWORD from the environment: it is never on a command line or on disk.

function Assert-IsrCredential {
    if (-not $env:ISR_USERNAME -or -not $env:ISR_PASSWORD) {
        throw 'Set ISR_USERNAME and ISR_PASSWORD before running Terraform (. .\scripts\Set-IsrCredential.ps1).'
    }
}

function Get-OpenSshTool {
    <# Full path of ssh.exe or scp.exe from the Windows OpenSSH client. #>
    param([ValidateSet('ssh.exe', 'scp.exe')][string]$Name)
    foreach ($dir in @("$env:WINDIR\System32\OpenSSH", "$env:WINDIR\Sysnative\OpenSSH")) {
        $path = Join-Path $dir $Name
        if (Test-Path -LiteralPath $path) { return $path }
    }
    $cmd = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    throw "$Name not found. Turn on the Windows OpenSSH client: Settings > Apps > Optional features > OpenSSH Client (or, as admin: Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0)."
}

function Get-OpenSshVersion {
    <# Major.minor of the OpenSSH client, e.g. 8.1 or 9.5. #>
    $r = Invoke-IsrNative -FilePath (Get-OpenSshTool 'ssh.exe') -Arguments '-V' -TimeoutSec 15
    $m = [regex]::Match($r.StdErr + $r.StdOut, 'OpenSSH[^\d]*(\d+)\.(\d+)')
    if ($m.Success) { return [version]('{0}.{1}' -f $m.Groups[1].Value, $m.Groups[2].Value) }
    return [version]'0.0'
}

function Get-IsrAskPassPath {
    <# askpass.cmd next to this module, as an 8.3 short path so spaces in the folder do not matter. #>
    $path = Join-Path $PSScriptRoot 'askpass.cmd'
    if (-not (Test-Path -LiteralPath $path)) { throw "askpass.cmd is missing from $PSScriptRoot." }
    try {
        $short = (New-Object -ComObject Scripting.FileSystemObject).GetFile($path).ShortPath
        if ($short) { return $short }
    }
    catch { }
    return $path
}

function New-IsrSshStartInfo {
    <# ProcessStartInfo for ssh.exe or scp.exe with the askpass environment set. #>
    param([string]$FilePath, [string]$Arguments, [string]$WorkingDirectory = '')
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
    $psi.EnvironmentVariables['SSH_ASKPASS'] = Get-IsrAskPassPath
    $psi.EnvironmentVariables['SSH_ASKPASS_REQUIRE'] = 'force'   # OpenSSH 8.4 and later
    $psi.EnvironmentVariables['DISPLAY'] = 'localhost:0'          # older OpenSSH uses askpass only with DISPLAY set
    return $psi
}

function Get-IsrSshOptions {
    param($P)
    $opts = '-o StrictHostKeyChecking=accept-new -o NumberOfPasswordPrompts=1 -o ConnectTimeout=30 -o ServerAliveInterval=30 -o ServerAliveCountMax=4'
    return ('{0} -o User="{1}"' -f $opts, $env:ISR_USERNAME)
}

function Invoke-IsrNative {
    <# Runs ssh.exe / scp.exe to the end and returns exit code, stdout and stderr. #>
    param([string]$FilePath, [string]$Arguments, [int]$TimeoutSec = 60, [string]$WorkingDirectory = '')
    $proc = [System.Diagnostics.Process]::Start((New-IsrSshStartInfo -FilePath $FilePath -Arguments $Arguments -WorkingDirectory $WorkingDirectory))
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    $proc.StandardInput.Close()
    if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
        try { $proc.Kill() } catch { }
        throw "$([IO.Path]::GetFileName($FilePath)) did not finish within $TimeoutSec s."
    }
    $proc.WaitForExit()
    return [pscustomobject]@{ ExitCode = $proc.ExitCode; StdOut = $outTask.Result; StdErr = $errTask.Result }
}

function Start-IsrShell {
    <#
        Interactive ssh.exe session (-tt) with redirected stdin/stdout.
        Returns an object with Read() (non-blocking, '' when nothing new), WriteLine() and Dispose(),
        the same shape the command functions below use.
    #>
    param($P)
    $sshArgs = '-tt -p {0} {1} {2}' -f [int]$P.ssh_port, (Get-IsrSshOptions -P $P), $P.router_ip
    $proc = [System.Diagnostics.Process]::Start((New-IsrSshStartInfo -FilePath (Get-OpenSshTool 'ssh.exe') -Arguments $sshArgs))
    $shell = [pscustomobject]@{
        Process = $proc
        Buffer  = New-Object char[] 65536
        Pending = $null
        ErrTask = $proc.StandardError.ReadToEndAsync()
        Closed  = $false
    }
    $shell.Pending = $proc.StandardOutput.ReadAsync($shell.Buffer, 0, $shell.Buffer.Length)

    Add-Member -InputObject $shell -MemberType ScriptMethod -Name ErrorText -Value {
        if ($this.Process.HasExited -and $this.ErrTask.Wait(2000)) { return (($this.ErrTask.Result -replace '\s+', ' ').Trim()) }
        return ''
    }
    Add-Member -InputObject $shell -MemberType ScriptMethod -Name Read -Value {
        if ($this.Closed) { throw "SSH session closed. $($this.ErrorText())" }
        if (-not $this.Pending.IsCompleted) { return '' }
        $n = $this.Pending.Result
        if ($n -le 0) {
            $this.Closed = $true
            throw "SSH session closed. $($this.ErrorText())"
        }
        $text = [string]::new($this.Buffer, 0, $n)
        $this.Pending = $this.Process.StandardOutput.ReadAsync($this.Buffer, 0, $this.Buffer.Length)
        return ($text -replace '\x1b\[[0-9;?]*[A-Za-z]', '')
    }
    Add-Member -InputObject $shell -MemberType ScriptMethod -Name WriteLine -Value {
        param([string]$Line)
        if ($this.Process.HasExited) { throw "SSH session closed. $($this.ErrorText())" }
        $this.Process.StandardInput.Write($Line + "`r")
        $this.Process.StandardInput.Flush()
    }
    Add-Member -InputObject $shell -MemberType ScriptMethod -Name Dispose -Value {
        try {
            if (-not $this.Process.HasExited) {
                $this.Process.StandardInput.Write("exit`r")
                $this.Process.StandardInput.Flush()
                if (-not $this.Process.WaitForExit(3000)) { $this.Process.Kill() }
            }
        }
        catch { }
        try { $this.Process.Dispose() } catch { }
    }
    return $shell
}

function Read-IsrUntil {
    <# Reads the shell until $Pattern matches what came after the last answered prompt. #>
    param($Router, [string]$Pattern, [int]$TimeoutSec = 120, [System.Collections.IDictionary]$Answers = @{})
    $buffer = New-Object System.Text.StringBuilder
    $answeredAt = 0
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $chunk = $Router.Stream.Read()
        if ($chunk) {
            [void]$buffer.Append($chunk)
            $text = $buffer.ToString()
            $tail = $text.Substring($answeredAt)
            $answered = $false
            foreach ($prompt in $Answers.Keys) {
                if ($tail -match $prompt) {
                    $Router.Stream.WriteLine([string]$Answers[$prompt])
                    $answeredAt = $text.Length
                    $answered = $true
                    break
                }
            }
            if ($answered) { continue }
            if ($tail -match $Pattern) { return $text }
        }
        else {
            Start-Sleep -Milliseconds 250
        }
    }
    $seen = $buffer.ToString()
    $last = if ($seen.Length -gt 400) { $seen.Substring($seen.Length - 400) } else { $seen }
    throw "No answer from the router after $TimeoutSec s. Last output: $last"
}

function Connect-IsrRouter {
    <# Signs in, checks the prompt is privileged (#), sets terminal length 0. #>
    param($P, [int]$Retries = 1, [int]$DelaySec = 30)
    Assert-IsrCredential
    for ($attempt = 1; $attempt -le $Retries; $attempt++) {
        try {
            $stream = Start-IsrShell -P $P
            $router = [pscustomobject]@{ Stream = $stream; Hostname = ''; PromptRegex = '' }

            # A prompt is a last line like HOST# or HOST> (a banner of ##### does not count).
            $banner = Read-IsrUntil -Router $router -Pattern '(?:^|\n)[^\s>#]+[>#]\s*$' -TimeoutSec 30
            $last = (($banner -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -Last 1).Trim()
            if ($last -notmatch '^(?<host>[^\s>#]+)(?<mode>[>#])$') { throw "Cannot read the router prompt: '$last'" }
            if ($Matches['mode'] -eq '>') {
                Disconnect-IsrRouter $router
                throw "Signed in at user level ('$last'). This procedure needs an account that lands at privilege 15 (prompt #), with no enable."
            }
            $router.Hostname = $Matches['host']
            $router.PromptRegex = '(?m)^' + [regex]::Escape($router.Hostname) + '(\([^)]*\))?#\s*$'
            [void](Invoke-IsrCommand -Router $router -Command 'terminal length 0')
            [void](Invoke-IsrCommand -Router $router -Command 'terminal width 0')
            Write-Log "Connected to $($router.Hostname) ($($P.router_ip))"
            return $router
        }
        catch {
            if ($_.Exception.Message -like 'Signed in at user level*') { throw }
            Write-Log "SSH attempt $attempt/$Retries to $($P.router_ip) failed: $($_.Exception.Message)" 'WARN'
            if ($attempt -ge $Retries) { throw "Cannot open SSH to $($P.router_ip): $($_.Exception.Message)" }
            Start-Sleep -Seconds $DelaySec
        }
    }
}

function Disconnect-IsrRouter {
    param($Router)
    try { if ($Router.Stream) { $Router.Stream.Dispose() } } catch { }
}

function Invoke-IsrCommand {
    <# Runs one exec command and returns its output without the echo and the prompt. #>
    param($Router, [string]$Command, [int]$TimeoutSec = 120, [System.Collections.IDictionary]$Answers = @{})
    [void]$Router.Stream.Read()
    $Router.Stream.WriteLine($Command)
    $pattern = if ($Router.PromptRegex) { $Router.PromptRegex } else { '[>#]\s*$' }
    $raw = Read-IsrUntil -Router $Router -Pattern $pattern -TimeoutSec $TimeoutSec -Answers $Answers
    $lines = @($raw -split "`r?`n")
    if ($lines.Count -gt 0 -and $lines[0].Contains($Command.Substring(0, [Math]::Min(25, $Command.Length)))) {
        $lines = @($lines | Select-Object -Skip 1)
    }
    if ($lines.Count -gt 0 -and $Router.PromptRegex -and ($lines[-1] -match $Router.PromptRegex)) {
        $lines = @($lines | Select-Object -SkipLast 1)
    }
    return (($lines -join "`n").Trim())
}

function Invoke-IsrConfig {
    <# configure terminal, the lines, end. Stops on the first line the router rejects. #>
    param($Router, [string[]]$Lines)
    [void](Invoke-IsrCommand -Router $Router -Command 'configure terminal')
    foreach ($line in $Lines) {
        Write-Log "config: $line"
        $out = Invoke-IsrCommand -Router $Router -Command $line
        if ($out -match '%\s*(Invalid|Incomplete|Ambiguous|Error)') {
            [void](Invoke-IsrCommand -Router $Router -Command 'end')
            throw "The router rejected '$line': $out"
        }
    }
    [void](Invoke-IsrCommand -Router $Router -Command 'end')
}

function Test-IsrConfigSaved {
    <# True when the running config equals the startup config. #>
    param($Router)
    $diff = Invoke-IsrCommand -Router $Router -Command 'show archive config differences nvram:startup-config system:running-config' -TimeoutSec 180
    if ($diff -match '(?i)No changes were found') { return $true }
    if ($diff -match '%\s*(Invalid|Error)') { Write-Log 'Cannot compare running and startup config; saving to be safe.' 'WARN' }
    return $false
}

function Save-IsrConfig {
    param($Router)
    $out = Invoke-IsrCommand -Router $Router -Command 'write memory' -TimeoutSec 180
    if ($out -notmatch '\[OK\]') { throw "write memory did not confirm [OK]: $out" }
    Write-Log 'Running config saved to startup config (write memory).' 'OK'
}

function Save-IsrConfigIfNeeded {
    param($Router)
    if (Test-IsrConfigSaved -Router $Router) {
        Write-Log 'Running config is already saved.'
        return 'already saved'
    }
    Write-Log 'Running config has unsaved changes: saving it.' 'WARN'
    Save-IsrConfig -Router $Router
    return 'saved now'
}

# --------------------------------------------------------------------------- facts, backup, snapshot
function Get-IsrFacts {
    <# Reads the values the checks need from the snapshot outputs. Missing outputs count as empty. #>
    param([Alias('Out')][System.Collections.IDictionary]$Given)
    # Every snapshot key exists (empty if not collected), so strict mode never sees a missing property.
    $Out = [ordered]@{}
    foreach ($key in $script:SnapshotCommands.Keys) { $Out[$key] = '' }
    foreach ($key in $Given.Keys) { $Out[$key] = [string]$Given[$key] }
    $first = {
        param([string]$Text, [string]$Pattern, [string]$Default = '')
        $m = [regex]::Match([string]$Text, $Pattern)
        if ($m.Success) { return $m.Groups[1].Value } else { return $Default }
    }
    $count = { param([string]$Text, [string]$Pattern) return [regex]::Matches([string]$Text, $Pattern).Count }

    $hsrp = foreach ($m in [regex]::Matches([string]$Out.hsrp, '(?m)^(\S+)\s+(\d+)\s+\d+\s+P?\s*(Active|Standby|Speak|Listen|Init)\b')) {
        '{0} {1} {2}' -f $m.Groups[1].Value, $m.Groups[2].Value, $m.Groups[3].Value
    }
    # show platform resources: rows whose last column (State) is C, e.g. "bootflash | 7000MB(95%) | ... | C"
    $critLines = @(([string]$Out.resources -split "`r?`n") |
        Where-Object { $_ -match '\sC\s*$' -and $_ -notmatch 'State Acronym' } |
        ForEach-Object { $_.Trim() -replace '\s{2,}', ' | ' })
    $model = (& $first $Out.version '(?i)cisco\s+(ISR\d{4}[^\s(]*)' 'unknown').ToUpper()
    $model = ($model -replace '/K9$', '') -replace '-X$', ''

    return [ordered]@{
        version         = & $first $Out.version 'Cisco IOS XE Software, Version\s+(\S+)' 'unknown'
        model           = $model
        system_image    = & $first $Out.version 'System image file is "([^"]+)"'
        config_register = & $first $Out.version 'Configuration register is (\S+)'
        uptime          = & $first $Out.version 'uptime is ([^\r\n]+)'
        boot_variable   = & $first $Out.bootvar 'BOOT variable\s*=\s*(\S*)'
        free_bytes      = [int64](& $first $Out.bootflash '\((\d+) bytes free\)' '0')
        cpu_5min        = [int](& $first $Out.cpu 'five minutes:\s*(\d+)%' '0')
        alarm_critical  = [regex]::IsMatch([string]$Out.alarms, 'Critical:\s*[1-9]|\bCRITICAL\b')
        resource_crit   = ($critLines.Count -gt 0)
        resource_crit_lines = ($critLines -join '; ')
        ipint_up        = & $count $Out.ipint '(?m)\bup\s+up\s*$'
        ospf_full       = & $count $Out.ospf 'FULL/'
        bgp_est         = & $count $Out.bgp '(?m)^\S+\s+4\s+\S+\s+\d+\s+\d+\s+\d+\s+\d+\s+\d+\s+\S+\s+\d+\s*$'
        eigrp_nbr       = & $count $Out.eigrp '(?m)^\d+\s+\d+\.\d+\.\d+\.\d+\s'
        crypto_up       = & $count $Out.crypto 'UP-ACTIVE'
        route_total     = [int](& $first $Out.routes '(?m)^Total\s+(\d+)' '0')
        cdp_total       = [int](& $first $Out.cdp 'Total cdp entries displayed\s*:\s*(\d+)' '0')
        hsrp            = @($hsrp | Where-Object { $_ } | Sort-Object)
    }
}

function Save-IsrBackup {
    <# Full running and startup config to the backup folder. #>
    param($Router, $P, [string]$Stamp, [string]$Tag = 'pre')
    $base = '{0}_{1}_{2}_{3}' -f (Get-NamePart $Router.Hostname), ($P.router_ip -replace '[.:]', '-'), $Stamp, $Tag
    $running = Invoke-IsrCommand -Router $Router -Command 'show running-config' -TimeoutSec 300
    $startup = Invoke-IsrCommand -Router $Router -Command 'show startup-config' -TimeoutSec 300
    if ($running -notmatch '(?m)^hostname\s') { throw 'The running config read back looks incomplete (no hostname line): backup not trusted.' }
    $runFile = Join-Path $P.backup_path "$base-running-config.cfg"
    $startFile = Join-Path $P.backup_path "$base-startup-config.cfg"
    Set-Content -LiteralPath $runFile -Value $running -Encoding UTF8
    Set-Content -LiteralPath $startFile -Value $startup -Encoding UTF8
    Write-Log "Config backup: $runFile" 'OK'
    return $runFile
}

function Save-IsrSnapshot {
    <# Every snapshot command + the running config in one file, plus the facts as JSON. #>
    param($Router, $P, [string]$Stamp, [string]$Phase)
    $base = '{0}_{1}_{2}_{3}' -f (Get-NamePart $Router.Hostname), ($P.router_ip -replace '[.:]', '-'), $Stamp, $Phase
    $out = [ordered]@{}
    $text = New-Object System.Text.StringBuilder
    [void]$text.AppendLine("# $($Router.Hostname) $($P.router_ip) - $Phase snapshot - $(Get-Date -Format 's')")
    foreach ($key in $script:SnapshotCommands.Keys) {
        $cmd = $script:SnapshotCommands[$key]
        try { $out[$key] = Invoke-IsrCommand -Router $Router -Command $cmd -TimeoutSec 180 }
        catch { $out[$key] = "COMMAND FAILED: $($_.Exception.Message)" }
        [void]$text.AppendLine("`n===== $cmd =====").AppendLine($out[$key])
    }
    $running = Invoke-IsrCommand -Router $Router -Command 'show running-config' -TimeoutSec 300
    [void]$text.AppendLine("`n===== show running-config =====").AppendLine($running)

    $snapFile = Join-Path $P.snapshot_path "$base-snapshot.txt"
    Set-Content -LiteralPath $snapFile -Value $text.ToString() -Encoding UTF8
    $facts = Get-IsrFacts -Out $out
    $factsFile = Join-Path $P.snapshot_path ('{0}_{1}-facts.json' -f ($P.router_ip -replace '[.:]', '-'), $Phase)
    $facts | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $factsFile -Encoding UTF8
    Write-Log "System snapshot: $snapFile" 'OK'
    return [pscustomobject]@{ File = $snapFile; FactsFile = $factsFile; Facts = $facts; Out = $out }
}

function Get-IsrSavedFacts {
    param($P, [string]$Phase)
    $file = Join-Path $P.snapshot_path ('{0}_{1}-facts.json' -f ($P.router_ip -replace '[.:]', '-'), $Phase)
    if (-not (Test-Path -LiteralPath $file)) { throw "No $Phase facts at $file. Run the precheck (terraform plan) first." }
    return (Get-Content -LiteralPath $file -Raw | ConvertFrom-Json)
}

# --------------------------------------------------------------------------- firmware and reload
function Test-IsrFirmwareFile {
    <# Returns a list of problems with the local image file for this model and target build. #>
    param($P)
    $problems = New-Object System.Collections.Generic.List[string]
    if (-not (Test-Path -LiteralPath $P.firmware_path -PathType Leaf)) {
        $problems.Add("Firmware file not found: $($P.firmware_path)")
        return , $problems
    }
    $name = [IO.Path]::GetFileName($P.firmware_path)
    $family = $script:ModelFamily[$P.model]
    $match = [regex]::Match($name, '(?i)^(?<family>[a-z0-9]+)-universalk9(_npe)?\.(?<build>\d+\.\d+\.\d+[a-z]?)\.SPA\.bin$')
    if (-not $match.Success) {
        $problems.Add("File name '$name' is not a Cisco ISR universalk9 image name (<family>-universalk9.<build>.SPA.bin).")
        return , $problems
    }
    if ($match.Groups['family'].Value.ToLower() -ne $family) {
        $problems.Add("Image '$name' is for $($match.Groups['family'].Value), but a $($P.model) needs a $family image.")
    }
    if ((ConvertTo-NormalBuild $match.Groups['build'].Value) -ne (ConvertTo-NormalBuild $P.target_build)) {
        $problems.Add("Image '$name' is build $($match.Groups['build'].Value), but target_build is $($P.target_build).")
    }
    if ((Get-Item -LiteralPath $P.firmware_path).Length -lt 100MB) {
        $problems.Add("Image '$name' is smaller than 100 MB: incomplete download?")
    }
    return , $problems
}

function Get-IsrFileMd5 {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm MD5).Hash.ToLower()
}

function Get-IsrFlashFileSize {
    <# Size of a file on bootflash:, or -1 if it is not there. #>
    param([string]$DirOutput, [string]$FileName)
    $m = [regex]::Match($DirOutput, '(?m)^\s*\d+\s+-rw-\s+(\d+)\s.*\s' + [regex]::Escape($FileName) + '\s*$')
    if ($m.Success) { return [int64]$m.Groups[1].Value } else { return [int64]-1 }
}

function Copy-IsrFirmware {
    <# Copies the image to bootflash: by SCP (router has "ip scp server enable") or HTTP pull (no router config). #>
    param($P, [string]$FileName, $Router)
    Assert-IsrCredential
    $method = Get-IsrCopyMethod -Router $Router -P $P
    if ($method -eq 'http') {
        Copy-IsrFirmwareHttp -Router $Router -P $P -FileName $FileName
        return
    }
    $mb = [math]::Round((Get-Item -LiteralPath $P.firmware_path).Length / 1MB)
    Write-Log "Copying $FileName ($mb MB) to bootflash: by SCP. This can take a long time over a WAN link."
    # OpenSSH 9 and later use SFTP for scp by default; the router speaks classic SCP only (-O).
    $legacy = if ((Get-OpenSshVersion) -ge [version]'9.0') { '-O ' } else { '' }
    # Run from the image's folder and pass only the file name, so "C:" is never read as a host name.
    $folder = Split-Path -Parent (Resolve-Path -LiteralPath $P.firmware_path).ProviderPath
    $scpArgs = '{0}-P {1} {2} "{3}" "{4}:bootflash:{3}"' -f $legacy, [int]$P.ssh_port, (Get-IsrSshOptions -P $P), $FileName, $P.router_ip
    $started = Get-Date
    $r = Invoke-IsrNative -FilePath (Get-OpenSshTool 'scp.exe') -Arguments $scpArgs -WorkingDirectory $folder `
        -TimeoutSec ([int]$P.copy_timeout_minutes * 60)
    if ($r.ExitCode -ne 0) { throw "SCP copy failed (exit $($r.ExitCode)): $(($r.StdErr -replace '\s+', ' ').Trim())" }
    Write-Log ("Copy finished in {0:n0} minutes." -f ((Get-Date) - $started).TotalMinutes) 'OK'
}

# --------------------------------------------------------------------------- HTTP pull (no router config needed)
# The router runs "copy http://<workstation>:<port>/<image> bootflash:" (an exec command, no config change).
# This workstation serves the file with a short-lived TcpListener: only that one file,
# only to the router's IP, stopped as soon as the copy ends.

$script:CopyAnswers = [ordered]@{
    '(?i)Destination filename \[[^\]]*\]\?'        = ''
    '(?i)Do you want to over\s*write\?\s*\[confirm\]' = ''
}
$script:HttpTestName = 'isr-upgrade-test.txt'

$script:ServeScript = {
    param($Listener, [string]$FilePath, [string]$AllowedIp, [int]$TimeoutMinutes, [string]$TestName)
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    $name = [IO.Path]::GetFileName($FilePath)
    while ((Get-Date) -lt $deadline) {
        try { $client = $Listener.AcceptTcpClient() } catch { break }
        try {
            $remote = $client.Client.RemoteEndPoint.Address.ToString() -replace '^::ffff:', ''
            $net = $client.GetStream()
            $net.ReadTimeout = 30000
            $reader = New-Object System.IO.StreamReader($net, [Text.Encoding]::ASCII, $false, 4096, $true)
            $request = [string]$reader.ReadLine()
            while ($true) { $h = $reader.ReadLine(); if ($null -eq $h -or $h -eq '') { break } }
            $parts = $request -split ' '
            $method = $parts[0]
            $target = if ($parts.Count -ge 2) { $parts[1] } else { '' }
            if ($target -match '^https?://') { $target = ([Uri]$target).AbsolutePath }
            $path = [Uri]::UnescapeDataString($target.TrimStart('/'))
            $send = {
                param([string]$Status, [long]$Length)
                $head = "HTTP/1.1 $Status`r`nContent-Type: application/octet-stream`r`nContent-Length: $Length`r`nConnection: close`r`n`r`n"
                $bytes = [Text.Encoding]::ASCII.GetBytes($head)
                $net.Write($bytes, 0, $bytes.Length)
            }
            if ($remote -ne $AllowedIp) {
                & $send '403 Forbidden' 0
            }
            elseif (($method -eq 'GET' -or $method -eq 'HEAD') -and $path -eq $name) {
                $fs = [IO.File]::OpenRead($FilePath)
                try {
                    & $send '200 OK' $fs.Length
                    if ($method -eq 'GET') { $fs.CopyTo($net, 1048576) }
                }
                finally { $fs.Dispose() }
            }
            elseif (($method -eq 'GET' -or $method -eq 'HEAD') -and $path -eq $TestName) {
                $body = [Text.Encoding]::ASCII.GetBytes("ok`n")
                & $send '200 OK' $body.Length
                if ($method -eq 'GET') { $net.Write($body, 0, $body.Length) }
            }
            else {
                & $send '404 Not Found' 0
            }
            $net.Flush()
        }
        catch { }
        finally { $client.Close() }
    }
}

function Get-IsrWorkstationIp {
    <# The local address this workstation uses to reach the router (or workstation_ip if set). #>
    param($P)
    if ($P.PSObject.Properties['workstation_ip'] -and $P.workstation_ip) { return [string]$P.workstation_ip }
    $udp = New-Object System.Net.Sockets.UdpClient
    try {
        $udp.Connect([string]$P.router_ip, 9)          # no packet is sent: this only picks the route
        return $udp.Client.LocalEndPoint.Address.ToString()
    }
    finally { $udp.Close() }
}

function Get-IsrHttpPort {
    param($P)
    if ($P.PSObject.Properties['http_port'] -and $P.http_port) { return [int]$P.http_port }
    return 8099
}

function Start-IsrFileServer {
    param($P, [int]$TimeoutMinutes)
    $port = Get-IsrHttpPort -P $P
    $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Any, $port)
    try { $listener.Start() }
    catch { throw "Cannot listen on TCP port $port on this workstation (already in use?): $($_.Exception.Message)" }
    $ps = [powershell]::Create()
    [void]$ps.AddScript($script:ServeScript).AddArgument($listener).AddArgument([string](Resolve-Path -LiteralPath $P.firmware_path).ProviderPath).AddArgument([string]$P.router_ip).AddArgument($TimeoutMinutes).AddArgument($script:HttpTestName)
    $handle = $ps.BeginInvoke()
    $base = 'http://{0}:{1}' -f (Get-IsrWorkstationIp -P $P), $port
    return [pscustomobject]@{ Listener = $listener; PowerShell = $ps; Handle = $handle; BaseUrl = $base }
}

function Stop-IsrFileServer {
    param($Server)
    if (-not $Server) { return }
    try { $Server.Listener.Stop() } catch { }
    try { [void]$Server.PowerShell.Stop() } catch { }
    try { $Server.PowerShell.Dispose() } catch { }
}

function Test-IsrHttpPull {
    <# Router downloads a 3-byte test file to null:. Returns '' when it works, else the reason. #>
    param($Router, $P)
    $server = Start-IsrFileServer -P $P -TimeoutMinutes 3
    try {
        $url = "$($server.BaseUrl)/$($script:HttpTestName)"
        Write-Log "HTTP test: router downloads $url"
        $out = Invoke-IsrCommand -Router $Router -Command "copy $url null:" -TimeoutSec 90 -Answers $script:CopyAnswers
        if ($out -match '(?i)bytes copied' -and $out -notmatch '%\s*Error') { return '' }
        return "the router could not download $url ($((($out -split "`n") | Where-Object { $_ -match '%' } | Select-Object -First 1)))"
    }
    catch { return "HTTP test failed: $($_.Exception.Message)" }
    finally { Stop-IsrFileServer $server }
}

function Get-IsrCopyMethod {
    <# scp if the router already has "ip scp server enable", otherwise http (router pulls). copy_method overrides. #>
    param($Router, $P)
    if ($P.PSObject.Properties['copy_method'] -and $P.copy_method -and $P.copy_method -ne 'auto') { return [string]$P.copy_method }
    $scp = Invoke-IsrCommand -Router $Router -Command 'show running-config | include ip scp server enable'
    if ($scp -match '(?m)^ip scp server enable') { return 'scp' }
    return 'http'
}

function Copy-IsrFirmwareHttp {
    param($Router, $P, [string]$FileName)
    $minutes = [int]$P.copy_timeout_minutes
    $server = Start-IsrFileServer -P $P -TimeoutMinutes ($minutes + 5)
    try {
        $url = "$($server.BaseUrl)/$FileName"
        $mb = [math]::Round((Get-Item -LiteralPath $P.firmware_path).Length / 1MB)
        Write-Log "Router downloads $url ($mb MB) to bootflash: over HTTP. This can take a long time over a WAN link."
        $started = Get-Date
        $out = Invoke-IsrCommand -Router $Router -Command "copy $url bootflash:$FileName" -TimeoutSec ($minutes * 60) -Answers $script:CopyAnswers
        if ($out -match '%\s*Error' -or $out -notmatch '(?i)bytes copied') {
            $why = (($out -split "`n") | Where-Object { $_ -match '%|rror' } | Select-Object -First 2) -join ' '
            throw "HTTP copy failed: $why"
        }
        Write-Log ("Copy finished in {0:n0} minutes." -f ((Get-Date) - $started).TotalMinutes) 'OK'
    }
    finally { Stop-IsrFileServer $server }
}

function Get-IsrFlashMd5 {
    <# verify /md5 on the router for a file on bootflash:. Returns the hash in lower case. #>
    param($Router, [string]$FileName)
    Write-Log "Running verify /md5 bootflash:$FileName on the router (a few minutes)."
    $verify = Invoke-IsrCommand -Router $Router -Command "verify /md5 bootflash:$FileName" -TimeoutSec 1200
    $m = [regex]::Match($verify, '=\s*([0-9a-fA-F]{32})')
    if (-not $m.Success) { throw "verify /md5 bootflash:$FileName gave no hash: $verify" }
    return $m.Groups[1].Value.ToLower()
}

function Get-IsrBootEntries {
    <# "bootflash:a.bin,12;bootflash:packages.conf,12;" -> @('bootflash:a.bin', 'bootflash:packages.conf') #>
    param([string]$BootVariable)
    return @(($BootVariable -split ';') | Where-Object { $_.Trim() } | ForEach-Object { ($_ -replace ',\d+$', '').Trim() })
}

function Get-IsrBootPlanFile {
    param($P)
    return (Join-Path $P.snapshot_path ('{0}_boot-plan.json' -f ($P.router_ip -replace '[.:]', '-')))
}

function Test-TcpPort {
    param([string]$HostName, [int]$Port, [int]$TimeoutMs = 3000)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $task = $client.ConnectAsync($HostName, $Port)
        return ($task.Wait($TimeoutMs) -and $client.Connected)
    }
    catch { return $false }
    finally { $client.Dispose() }
}

function Invoke-IsrReload {
    <# Sends reload, answers its prompts, and lets the session drop. #>
    param($Router)
    Write-Log "Reloading $($Router.Hostname)" 'WARN'
    $answers = [ordered]@{
        '(?i)Save\?\s*\[yes/no\]' = 'no'
        '(?i)\[confirm\]'         = ''
    }
    try {
        $Router.Stream.WriteLine('reload')
        [void](Read-IsrUntil -Router $Router -Pattern '(?i)(Reload Reason|reload requested|connection.*closed)' -TimeoutSec 60 -Answers $answers)
    }
    catch {
        Write-Log "Session ended during reload (expected): $($_.Exception.Message)"
    }
    finally {
        Disconnect-IsrRouter $Router
    }
}

function Wait-IsrRouter {
    <# Waits for SSH to drop and come back, then signs in again. #>
    param($P)
    $port = [int]$P.ssh_port
    $downBy = (Get-Date).AddMinutes(10)
    while (Test-TcpPort -HostName $P.router_ip -Port $port) {
        if ((Get-Date) -gt $downBy) { throw 'SSH is still up 10 minutes after the reload command: the reload did not start.' }
        Start-Sleep -Seconds 10
    }
    Write-Log 'Router is down (reloading). Waiting for it to come back.'
    Start-Sleep -Seconds 120
    $upBy = (Get-Date).AddMinutes([int]$P.reload_timeout_minutes)
    while (-not (Test-TcpPort -HostName $P.router_ip -Port $port)) {
        if ((Get-Date) -gt $upBy) {
            throw "Router not back after $($P.reload_timeout_minutes) minutes. Check it on the console (it may be in ROMMON)."
        }
        Start-Sleep -Seconds 15
    }
    Write-Log 'SSH port is open again.'
    Start-Sleep -Seconds 30
    return (Connect-IsrRouter -P $P -Retries 10 -DelaySec 30)
}

Export-ModuleMember -Function *
