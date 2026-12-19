<#
  Test-IsolationAddresses.ps1
  Pings the vSphere HA isolation addresses from every host in the cluster via vmk0. Read-only.
  Reads vCenter, ClusterName and the isolation addresses from the same config file as
  Set-VcfVmscStretchedCluster.ps1; parameters on the command line win.
  Usage: .\Test-IsolationAddresses.ps1 -ConfigFile .\vmsc-config.psd1
#>
param(
    [string]$ConfigFile = (Join-Path $PSScriptRoot 'vmsc-config.psd1'),
    [string]$vCenter,
    [string]$ClusterName,
    [string[]]$Addresses,
    [string]$Vmk  = 'vmk0',
    [int]$Count   = 2
)
$ErrorActionPreference = 'Stop'
if (Test-Path $ConfigFile) {
    $cfg = Import-PowerShellDataFile -Path $ConfigFile
    if (-not $vCenter)     { $vCenter     = $cfg.vCenter }
    if (-not $ClusterName) { $ClusterName = $cfg.ClusterName }
    if (-not $Addresses)   { $Addresses   = @($cfg.IsolationAddressAz1) + @($cfg.IsolationAddressAz2) | Where-Object { $_ } }
}
if (-not $vCenter -or -not $ClusterName -or -not $Addresses) { throw 'Give -ConfigFile, or -vCenter, -ClusterName and -Addresses.' }

Import-Module VMware.VimAutomation.Core
Set-PowerCLIConfiguration -InvalidCertificateAction Ignore -Scope Session -Confirm:$false | Out-Null
$cred = Get-Credential -Message "vCenter $vCenter"
$vc = Connect-VIServer -Server $vCenter -Credential $cred -WarningAction SilentlyContinue
try {
    $results = foreach ($h in (Get-Cluster -Name $ClusterName -Server $vc | Get-VMHost | Sort-Object Name)) {
        $e = Get-EsxCli -VMHost $h -V2
        foreach ($ip in $Addresses) {
            $ok = $false; $rtt = ''
            try {
                $r = $e.network.diag.ping.Invoke(@{ host = $ip; interface = $Vmk; count = $Count })
                $ok  = [int]$r.Summary.Recieved -gt 0     # 'Recieved' is how esxcli spells it
                $rtt = $r.Summary.RoundtripAvg
            } catch { $rtt = $_.Exception.Message }
            [pscustomobject]@{ Host = $h.Name; Address = $ip; Result = $(if ($ok) { 'OK' } else { 'FAIL' }); AvgRtt = $rtt }
        }
    }
    $results | Format-Table -AutoSize
    $fail = @($results | Where-Object Result -eq 'FAIL')
    if ($fail) { Write-Host "$($fail.Count) of $($results.Count) pings FAILED" -ForegroundColor Red }
    else       { Write-Host "All $($results.Count) pings OK" -ForegroundColor Green }
}
finally { Disconnect-VIServer -Server $vc -Confirm:$false }
