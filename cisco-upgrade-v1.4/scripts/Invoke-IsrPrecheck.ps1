#Requires -Version 5.1
<#
    STEP 1 - precheck. Called by Terraform's external data source during "terraform plan".

    Order:
      1. Sign in (privilege 15, no enable) and read the router.
      2. Router already on target_build  -> ALREADY_ON_TARGET (graceful stop, nothing else is done).
      3. Router build differs from current_build, or model differs -> FAILED.
      4. Firmware file: exists, family matches the model, build matches target_build, MD5.
      5. Health: CPU, platform resources, alarms, bootflash space, config register.
      6. Save the running config if it has unsaved changes.
      7. Config backup + system snapshot (system info and running config).

    stdout: one JSON object for Terraform. Logs: stderr and the log file.
#>
Import-Module (Join-Path $PSScriptRoot 'IsrUpgrade.psm1') -Force -WarningAction SilentlyContinue

$result = [ordered]@{
    status = 'FAILED'; message = ''; hostname = ''; model = ''; current_build = ''; target_build = ''
    firmware_file = ''; firmware_md5 = ''; firmware_bytes = ''; image_on_flash = ''; flash_md5 = ''; bootflash_free_mb = ''; copy_method = ''; config_saved = ''
    backup_file = ''; snapshot_file = ''; warnings = ''; log_file = ''
}
$router = $null
$exitCode = 0
try {
    $P = Read-IsrParams -External
    $run = Initialize-IsrFolders -P $P -Step 'precheck'
    $result.log_file = $run.LogFile
    $result.target_build = $P.target_build
    Write-Log "PRECHECK $($P.router_ip): $($P.model) $($P.current_build) -> $($P.target_build)"

    $router = Connect-IsrRouter -P $P
    $result.hostname = $router.Hostname
    $version = Invoke-IsrCommand -Router $router -Command 'show version'
    $now = Get-IsrFacts -Out ([ordered]@{ version = $version })
    $result.model = $now.model
    $result.current_build = $now.version

    if ((ConvertTo-NormalBuild $now.version) -eq (ConvertTo-NormalBuild $P.target_build)) {
        # ---- 2. graceful stop: nothing is saved, copied or changed
        $result.status = 'ALREADY_ON_TARGET'
        $result.message = "$($router.Hostname) ($($P.router_ip)) already runs IOS-XE $($now.version), the target build."
        Write-Log $result.message 'OK'
    }
    else {
        $fail = New-Object System.Collections.Generic.List[string]
        $warn = New-Object System.Collections.Generic.List[string]

        # ---- 3. identity
        $privilege = Invoke-IsrCommand -Router $router -Command 'show privilege'
        if ($privilege -notmatch 'privilege level is 15') { $fail.Add("Account is not at privilege 15 ($privilege).") }
        if ((ConvertTo-NormalBuild $now.version) -ne (ConvertTo-NormalBuild $P.current_build)) {
            $fail.Add("Router runs $($now.version), but current_build is $($P.current_build). Check the tfvars and the router.")
        }
        if ($now.model -ne $P.model) { $fail.Add("Router is a $($now.model), but model is $($P.model).") }

        # ---- 4. firmware file on this workstation
        $fwProblems = Test-IsrFirmwareFile -P $P
        foreach ($problem in $fwProblems) { $fail.Add($problem) }
        $fwName = [IO.Path]::GetFileName($P.firmware_path)
        $result.firmware_file = $fwName
        $fwBytes = [int64]0
        if ($fwProblems.Count -eq 0) {
            $fwBytes = (Get-Item -LiteralPath $P.firmware_path).Length
            Write-Log "Calculating the MD5 of $fwName ($([math]::Round($fwBytes / 1MB)) MB)"
            $md5 = Get-IsrFileMd5 -Path $P.firmware_path
            $result.firmware_md5 = $md5
            $result.firmware_bytes = $fwBytes
            if ($P.firmware_md5 -and $P.firmware_md5 -ne $md5) {
                $fail.Add("MD5 of $fwName is $md5, but firmware_md5 is $($P.firmware_md5): damaged or wrong file.")
            }
        }

        # ---- 5. health
        $health = [ordered]@{
            version   = $version
            cpu       = Invoke-IsrCommand -Router $router -Command 'show processes cpu sorted | exclude 0.00'
            resources = Invoke-IsrCommand -Router $router -Command 'show platform resources'
            alarms    = Invoke-IsrCommand -Router $router -Command 'show facility-alarm status'
            bootflash = Invoke-IsrCommand -Router $router -Command 'dir bootflash:'
        }
        $h = Get-IsrFacts -Out $health
        if ($h.cpu_5min -gt 80) { $fail.Add("CPU five-minute average is $($h.cpu_5min)% (limit 80%).") }
        if ($h.resource_crit) { $fail.Add("show platform resources reports Critical (C): $($h.resource_crit_lines)") }
        if ($h.alarm_critical) { $fail.Add('show facility-alarm status reports a critical alarm.') }
        if (-not $h.system_image) { $fail.Add('Cannot read "System image file" from show version.') }
        if ($h.config_register -ne '0x2102') { $warn.Add("Config register is $($h.config_register); the upgrade sets 0x2102.") }

        # Image already on bootflash: -> check its MD5 on the router. Match = no copy. Mismatch = step 2 recopies it.
        $result.bootflash_free_mb = [math]::Round($h.free_bytes / 1MB)
        $onFlash = Get-IsrFlashFileSize -DirOutput $health.bootflash -FileName $fwName
        $result.image_on_flash = 'no'
        if ($fwBytes -gt 0 -and $onFlash -ge 0) {
            $flashMd5 = Get-IsrFlashMd5 -Router $router -FileName $fwName
            $result.flash_md5 = $flashMd5
            if ($flashMd5 -eq $md5) {
                $result.image_on_flash = 'yes'
                Write-Log "bootflash:$fwName is already there and its MD5 matches ($flashMd5): no copy needed." 'OK'
            }
            else {
                $result.image_on_flash = 'mismatch'
                $warn.Add("bootflash:$fwName is on the router but its MD5 ($flashMd5) differs from the local file ($md5): step 2 deletes it and copies it again.")
            }
        }

        # Not there, or the wrong file: it will be copied. Space = image size + 10%, plus a copy method that works.
        if ($result.image_on_flash -ne 'yes' -and $fwBytes -gt 0) {
            # A partial copy with the same name is deleted before copying, so its space counts as free.
            $needed = [int64]($fwBytes * 1.1) - [math]::Max([int64]0, $onFlash)
            Write-Log ("bootflash: {0} MB free, image + 10% needs {1} MB" -f $result.bootflash_free_mb, [math]::Round($needed / 1MB))
            if ($h.free_bytes -lt $needed) {
                $fail.Add("bootflash: has $($result.bootflash_free_mb) MB free, the image + 10% needs $([math]::Round($needed / 1MB)) MB. Delete an old image that is not the running image and not in show bootvar.")
            }
            # How the image will reach bootflash: scp (router already allows it) or http (router pulls, no config change).
            $result.copy_method = Get-IsrCopyMethod -Router $router -P $P
            if ($result.copy_method -eq 'scp') {
                $scp = Invoke-IsrCommand -Router $router -Command 'show running-config | include ip scp server enable'
                if ($scp -notmatch '(?m)^ip scp server enable') {
                    $fail.Add('copy_method is scp, but "ip scp server enable" is not configured. Use copy_method = "auto" or "http".')
                }
            }
            else {
                $httpProblem = Test-IsrHttpPull -Router $router -P $P
                if ($httpProblem) {
                    $port = Get-IsrHttpPort -P $P
                    $fail.Add("HTTP copy test failed: $httpProblem. Allow inbound TCP $port from $($P.router_ip) in Windows Firewall on this workstation, and check that the router can route to $(Get-IsrWorkstationIp -P $P).")
                }
                else {
                    Write-Log 'HTTP copy test passed: the router can download from this workstation.' 'OK'
                }
            }
        }
        else {
            $result.copy_method = 'none (already on bootflash)'
        }

        # ---- 6. save running config if needed   ---- 7. backup + snapshot
        $result.config_saved = Save-IsrConfigIfNeeded -Router $router
        $result.backup_file = Save-IsrBackup -Router $router -P $P -Stamp $run.Stamp -Tag 'pre-upgrade'
        $result.snapshot_file = (Save-IsrSnapshot -Router $router -P $P -Stamp $run.Stamp -Phase 'pre').File

        foreach ($w in $warn) { Write-Log $w 'WARN' }
        $result.warnings = ($warn -join ' ')
        if ($fail.Count -eq 0) {
            $result.status = 'READY'
            $result.message = "$($router.Hostname) is ready: $($now.version) -> $($P.target_build) with $fwName. Next: terraform apply."
            Write-Log $result.message 'OK'
        }
        else {
            $result.status = 'FAILED'
            $result.message = ($fail | ForEach-Object { "[$_]" }) -join ' '
            foreach ($f in $fail) { Write-Log $f 'ERROR' }
        }
    }
}
catch {
    $exitCode = 1
    Write-Log "PRECHECK STOPPED: $($_.Exception.Message)" 'ERROR'
}
finally {
    if ($router) { Disconnect-IsrRouter $router }
}

if ($exitCode -eq 0) { Write-TerraformResult $result }
exit $exitCode
