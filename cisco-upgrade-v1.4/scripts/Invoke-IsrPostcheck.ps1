#Requires -Version 5.1
<#
    STEP 3 - postcheck. Called by Terraform's external data source (terraform apply -var step=postcheck).
    Takes the post snapshot and a config backup, then compares with the pre snapshot.
#>
Import-Module (Join-Path $PSScriptRoot 'IsrUpgrade.psm1') -Force -WarningAction SilentlyContinue

$result = [ordered]@{ status = 'FAILED'; message = ''; hostname = ''; running_build = ''; report_file = ''; snapshot_file = ''; log_file = '' }
$router = $null
$exitCode = 0
try {
    $P = Read-IsrParams -External
    $run = Initialize-IsrFolders -P $P -Step 'postcheck'
    $result.log_file = $run.LogFile
    $pre = Get-IsrSavedFacts -P $P -Phase 'pre'
    $planFile = Get-IsrBootPlanFile -P $P
    $plan = if (Test-Path -LiteralPath $planFile) { Get-Content -LiteralPath $planFile -Raw | ConvertFrom-Json } else { $null }
    $newImage = 'bootflash:' + [IO.Path]::GetFileName($P.firmware_path)
    $oldImage = if ($plan) { $plan.old_image } else { $pre.system_image }

    $router = Connect-IsrRouter -P $P
    $result.hostname = $router.Hostname
    $snap = Save-IsrSnapshot -Router $router -P $P -Stamp $run.Stamp -Phase 'post'
    [void](Save-IsrBackup -Router $router -P $P -Stamp $run.Stamp -Tag 'post-upgrade')
    $post = $snap.Facts
    $result.snapshot_file = $snap.File
    $result.running_build = $post.version
    $boot = Get-IsrBootEntries -BootVariable $post.boot_variable

    $checks = New-Object System.Collections.Generic.List[object]
    function Add-Check([string]$Name, $Before, $After, [bool]$Ok) {
        $checks.Add([pscustomobject]@{ Check = $Name; Before = [string]$Before; After = [string]$After; Result = $(if ($Ok) { 'PASS' } else { 'FAIL' }) })
    }
    $notFewer = { param($key) [int]$post[$key] -ge [int]$pre.$key }

    Add-Check 'Running build = target_build' $pre.version $post.version ((ConvertTo-NormalBuild $post.version) -eq (ConvertTo-NormalBuild $P.target_build))
    Add-Check 'Running from the new image' $pre.system_image $post.system_image ($post.system_image -ieq $newImage)
    Add-Check 'Boot entry 1 = new image' '' $(if ($boot.Count -ge 1) { $boot[0] } else { '' }) ($boot.Count -ge 1 -and $boot[0] -ieq $newImage)
    Add-Check 'Boot entry 2 = previous image (backup)' '' $(if ($boot.Count -ge 2) { $boot[1] } else { '' }) ($boot.Count -ge 2 -and $boot[1] -ieq $oldImage)
    Add-Check 'Config register 0x2102' $pre.config_register $post.config_register ($post.config_register -eq '0x2102')
    Add-Check 'No critical alarm' $pre.alarm_critical $post.alarm_critical (-not $post.alarm_critical)
    Add-Check 'No critical platform resource' $pre.resource_crit $post.resource_crit (-not $post.resource_crit)
    Add-Check 'CPU five-minute <= 80%' $pre.cpu_5min $post.cpu_5min ($post.cpu_5min -le 80)
    Add-Check 'Interfaces up/up not fewer' $pre.ipint_up $post.ipint_up (& $notFewer 'ipint_up')
    Add-Check 'OSPF FULL neighbors not fewer' $pre.ospf_full $post.ospf_full (& $notFewer 'ospf_full')
    Add-Check 'BGP established neighbors not fewer' $pre.bgp_est $post.bgp_est (& $notFewer 'bgp_est')
    Add-Check 'EIGRP neighbors not fewer' $pre.eigrp_nbr $post.eigrp_nbr (& $notFewer 'eigrp_nbr')
    Add-Check 'Crypto sessions UP-ACTIVE not fewer' $pre.crypto_up $post.crypto_up (& $notFewer 'crypto_up')
    Add-Check 'CDP neighbors not fewer' $pre.cdp_total $post.cdp_total (& $notFewer 'cdp_total')
    Add-Check 'Routes within 2% of before' $pre.route_total $post.route_total ([int]$post.route_total -ge [math]::Floor([int]$pre.route_total * 0.98))
    $preHsrp = (@($pre.hsrp) | Where-Object { $_ }) -join ', '
    $postHsrp = (@($post.hsrp) | Where-Object { $_ }) -join ', '
    Add-Check 'HSRP roles same as before' $preHsrp $postHsrp ($preHsrp -eq $postHsrp)

    $failed = @($checks | Where-Object { $_.Result -eq 'FAIL' })
    $report = Join-Path $P.snapshot_path ('{0}_{1}_{2}_postcheck-report.txt' -f (Get-NamePart $router.Hostname), ($P.router_ip -replace '[.:]', '-'), $run.Stamp)
    $header = "Postcheck $($router.Hostname) $($P.router_ip) $(Get-Date -Format 's')`r`nPre snapshot facts vs post snapshot facts`r`n"
    ($header + ($checks | Format-Table -AutoSize | Out-String -Width 250)) | Set-Content -LiteralPath $report -Encoding UTF8
    foreach ($c in $checks) { Write-Log ("{0}  {1}  (before {2}, after {3})" -f $c.Result, $c.Check, $c.Before, $c.After) $(if ($c.Result -eq 'PASS') { 'OK' } else { 'ERROR' }) }
    $result.report_file = $report

    if ($failed.Count -eq 0) {
        $result.status = 'PASSED'
        $result.message = "$($router.Hostname) runs $($post.version); all $($checks.Count) checks passed."
    }
    else {
        $result.status = 'FAILED'
        $result.message = ($failed | ForEach-Object { "[$($_.Check): before $($_.Before), after $($_.After)]" }) -join ' '
    }
    Write-Log $result.message $(if ($failed.Count -eq 0) { 'OK' } else { 'ERROR' })
}
catch {
    $exitCode = 1
    Write-Log "POSTCHECK STOPPED: $($_.Exception.Message)" 'ERROR'
}
finally {
    if ($router) { Disconnect-IsrRouter $router }
}

if ($exitCode -eq 0) { Write-TerraformResult $result }
exit $exitCode
