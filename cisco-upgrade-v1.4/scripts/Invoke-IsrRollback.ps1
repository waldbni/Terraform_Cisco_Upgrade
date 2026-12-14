#Requires -Version 5.1
<#
    ROLLBACK - called by Terraform (local-exec) with -var step=rollback.
    Puts the previous image first and the new image second, saves, reloads,
    and confirms the router runs current_build again.
#>
Import-Module (Join-Path $PSScriptRoot 'IsrUpgrade.psm1') -Force -WarningAction SilentlyContinue

$router = $null
$exitCode = 0
try {
    $P = Read-IsrParams
    $run = Initialize-IsrFolders -P $P -Step 'rollback'
    $planFile = Get-IsrBootPlanFile -P $P
    if (Test-Path -LiteralPath $planFile) {
        $plan = Get-Content -LiteralPath $planFile -Raw | ConvertFrom-Json
        $oldImage = $plan.old_image
        $newImage = $plan.new_image
    }
    else {
        $oldImage = (Get-IsrSavedFacts -P $P -Phase 'pre').system_image
        $newImage = 'bootflash:' + [IO.Path]::GetFileName($P.firmware_path)
    }
    if (-not $oldImage) { throw 'Cannot tell which image the router ran before the upgrade.' }
    Write-Log "ROLLBACK $($P.router_ip): boot $oldImage first again"

    $router = Connect-IsrRouter -P $P
    $facts = Get-IsrFacts -Out ([ordered]@{
            version = (Invoke-IsrCommand -Router $router -Command 'show version')
            bootvar = (Invoke-IsrCommand -Router $router -Command 'show bootvar') })
    $entries = Get-IsrBootEntries -BootVariable $facts.boot_variable
    $onOld = (ConvertTo-NormalBuild $facts.version) -eq (ConvertTo-NormalBuild $P.current_build)
    $bootsOld = $entries.Count -ge 1 -and $entries[0] -ieq $oldImage

    if ($onOld -and $bootsOld) {
        Write-Log "$($router.Hostname) already runs $($facts.version) and boots $oldImage first: nothing to do." 'OK'
    }
    else {
        [void](Save-IsrConfigIfNeeded -Router $router)
        [void](Save-IsrBackup -Router $router -P $P -Stamp $run.Stamp -Tag 'pre-rollback')
        $lines = @('no boot system', "boot system $oldImage")
        if ($newImage -and $newImage -ine $oldImage) { $lines += "boot system $newImage" }
        $lines += 'config-register 0x2102'
        Invoke-IsrConfig -Router $router -Lines $lines
        Save-IsrConfig -Router $router
        $check = Get-IsrBootEntries -BootVariable (Get-IsrFacts -Out ([ordered]@{
                    bootvar = (Invoke-IsrCommand -Router $router -Command 'show bootvar') })).boot_variable
        if ($check.Count -lt 1 -or $check[0] -ine $oldImage) { throw "BOOT variable is '$($check -join ';')'. Not reloading." }
        Write-Log "Boot order set: 1) $oldImage  2) $newImage" 'OK'

        if ($onOld) {
            Write-Log 'The router already runs the previous build; boot order fixed, no reload needed.' 'OK'
        }
        else {
            Invoke-IsrReload -Router $router
            $router = Wait-IsrRouter -P $P
            $after = Get-IsrFacts -Out ([ordered]@{ version = (Invoke-IsrCommand -Router $router -Command 'show version') })
            if ((ConvertTo-NormalBuild $after.version) -ne (ConvertTo-NormalBuild $P.current_build)) {
                throw "After the rollback reload the router runs $($after.version), not $($P.current_build)."
            }
            Write-Log "ROLLBACK DONE: $($router.Hostname) runs $($after.version) again." 'OK'
        }
    }
}
catch {
    $exitCode = 1
    Write-Log "ROLLBACK STOPPED: $($_.Exception.Message)" 'ERROR'
}
finally {
    if ($router) { Disconnect-IsrRouter $router }
}
exit $exitCode
