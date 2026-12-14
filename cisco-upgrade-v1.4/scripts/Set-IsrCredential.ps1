<#
    Asks for the router login once and keeps it in this PowerShell window only.
    Dot-source it:   . .\scripts\Set-IsrCredential.ps1
    The account must land at privilege 15 (prompt #) when it signs in: no enable.
    Clear it when done:   Remove-Item Env:ISR_PASSWORD, Env:ISR_USERNAME
#>
$cred = Get-Credential -Message 'Router login (TACACS+, privilege 15)'
$env:ISR_USERNAME = $cred.UserName
$env:ISR_PASSWORD = $cred.GetNetworkCredential().Password
Remove-Variable cred
Write-Host "ISR_USERNAME set to $env:ISR_USERNAME for this window."
