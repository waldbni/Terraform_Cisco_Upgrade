#Requires -Version 5.1
<#
    STEP 2 - upgrade. Called by Terraform (local-exec) during "terraform apply".

      1. Sign in and confirm the router is still on current_build (target build = nothing to do).
      2. Copy the image from this workstation to bootflash: (skipped if already there, same size).
      3. verify /md5 on the router must equal the MD5 of the local file.
      4. Save the running config if unsaved, and back it up again.
      5. boot system bootflash:<new image>      (first choice)
         boot system <image running today>      (second choice = backup)
         config-register 0x2102, write memory, check show bootvar.
      6. reload, wait for the router, confirm it runs target_build from the new image.
#>
Import-Module (Join-Path $PSScriptRoot 'IsrUpgrade.psm1') -Force -WarningAction SilentlyContinue

$router = $null
$exitCode = 0
try {
    $P = Read-IsrParams
    $run = Initialize-IsrFolders -P $P -Step 'upgrade'
    Write-Log "UPGRADE $($P.router_ip): $($P.current_build) -> $($P.target_build)"
    [void](Get-IsrSavedFacts -P $P -Phase 'pre')   # a precheck must have run

    $router = Connect-IsrRouter -P $P
    $facts = Get-IsrFacts -Out ([ordered]@{ version = (Invoke-IsrCommand -Router $router -Command 'show version') })

    if ((ConvertTo-NormalBuild $facts.version) -eq (ConvertTo-NormalBuild $P.target_build)) {
        Write-Log "$($router.Hostname) already runs $($facts.version): nothing to do." 'OK'
    }
    else {
        # ---- 1. still the router the precheck saw
        if ((ConvertTo-NormalBuild $facts.version) -ne (ConvertTo-NormalBuild $P.current_build)) {
            throw "Router runs $($facts.version), not current_build $($P.current_build). Run terraform plan again."
        }
        if ($facts.model -ne $P.model) { throw "Router is a $($facts.model), not a $($P.model)." }
        $problems = Test-IsrFirmwareFile -P $P
        if ($problems.Count -gt 0) { throw ($problems -join ' ') }

        $fwName = [IO.Path]::GetFileName($P.firmware_path)
        $fwBytes = (Get-Item -LiteralPath $P.firmware_path).Length
        $localMd5 = Get-IsrFileMd5 -Path $P.firmware_path
        if ($P.firmware_md5 -and $P.firmware_md5 -ne $localMd5) { throw "Local MD5 $localMd5 does not match firmware_md5." }
        $newImage = "bootflash:$fwName"
        $oldImage = $facts.system_image
        if (-not $oldImage) { throw 'Cannot read the running image from show version.' }
        if ($oldImage -ieq $newImage) { throw "The router already boots $newImage but reports $($facts.version)." }

        # ---- 2. image already on bootflash: with the right MD5 -> no copy; otherwise (re)copy it
        $onFlash = Get-IsrFlashFileSize -DirOutput (Invoke-IsrCommand -Router $router -Command 'dir bootflash:') -FileName $fwName
        $needCopy = $true
        if ($onFlash -ge 0) {
            $flashMd5 = Get-IsrFlashMd5 -Router $router -FileName $fwName
            if ($flashMd5 -eq $localMd5) {
                Write-Log "$newImage is already on the router with the right MD5 ($flashMd5): copy skipped." 'OK'
                $needCopy = $false
            }
            else {
                Write-Log "$newImage is on the router but its MD5 ($flashMd5) differs from the local file ($localMd5): deleting it to copy again." 'WARN'
                [void](Invoke-IsrCommand -Router $router -Command "delete /force $newImage" -TimeoutSec 120)
            }
        }

        if ($needCopy) {
            Copy-IsrFirmware -P $P -FileName $fwName -Router $router

            # ---- 3. after the copy: MD5 on the router must equal the MD5 of the local file
            $flashMd5 = Get-IsrFlashMd5 -Router $router -FileName $fwName
            if ($flashMd5 -ne $localMd5) {
                throw "After the copy, the MD5 on the router ($flashMd5) differs from the local file ($localMd5). Not changing the boot order. Run step 2 again."
            }
            Write-Log "Copy validated: MD5 matches ($localMd5)." 'OK'
        }

        # ---- 4. save + backup
        [void](Save-IsrConfigIfNeeded -Router $router)
        [void](Save-IsrBackup -Router $router -P $P -Stamp $run.Stamp -Tag 'pre-boot-change')

        # ---- 5. boot order: new first, current second (backup)
        Invoke-IsrConfig -Router $router -Lines @(
            'no boot system'
            "boot system $newImage"
            "boot system $oldImage"
            'config-register 0x2102'
        )
        Save-IsrConfig -Router $router
        $entries = Get-IsrBootEntries -BootVariable (Get-IsrFacts -Out ([ordered]@{
                    bootvar = (Invoke-IsrCommand -Router $router -Command 'show bootvar') })).boot_variable
        if ($entries.Count -lt 2 -or $entries[0] -ine $newImage -or $entries[1] -ine $oldImage) {
            throw "BOOT variable is '$($entries -join ';')', expected '$newImage;$oldImage'. Not reloading."
        }
        Write-Log "Boot order set: 1) $newImage  2) $oldImage (backup)" 'OK'
        [ordered]@{ old_image = $oldImage; new_image = $newImage; old_build = $facts.version; new_build = $P.target_build; set_at = (Get-Date -Format 's') } |
            ConvertTo-Json | Set-Content -LiteralPath (Get-IsrBootPlanFile -P $P) -Encoding UTF8

        # ---- 6. reload and confirm
        Invoke-IsrReload -Router $router
        $router = Wait-IsrRouter -P $P
        $after = Get-IsrFacts -Out ([ordered]@{ version = (Invoke-IsrCommand -Router $router -Command 'show version') })
        if ((ConvertTo-NormalBuild $after.version) -eq (ConvertTo-NormalBuild $P.target_build)) {
            Write-Log "UPGRADE DONE: $($router.Hostname) runs $($after.version) from $($after.system_image). Next: terraform apply -var step=postcheck" 'OK'
        }
        elseif ((ConvertTo-NormalBuild $after.version) -eq (ConvertTo-NormalBuild $P.current_build)) {
            throw "The router came back on $($after.version): the new image did not boot and the backup boot entry was used. Check the console log before trying again."
        }
        else {
            throw "The router came back on an unexpected build: $($after.version)."
        }
    }
}
catch {
    $exitCode = 1
    Write-Log "UPGRADE STOPPED: $($_.Exception.Message)" 'ERROR'
}
finally {
    if ($router) { Disconnect-IsrRouter $router }
}
exit $exitCode
