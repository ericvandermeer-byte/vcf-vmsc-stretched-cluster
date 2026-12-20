<#
.SYNOPSIS
  Configure (or audit) a VCF 9.x vSphere Metro Storage Cluster (vMSC) - a cluster
  stretched over two sites on array-based replicated storage (FC/NFS) - following
  Broadcom KB 417356 "Considerations for Implementing vSphere Metro Storage Cluster
  (vMSC) on VMware Cloud Foundation 9.x".

  VCF treats a vMSC like any other cluster, so the KB lists manual steps:
  vSphere HA, vSphere DRS, DRS host groups, DRS VM groups, VM/Host rules and VM
  overrides (restart priority), plus constraints (no Storage I/O Control on the
  vMSC datastore, max 10 ms RTT between hosts). This script does exactly those steps.

.CONFORMANCE
  Baseline : KB 417356 - every recommended setting is applied and audited.
  Design   : where the customer design (LLD) decides differently, the DESIGN IS LEADING.
             Set the design values in the config file; the script applies them in place
             of the KB value, and Report checks against the design value and marks the
             line with [design]. Design keys:
               DesignSource   name/version of the design, shown in log and report
               VmMonitoring   vmMonitoringDisabled | vmMonitoringOnly | vmAndAppMonitoring (KB)
               RolePriority   restart priority per role (default: VCF 9.1 startup order)
               AntiAffinity   extra VM-VM anti-affinity rules: @{ '<short name>' = @('<vm pattern>', ...) }
                              (NSX Manager nodes always get one when there are two or more)
               IsolationResponse  powerOff (KB) | shutdown | none (leave powered on)
               PdlResponse / ApdResponse / ApdTimeoutSeconds / ApdReaction   datastore failure handling
               AdmissionControlMode  Percentage (KB, 50/50) | HostFailures | FailoverHosts | Disabled
               PerformanceDegradationPercent   VMs tolerate this much degradation after a failure (KB: 100)
               DrsMigrationThreshold / DrsAutomation   DRS aggressiveness (KB: 3, fullyAutomated)
               VmSitePreference  VMs that prefer the other site (should-rule): @{ 'AZ2' = @('<vm pattern>') }
               VmSiteMustRun     VMs pinned to one site (must-rule, HA can NOT restart them on the other site)
               HeartbeatPolicy / HeartbeatDatastores / HeartbeatDatastoresPerHost   datastore heartbeating

.DESIGN
  - Hosts per site : vSphere tags (category 'AZ', tags 'AZ1'/'AZ2') or explicit lists.
                     -SetHostTags writes the tags from the lists.
  - VMs            : discovered dynamically. Every VM in the cluster prefers the
                     primary site, unless excluded. Management services nodes that
                     are managed by Kubernetes (VCF Management Services / VSP) get
                     their own group, because their names change during lifecycle.
  - Roles          : if SDDC Manager is given, the script asks it which VMs are the
                     vCenter, SDDC Manager, NSX Manager and NSX Edge nodes, and sets
                     restart priorities in the VCF 9.1 startup order: vCenter highest,
                     SDDC Manager high, NSX Manager medium, NSX Edge / VNA and
                     protection and recovery appliances low; VCF Operations, VSP
                     nodes, license server, cloud proxy, Ops for networks and VCF
                     Automation lowest. Without SDDC Manager the VM
                     guest hostname / name is matched against -RolePatterns.
  - Rules          : SHOULD run on the primary site. DRS keeps VMs there; vSphere HA
                     may restart them on the secondary site when the primary fails.
  - Anti-affinity  : NSX Manager nodes (role from SDDC Manager) plus the AntiAffinity design
                     rules. An existing enabled anti-affinity rule that already separates the
                     same VMs (such as the one VCF creates for NSX) is kept and not duplicated.
  - Isolation test : Plan, Apply and Report ping every isolation address from every host
                     over vmk0 (the interface vSphere HA uses). Apply stops before any
                     change if an address answers no host at all (likely a typo or a
                     wrong IP); an address that fails on some hosts only is reported.
                     -SkipIsolationTest skips it.
  - Names          : derived from the cluster name, e.g. <cluster>-az1-hosts, <cluster>-aa-<name>.

.MODES
  Plan     (default) show every change, change nothing
  Apply    make the changes (after a JSON backup)
  Report   audit the cluster against KB 417356 and the design overrides, OK / FAIL per item (CSV)
  Rollback remove the groups/rules this script created and restore the HA/DRS
           values and restart priorities from a backup file

.EXAMPLES
  .\Set-VcfVmscStretchedCluster.ps1 -ConfigFile .\vmsc-config.psd1                 # plan
  .\Set-VcfVmscStretchedCluster.ps1 -ConfigFile .\vmsc-config.psd1 -Mode Apply
  .\Set-VcfVmscStretchedCluster.ps1 -ConfigFile .\vmsc-config.psd1 -Mode Report
  .\Set-VcfVmscStretchedCluster.ps1 -ConfigFile .\vmsc-config.psd1 -Mode Rollback -RollbackFile .\vmsc-output\backup-<cluster>-<time>.json

.NOTES
  Requires PowerShell 7+, VMware PowerCLI (VMware.VimAutomation.Core, .Vds is not needed).
  Provided as-is. Validate in your environment and with your storage vendor (KB 417356:
  Broadcom does not test vMSC storage solutions). Re-run after lifecycle operations of
  VCF Management Services, so recreated nodes join their VM group again.
#>
[CmdletBinding()]
param(
    [string]$ConfigFile,
    [ValidateSet('Plan','Apply','Report','Rollback')][string]$Mode = 'Plan',
    [string]$RollbackFile,

    [string]$vCenter,
    [string]$ClusterName,
    [string]$SddcManager,                       # optional, for role discovery

    [string]$PrimarySite   = 'AZ1',
    [string]$SecondarySite = 'AZ2',
    [string]$AzTagCategory = 'AZ',
    [string[]]$Az1Hosts,                        # optional, overrides tags
    [string[]]$Az2Hosts,
    [switch]$SetHostTags,

    [string[]]$ExcludeVmPatterns = @('vCLS*'),
    [string[]]$VspNamePatterns   = @('*-sr[0-9][0-9]-*'),
    [string]$VspManagedByPattern = 'cluster-api|capv|vsp|kubernetes|k8s',
    [string]$NamePrefix,                        # default: cluster name
    [string[]]$IsolationAddressAz1,             # one or more site-local IPs per site (max 10 in total)
    [string[]]$IsolationAddressAz2,
    [string]$IsolationVmk = 'vmk0',             # interface for the isolation address reachability test
    [switch]$SkipIsolationTest,                 # skip the ping test (e.g. ICMP blocked on purpose)
    [string[]]$VmscDatastores,                  # default: all shared datastores of the cluster

    [hashtable]$RolePatterns = @{
        vCenter     = @('*-vc[0-9]*','*vcenter*')
        SddcManager = @('*sddc*')
        NsxEdge     = @('*edge*','*-en[0-9]*')
        Vlsr        = @('*vlsr*','*srm*')
        Nsx         = @('*nsx*')
    },
    # restart priority follows the VCF 9.1 management domain startup order (techdocs: Start the Management Domain):
    # vCenter (with the hosts) > SDDC Manager > NSX Manager > NSX Edge / VNA, protection and recovery appliances >
    # VCF Operations, VCF management services (VSP), license server, cloud proxy, Ops for networks, VCF Automation.
    # HA has five levels, so steps 6-11 share 'lowest'.
    [hashtable]$RolePriority = @{
        vCenter = 'highest'; SddcManager = 'high'; Nsx = 'medium'; NsxEdge = 'low'; Vlsr = 'low'; Other = 'lowest'; Vsp = 'lowest'
    },
    # ---- design overrides (the LLD is leading over the KB) ----
    [string]$DesignSource = 'KB 417356 defaults',
    [ValidateSet('vmMonitoringDisabled','vmMonitoringOnly','vmAndAppMonitoring')]
    [string]$VmMonitoring = 'vmAndAppMonitoring',  # KB 417356: VM and application monitoring
    [hashtable]$AntiAffinity = @{},                # @{ 'ops-nodes' = @('*-ops1[a-c]') }
    [int]$MaxRttMs = 10,
    # HA: what happens to VMs on an isolated host (KB: powerOff; shutdown needs VMware Tools; none = leave powered on)
    [ValidateSet('powerOff','shutdown','none')][string]$IsolationResponse = 'powerOff',
    # HA: datastore failure handling. ApdTimeoutSeconds 0 = leave the vSphere default (180 s)
    [ValidateSet('disabled','warning','restartAggressive')][string]$PdlResponse = 'restartAggressive',
    [ValidateSet('disabled','warning','restartConservative','restartAggressive')][string]$ApdResponse = 'restartConservative',
    [ValidateRange(0,3600)][int]$ApdTimeoutSeconds = 0,
    [ValidateSet('none','reset')][string]$ApdReaction = 'none',
    # HA admission control. KB: Percentage 50 / 50. HostFailures = tolerate N hosts (cluster resource percentage computed
    # from N), FailoverHosts = dedicated failover hosts (-AdmissionControlFailoverHosts), Disabled = off (not recommended).
    [ValidateSet('Percentage','HostFailures','FailoverHosts','Disabled')][string]$AdmissionControlMode = 'Percentage',
    [ValidateRange(0,100)][int]$AdmissionControlCpuPercent = 50,
    [ValidateRange(0,100)][int]$AdmissionControlMemoryPercent = 50,
    [ValidateRange(1,31)][int]$AdmissionControlHostFailures = 1,
    [string[]]$AdmissionControlFailoverHosts,
    [ValidateRange(0,100)][int]$PerformanceDegradationPercent = 100,
    # DRS
    [ValidateRange(1,5)][int]$DrsMigrationThreshold = 3,
    [ValidateSet('fullyAutomated','partiallyAutomated','manual')][string]$DrsAutomation = 'fullyAutomated',
    # VMs per site. Keys are site names (same as PrimarySite / SecondarySite), values are VM name patterns.
    #   VmSitePreference : should-rule, DRS prefers that site, HA may still restart the VM on the other site
    #   VmSiteMustRun    : must-rule, the VM stays on that site, HA will NOT restart it on the other site
    [hashtable]$VmSitePreference = @{},
    [hashtable]$VmSiteMustRun    = @{},
    # HA datastore heartbeating. Empty policy = leave as it is. Per-host count 0 = vSphere default (2).
    [ValidateSet('','allFeasibleDsWithUserPreference','userSelectedDs','allFeasibleDs')][string]$HeartbeatPolicy = '',
    [string[]]$HeartbeatDatastores,
    [ValidateRange(0,5)][int]$HeartbeatDatastoresPerHost = 0,
    [string]$OutputDir
)
$KbVmMonitoring = 'vmAndAppMonitoring'
# KB 417356 values: a design value that differs from these is marked [design]
$Kb = @{ IsolationResponse = 'powerOff'; PdlResponse = 'restartAggressive'; ApdResponse = 'restartConservative'; ApdReaction = 'none'
         AdmissionControlMode = 'Percentage'; Percent = 50; Perf = 100; DrsRate = 3; DrsAuto = 'fullyAutomated' }
function Get-DesignTag($isDesign) { if ($isDesign) { ' [design]' } else { '' } }

$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSVersion.Major -lt 7) { throw 'PowerShell 7 or later is required (pwsh).' }

# ---------- config file (values only fill parameters not given on the command line) ----------
if (-not $ConfigFile) {
    # no -ConfigFile: use vmsc-config.psd1 next to the script or in the current folder, if present
    $ConfigFile = @((Join-Path $PSScriptRoot 'vmsc-config.psd1'), (Join-Path (Get-Location) 'vmsc-config.psd1')) |
        Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($ConfigFile) { Write-Host "Using config file $ConfigFile" -ForegroundColor Cyan }
}
if ($ConfigFile) {
    if (-not (Test-Path $ConfigFile)) { throw "Config file not found: $ConfigFile" }
    $cfg = Import-PowerShellDataFile -Path $ConfigFile
    foreach ($k in $cfg.Keys) {
        if (-not $PSBoundParameters.ContainsKey($k)) { Set-Variable -Name $k -Value $cfg[$k] -Scope Script }
    }
}
foreach ($req in 'vCenter','ClusterName') { if (-not (Get-Variable $req -ValueOnly)) { throw "Missing -$req. Copy vmsc-config.example.psd1 to vmsc-config.psd1, fill it in and run again (or pass -ConfigFile <path>, or -$req on the command line)." } }
if (-not $NamePrefix) { $NamePrefix = $ClusterName }
$az1Key = $PrimarySite.ToLower(); $az2Key = $SecondarySite.ToLower()
$N = [ordered]@{
    HgPrimary   = "$NamePrefix-$az1Key-hosts"
    HgSecondary = "$NamePrefix-$az2Key-hosts"
    VmgMgmt     = "$NamePrefix-mgmt-vms"
    VmgVsp      = "$NamePrefix-vsp-vms"
    RuleMgmt    = "$NamePrefix-mgmt-vms-should-$az1Key"
    RuleVsp     = "$NamePrefix-vsp-vms-should-$az1Key"
}

# ---------- output + logging ----------
if (-not $OutputDir) { $OutputDir = Join-Path (Get-Location) 'vmsc-output' }
New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null
$Stamp   = '{0:yyyyMMdd-HHmmss}' -f (Get-Date)
$LogFile = Join-Path $OutputDir "$ClusterName-$Mode-$Stamp.log"
$Report  = [System.Collections.Generic.List[object]]::new()
function Write-VmscLog($msg, $color = 'Gray') {
    $line = '{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $msg
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
    Write-Host $line -ForegroundColor $color
}
function Step($what) {
    switch ($Mode) {
        'Apply'    { Write-VmscLog "  APPLY  $what" 'Cyan' }
        'Rollback' { Write-VmscLog "  UNDO   $what" 'Cyan' }
        default    { Write-VmscLog "  PLAN   $what" 'Yellow' }
    }
}
function Check($kbItem, $ok, $detail) {
    $s = if ($ok -eq $true) { 'OK' } elseif ($ok -eq $false) { 'FAIL' } else { 'INFO' }
    $Report.Add([pscustomobject]@{ KbItem = $kbItem; Status = $s; Detail = "$detail" })
    Write-VmscLog ("  {0,-5} {1,-44} {2}" -f $s, $kbItem, $detail) $(switch ($s) { 'OK' {'Green'} 'FAIL' {'Red'} default {'Gray'} })
}
$Doing = $Mode -in 'Apply','Rollback'

# ---------- connect ----------
foreach ($i in 1..3) { try { Import-Module VMware.VimAutomation.Core -ErrorAction Stop -WarningAction SilentlyContinue | Out-Null; break } catch { if ($i -eq 3) { throw }; Start-Sleep 2 } }
Set-PowerCLIConfiguration -InvalidCertificateAction Ignore -DefaultVIServerMode Single -Scope Session -Confirm:$false | Out-Null
if ($DefaultVIServers) { Disconnect-VIServer -Server * -Force -Confirm:$false -ErrorAction SilentlyContinue }
$cred = Get-Credential -Message "vCenter $vCenter$(if ($SddcManager) { " and SDDC Manager $SddcManager" })"
$vc = Connect-VIServer -Server $vCenter -Credential $cred -WarningAction SilentlyContinue
$cl = Get-Cluster -Name $ClusterName
Write-VmscLog "===== Set-VcfVmscStretchedCluster  cluster=$ClusterName  mode=$Mode  (KB 417356 + design: $DesignSource) =====" 'Cyan'

function Get-ClusterView { Get-View $cl.Id -Property ConfigurationEx, Name }
function Get-Name($moref) { if ($moref) { (Get-View $moref -Property Name).Name } }

# ---------- backup (Apply and Rollback) ----------
function Save-Backup {
    $cv = Get-ClusterView; $c = $cv.ConfigurationEx; $das = $c.DasConfig; $drs = $c.DrsConfig
    $ac = $das.AdmissionControlPolicy
    $b = [ordered]@{
        Cluster = $ClusterName; TakenAt = (Get-Date).ToString('s'); Names = $N
        Groups  = @($c.Group | Where-Object { $_ } | ForEach-Object { [ordered]@{ Name = $_.Name; Type = $_.GetType().Name; Members = @($(if ($_.Host) { $_.Host | ForEach-Object { Get-Name $_ } } elseif ($_.Vm) { $_.Vm | ForEach-Object { Get-Name $_ } })) } })
        Rules   = @($c.Rule  | Where-Object { $_ } | ForEach-Object { [ordered]@{ Name = $_.Name; Type = $_.GetType().Name; Enabled = $_.Enabled; Mandatory = $_.Mandatory; VmGroup = $_.VmGroupName; HostGroup = $_.AffineHostGroupName } })
        Drs     = [ordered]@{ Enabled = $drs.Enabled; DefaultVmBehavior = "$($drs.DefaultVmBehavior)"; VmotionRate = $drs.VmotionRate }
        Das     = [ordered]@{
            Enabled = $das.Enabled; HostMonitoring = $das.HostMonitoring; VmMonitoring = $das.VmMonitoring; VmComponentProtecting = $das.VmComponentProtecting
            AdmissionControlEnabled = $das.AdmissionControlEnabled; IsolationResponse = "$($das.DefaultVmSettings.IsolationResponse)"; RestartPriority = "$($das.DefaultVmSettings.RestartPriority)"
            Pdl = "$($das.DefaultVmSettings.VmComponentProtectionSettings.VmStorageProtectionForPDL)"; Apd = "$($das.DefaultVmSettings.VmComponentProtectionSettings.VmStorageProtectionForAPD)"
            AcType = $(if ($ac) { $ac.GetType().Name }); AcCpu = $ac.CpuFailoverResourcesPercent; AcMem = $ac.MemoryFailoverResourcesPercent
            AcAuto = $ac.AutoComputePercentages; AcFailoverLevel = $ac.FailoverLevel; AcPerfDegradation = $ac.ResourceReductionToToleratePercent
            AcFailoverHosts = @(if ($ac -is [VMware.Vim.ClusterFailoverHostAdmissionControlPolicy]) { $ac.FailoverHosts | ForEach-Object { Get-Name $_ } })
            ApdDelay = $das.DefaultVmSettings.VmComponentProtectionSettings.VmTerminateDelayForAPDSec; ApdReaction = "$($das.DefaultVmSettings.VmComponentProtectionSettings.VmReactionOnAPDCleared)"
            HbPolicy = "$($das.HBDatastoreCandidatePolicy)"; HbDs = @($das.HeartbeatDatastore | Where-Object { $_ } | ForEach-Object { Get-Name $_ })
            Options = @($das.Option | Where-Object { $_ } | ForEach-Object { [ordered]@{ Key = $_.Key; Value = "$($_.Value)" } })
        }
        DasVm   = @($c.DasVmConfig | Where-Object { $_ } | ForEach-Object { [ordered]@{ Vm = Get-Name $_.Key; RestartPriority = "$($_.DasSettings.RestartPriority)" } })
    }
    $f = Join-Path $OutputDir "backup-$ClusterName-$Stamp.json"
    $b | ConvertTo-Json -Depth 8 | Set-Content $f -Encoding UTF8
    Write-VmscLog "Backup: $f" 'Green'
}

# =====================================================================
# ROLLBACK
# =====================================================================
if ($Mode -eq 'Rollback') {
    if (-not $RollbackFile -or -not (Test-Path $RollbackFile)) { throw 'Give -RollbackFile <backup-*.json>' }
    Save-Backup
    $b = Get-Content $RollbackFile -Raw | ConvertFrom-Json
    $names = $b.Names
    Write-VmscLog "Restoring from $RollbackFile (taken $($b.TakenAt))" 'Cyan'
    $hadGroups = @($b.Groups.Name); $hadRules = @($b.Rules.Name)
    foreach ($r in @($names.RuleMgmt, $names.RuleVsp)) {
        if ($r -in $hadRules) { continue }
        $x = Get-DrsVMHostRule -Cluster $cl -Name $r -ErrorAction SilentlyContinue
        if ($x) { Step "remove rule $r"; Remove-DrsVMHostRule -Rule $x -Confirm:$false }
    }
    $pfx = $names.VmgMgmt -replace '-mgmt-vms$',''
    $aaPrefix = "$pfx-aa-"
    foreach ($x in @(Get-DrsRule -Cluster $cl -Type VMAntiAffinity -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "$aaPrefix*" })) {
        if ($x.Name -in $hadRules) { continue }
        Step "remove anti-affinity rule $($x.Name)"; Remove-DrsRule -Rule $x -Confirm:$false
    }
    foreach ($x in @(Get-DrsVMHostRule -Cluster $cl -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "$pfx-pref-*" -or $_.Name -like "$pfx-pin-*" })) {
        if ($x.Name -in $hadRules) { continue }
        Step "remove site rule $($x.Name)"; Remove-DrsVMHostRule -Rule $x -Confirm:$false
    }
    foreach ($x in @(Get-DrsClusterGroup -Cluster $cl -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "$pfx-pref-*" -or $_.Name -like "$pfx-pin-*" })) {
        if ($x.Name -in $hadGroups) { continue }
        Step "remove site group $($x.Name)"; Remove-DrsClusterGroup -DrsClusterGroup $x -Confirm:$false
    }
    foreach ($g in @($names.VmgMgmt, $names.VmgVsp, $names.HgPrimary, $names.HgSecondary)) {
        if ($g -in $hadGroups) { continue }
        $x = Get-DrsClusterGroup -Cluster $cl -Name $g -ErrorAction SilentlyContinue
        if ($x) { Step "remove group $g"; Remove-DrsClusterGroup -DrsClusterGroup $x -Confirm:$false }
    }
    $cv = Get-ClusterView
    $spec = New-Object VMware.Vim.ClusterConfigSpecEx
    $spec.DrsConfig = New-Object VMware.Vim.ClusterDrsConfigInfo
    $spec.DrsConfig.Enabled = $b.Drs.Enabled; $spec.DrsConfig.DefaultVmBehavior = $b.Drs.DefaultVmBehavior; $spec.DrsConfig.VmotionRate = $b.Drs.VmotionRate
    $d = $b.Das
    $spec.DasConfig = New-Object VMware.Vim.ClusterDasConfigInfo
    $spec.DasConfig.Enabled = $d.Enabled; $spec.DasConfig.HostMonitoring = $d.HostMonitoring; $spec.DasConfig.VmMonitoring = $d.VmMonitoring
    $spec.DasConfig.VmComponentProtecting = $d.VmComponentProtecting; $spec.DasConfig.AdmissionControlEnabled = $d.AdmissionControlEnabled
    $spec.DasConfig.DefaultVmSettings = New-Object VMware.Vim.ClusterDasVmSettings
    if ($d.IsolationResponse) { $spec.DasConfig.DefaultVmSettings.IsolationResponse = $d.IsolationResponse }
    if ($d.RestartPriority)   { $spec.DasConfig.DefaultVmSettings.RestartPriority = $d.RestartPriority }
    $vmcp = New-Object VMware.Vim.ClusterVmComponentProtectionSettings
    if ($d.Pdl) { $vmcp.VmStorageProtectionForPDL = $d.Pdl }; if ($d.Apd) { $vmcp.VmStorageProtectionForAPD = $d.Apd }
    if ($null -ne $d.ApdDelay -and $d.ApdDelay -gt 0) { $vmcp.VmTerminateDelayForAPDSec = $d.ApdDelay }
    if ($d.ApdReaction) { $vmcp.VmReactionOnAPDCleared = $d.ApdReaction }
    $spec.DasConfig.DefaultVmSettings.VmComponentProtectionSettings = $vmcp
    if ($d.AcType -eq 'ClusterFailoverResourcesAdmissionControlPolicy') {
        $ac = New-Object VMware.Vim.ClusterFailoverResourcesAdmissionControlPolicy
        $ac.CpuFailoverResourcesPercent = $d.AcCpu; $ac.MemoryFailoverResourcesPercent = $d.AcMem
        $ac.AutoComputePercentages = $d.AcAuto; if ($d.AcFailoverLevel) { $ac.FailoverLevel = $d.AcFailoverLevel }
        if ($null -ne $d.AcPerfDegradation) { $ac.ResourceReductionToToleratePercent = $d.AcPerfDegradation }
        $spec.DasConfig.AdmissionControlPolicy = $ac
    } elseif ($d.AcType -eq 'ClusterFailoverHostAdmissionControlPolicy') {
        $ac = New-Object VMware.Vim.ClusterFailoverHostAdmissionControlPolicy
        $ac.FailoverHosts = @($d.AcFailoverHosts | ForEach-Object { (Get-VMHost -Name $_ -Location $cl).ExtensionData.MoRef })
        if ($d.AcFailoverLevel) { $ac.FailoverLevel = $d.AcFailoverLevel }
        if ($null -ne $d.AcPerfDegradation) { $ac.ResourceReductionToToleratePercent = $d.AcPerfDegradation }
        $spec.DasConfig.AdmissionControlPolicy = $ac
    }
    if ($d.HbPolicy) { $spec.DasConfig.HBDatastoreCandidatePolicy = $d.HbPolicy }
    if (@($d.HbDs).Count) { $spec.DasConfig.HeartbeatDatastore = @($d.HbDs | ForEach-Object { (Get-Datastore -RelatedObject $cl | Where-Object Name -eq $_).ExtensionData.MoRef }) }
    # options: restore old values; options the script added get an empty value (= removed)
    $cur = @($cv.ConfigurationEx.DasConfig.Option | Where-Object { $_ })
    $old = @{}; foreach ($o in @($d.Options)) { $old[$o.Key] = $o.Value }
    $opts = foreach ($k in @((0..9 | ForEach-Object { "das.isolationaddress$_" }) + 'das.usedefaultisolationaddress' + 'das.heartbeatDsPerHost')) {
        if ($old.ContainsKey($k) -or ($cur | Where-Object Key -eq $k)) { $o = New-Object VMware.Vim.OptionValue; $o.Key = $k; $o.Value = $(if ($old.ContainsKey($k)) { $old[$k] } else { '' }); $o }
    }
    if ($opts) { $spec.DasConfig.Option = @($opts) }
    # restart priorities
    $oldVm = @{}; foreach ($v in @($b.DasVm)) { $oldVm[$v.Vm] = $v.RestartPriority }
    $vmSpecs = foreach ($e in @($cv.ConfigurationEx.DasVmConfig | Where-Object { $_ })) {
        $vmName = Get-Name $e.Key
        $s = New-Object VMware.Vim.ClusterDasVmConfigSpec
        if ($oldVm.ContainsKey($vmName)) {
            if ($oldVm[$vmName] -eq "$($e.DasSettings.RestartPriority)") { continue }
            $s.Operation = 'edit'; $s.Info = New-Object VMware.Vim.ClusterDasVmConfigInfo; $s.Info.Key = $e.Key
            $s.Info.DasSettings = New-Object VMware.Vim.ClusterDasVmSettings; $s.Info.DasSettings.RestartPriority = $oldVm[$vmName]
        } else { $s.Operation = 'remove'; $s.RemoveKey = $e.Key }
        Step "restart priority $vmName -> $(if ($oldVm.ContainsKey($vmName)) { $oldVm[$vmName] } else { 'cluster default (override removed)' })"
        $s
    }
    if ($vmSpecs) { $spec.DasVmConfigSpec = @($vmSpecs) }
    Step 'restore DRS + HA settings from backup'
    $t = $cv.ReconfigureComputeResource_Task($spec, $true)
    Wait-Task -Task (Get-Task -Id "Task-$($t.Value)") | Out-Null
    Write-VmscLog 'Rollback done.' 'Green'
    Write-VmscLog "Log: $LogFile"; Disconnect-VIServer -Server $vc -Confirm:$false; return
}

# =====================================================================
# DISCOVERY
# =====================================================================
Write-VmscLog '----- Hosts per site -----' 'Cyan'
$hosts = @(Get-VMHost -Location $cl | Sort-Object Name)
function Resolve-HostList($list) { foreach ($hn in $list) { $h = $hosts | Where-Object { $_.Name -eq $hn -or $_.Name -like "$hn.*" }; if (-not $h) { throw "host '$hn' not found in $ClusterName" }; $h } }
if ($Az1Hosts -and $Az2Hosts) {
    $site1 = @(Resolve-HostList $Az1Hosts); $site2 = @(Resolve-HostList $Az2Hosts); $src = 'parameters'
    if ($SetHostTags) {
        $cat = Get-TagCategory -Name $AzTagCategory -ErrorAction SilentlyContinue
        if (-not $cat) { Step "create tag category '$AzTagCategory' (single, VMHost)"; if ($Doing) { $cat = New-TagCategory -Name $AzTagCategory -Cardinality Single -EntityType VMHost } }
        foreach ($pair in @(@($PrimarySite, $site1), @($SecondarySite, $site2))) {
            $tag = if ($cat) { Get-Tag -Category $cat -Name $pair[0] -ErrorAction SilentlyContinue }
            if (-not $tag) { Step "create tag '$($pair[0])' in '$AzTagCategory'"; if ($Doing) { $tag = New-Tag -Name $pair[0] -Category $cat } }
            foreach ($h in $pair[1]) {
                $has = Get-TagAssignment -Entity $h -Category $AzTagCategory -ErrorAction SilentlyContinue
                if ($has.Tag.Name -ne $pair[0]) { Step "tag $($h.Name) = $($pair[0])"; if ($Doing) { if ($has) { $has | Remove-TagAssignment -Confirm:$false }; New-TagAssignment -Entity $h -Tag $tag | Out-Null } }
            }
        }
    }
} else {
    $src = "tags $AzTagCategory/$PrimarySite,$SecondarySite"
    $assign = @(Get-TagAssignment -Entity $hosts -Category $AzTagCategory -ErrorAction SilentlyContinue)
    $site1 = @($assign | Where-Object { $_.Tag.Name -eq $PrimarySite } | ForEach-Object { $_.Entity })
    $site2 = @($assign | Where-Object { $_.Tag.Name -eq $SecondarySite } | ForEach-Object { $_.Entity })
    if (-not $site1 -or -not $site2) { throw "No hosts tagged $AzTagCategory/$PrimarySite and /$SecondarySite. Tag them, or use -Az1Hosts/-Az2Hosts (with -SetHostTags to create the tags)." }
}
Write-VmscLog "  source : $src"
Write-VmscLog "  $PrimarySite (primary)  : $($site1.Name -join ', ')"
Write-VmscLog "  $SecondarySite (secondary): $($site2.Name -join ', ')"
$untagged = @($hosts | Where-Object { $_.Name -notin @($site1.Name + $site2.Name) })

Write-VmscLog '----- VMs (dynamic) -----' 'Cyan'
$allVms = @(Get-VM -Location $cl | Sort-Object Name)
$excluded = @($allVms | Where-Object { $vmNm = $_.Name; $ExcludeVmPatterns | Where-Object { $vmNm -like $_ } })
$cand = @($allVms | Where-Object { $_.Name -notin $excluded.Name })
$vsp = @($cand | Where-Object {
    $mb = $_.ExtensionData.Config.ManagedBy
    $vmNm = $_.Name
    # name pattern first; ManagedBy only when it points at Kubernetes/Cluster API (other appliances can be 'managed by' an extension too)
    ($VspNamePatterns | Where-Object { $vmNm -like $_ }) -or ($mb -and $mb.ExtensionKey -match $VspManagedByPattern)
})
$mgmt = @($cand | Where-Object { $_.Name -notin $vsp.Name })

# roles: SDDC Manager API first, name/guest hostname patterns as fallback
$roleOf = @{}
if ($SddcManager) {
    try {
        $tok = Invoke-RestMethod -Method Post -Uri "https://$SddcManager/v1/tokens" -SkipCertificateCheck -ContentType 'application/json' `
                -Body (@{ username = $cred.UserName; password = $cred.GetNetworkCredential().Password } | ConvertTo-Json)
        $h = @{ Authorization = "Bearer $($tok.accessToken)" }
        $get = { param($p) (Invoke-RestMethod -Uri "https://$SddcManager$p" -Headers $h -SkipCertificateCheck).elements }
        $fq = @{}
        foreach ($x in (& $get '/v1/vcenters'))      { $fq[$x.fqdn.ToLower()] = 'vCenter' }
        foreach ($x in (& $get '/v1/sddc-managers')) { $fq[$x.fqdn.ToLower()] = 'SddcManager' }
        foreach ($nc in (& $get '/v1/nsxt-clusters')) { foreach ($node in @($nc.nodes)) { $fq[$node.fqdn.ToLower()] = 'Nsx' } }
        try {
            foreach ($ec in (& $get '/v1/edge-clusters')) { foreach ($node in @($ec.edgeNodes)) {
                $en = "$(if ($node.hostName) { $node.hostName } else { $node.fqdn })".ToLower()
                if ($en) { $fq[$en] = 'NsxEdge' } } }
        } catch { Write-VmscLog "  edge clusters not read from SDDC Manager ($($_.Exception.Message)) - using name patterns" 'Yellow' }
        foreach ($vm in $mgmt) {
            $gh = "$($vm.ExtensionData.Guest.HostName)".ToLower()
            $hit = $fq.Keys | Where-Object { $_ -eq $gh -or $_.Split('.')[0] -eq $vm.Name.ToLower() -or $_.Split('.')[0] -eq $gh.Split('.')[0] } | Select-Object -First 1
            if ($hit) { $roleOf[$vm.Name] = $fq[$hit] }
        }
        Write-VmscLog "  roles from SDDC Manager: $($roleOf.Count) VM(s) recognised" 'Green'
    } catch { Write-VmscLog "  SDDC Manager role discovery failed ($($_.Exception.Message)) - using name patterns" 'Yellow' }
}
foreach ($vm in $mgmt) {
    if ($roleOf.ContainsKey($vm.Name)) { continue }
    foreach ($r in 'vCenter','SddcManager','NsxEdge','Vlsr','Nsx') {
        if ($RolePatterns[$r] | Where-Object { $vm.Name -like $_ }) { $roleOf[$vm.Name] = $r; break }
    }
}
foreach ($vm in $mgmt) { Write-VmscLog ("  mgmt : {0,-34} role {1}" -f $vm.Name, $(if ($roleOf[$vm.Name]) { $roleOf[$vm.Name] } else { 'Other' })) }
foreach ($vm in $vsp)  { Write-VmscLog ("  vsp  : {0,-34} (managed by Kubernetes / VCF Management Services)" -f $vm.Name) }
foreach ($vm in $excluded) { Write-VmscLog "  excl : $($vm.Name)" }
if ($vsp.Count -gt $site1.Count) { Write-VmscLog "  NOTE: $($vsp.Count) VSP nodes vs $($site1.Count) hosts in $PrimarySite. With host anti-affinity between those nodes, DRS keeps some on $SecondarySite (should-rule, expected)." 'Yellow' }

# per-site VM design (VmSitePreference = should-rule, VmSiteMustRun = must-rule). These VMs leave the default groups.
$siteHg = @{ $PrimarySite = $N.HgPrimary; $SecondarySite = $N.HgSecondary }
$siteSets = [System.Collections.Generic.List[object]]::new(); $taken = @{}
foreach ($kind in 'pin','pref') {
    $src = if ($kind -eq 'pin') { $VmSiteMustRun } else { $VmSitePreference }
    foreach ($site in @($src.Keys)) {
        if (-not $siteHg.ContainsKey($site)) { throw "Site '$site' in $(if ($kind -eq 'pin') {'VmSiteMustRun'} else {'VmSitePreference'}) is not '$PrimarySite' or '$SecondarySite'." }
        $pats = @($src[$site])
        $hit  = @($cand | Where-Object { $vmNm = $_.Name; $pats | Where-Object { $vmNm -like $_ } })
        $vms  = @($hit | Where-Object { -not $taken.ContainsKey($_.Name) })
        foreach ($v in @($hit | Where-Object { $taken.ContainsKey($_.Name) })) { Write-VmscLog "  site rule: $($v.Name) matches more than one site entry, first one wins ($($taken[$v.Name]))" 'Yellow' }
        if (-not $vms) { Write-VmscLog "  site rule $kind/${site}: no VM matches $($pats -join ', ') - skipped" 'Yellow'; continue }
        foreach ($v in $vms) { $taken[$v.Name] = "$kind $site" }
        $sk = $site.ToLower(); $must = ($kind -eq 'pin')
        $siteSets.Add([pscustomobject]@{ Kind = $kind; Site = $site; Must = $must; Vms = $vms; HostGroup = $siteHg[$site]
            Group = "$NamePrefix-$kind-$sk-vms"; Rule = "$NamePrefix-$kind-$sk-vms-$(if ($must) {'must'} else {'should'})-$sk" })
        Write-VmscLog ("  site  : {0,-6} {1} {2} [design]" -f $site, $(if ($must) {'MUST run on  '} else {'prefers      '}), ($vms.Name -join ', ')) $(if ($must) {'Yellow'} else {'Gray'})
        if ($must) { Write-VmscLog "  WARNING: must-rule for $($vms.Name -join ', '): vSphere HA will NOT restart these VMs on $(if ($site -eq $PrimarySite) {$SecondarySite} else {$PrimarySite}) when $site fails." 'Yellow' }
    }
}
$mgmtG = @($mgmt | Where-Object { -not $taken.ContainsKey($_.Name) })
$vspG  = @($vsp  | Where-Object { -not $taken.ContainsKey($_.Name) })

# desired VM-VM anti-affinity sets: NSX managers (VCF) + design rules
$aaWanted = [ordered]@{}
$nsxVms = @($mgmt | Where-Object { $roleOf[$_.Name] -eq 'Nsx' })
if ($nsxVms.Count -ge 2) { $aaWanted['nsx-managers'] = [pscustomobject]@{ Vms = $nsxVms; Design = $false } }
foreach ($k in $AntiAffinity.Keys) {
    $pats = @($AntiAffinity[$k]); $vms = @($cand | Where-Object { $vmNm = $_.Name; $pats | Where-Object { $vmNm -like $_ } })
    if ($vms.Count -ge 2) { $aaWanted[$k] = [pscustomobject]@{ Vms = $vms; Design = $true } }
    else { Write-VmscLog "  anti-affinity '$k': $($vms.Count) VM(s) match $($pats -join ', ') - needs 2 or more, skipped" 'Yellow' }
}
$vmNameById = @{}; foreach ($v in $allVms) { $vmNameById[$v.Id] = $v.Name }
$existingAa = @(Get-DrsRule -Cluster $cl -Type VMAntiAffinity -ErrorAction SilentlyContinue | ForEach-Object {
    [pscustomobject]@{ Rule = $_; Name = $_.Name; Enabled = $_.Enabled; VmNames = @($_.VMIds | ForEach-Object { $vmNameById[$_] }) } })
function Find-AaCover([string[]]$want) {
    foreach ($r in $existingAa) { if ($r.Enabled -and -not ($want | Where-Object { $_ -notin $r.VmNames })) { return $r } }
}
foreach ($k in $aaWanted.Keys) { Write-VmscLog ("  anti-affinity {0,-16} {1}{2}" -f $k, ($aaWanted[$k].Vms.Name -join ', '), (Get-DesignTag $aaWanted[$k].Design)) }

# =====================================================================
# ISOLATION ADDRESS REACHABILITY (Plan, Apply, Report)
# =====================================================================
$isoTest = @(@($IsolationAddressAz1) + @($IsolationAddressAz2) | Where-Object { $_ })
if (-not $isoTest -and $Mode -eq 'Report') {
    # no addresses given: test the ones that are configured on the cluster
    $isoTest = @((Get-ClusterView).ConfigurationEx.DasConfig.Option |
        Where-Object { $_ -and $_.Key -match '^das\.isolationaddress\d$' } | ForEach-Object { "$($_.Value)" })
}
if ($SkipIsolationTest) { Write-VmscLog '  skip   isolation address reachability (-SkipIsolationTest)' 'Yellow' }
elseif ($isoTest) {
    Write-VmscLog "----- Isolation address reachability (ping over $IsolationVmk from every host) -----" 'Cyan'
    $testHosts = @($site1 + $site2)
    $esxcli = @{}
    $noneReach = @()
    foreach ($ip in $isoTest) {
        $failed = @(foreach ($h in $testHosts) {
            $ok = $false
            try {
                if (-not $esxcli[$h.Name]) { $esxcli[$h.Name] = Get-EsxCli -VMHost $h -V2 }
                $r = $esxcli[$h.Name].network.diag.ping.Invoke(@{ host = $ip; interface = $IsolationVmk; count = 2 })
                $ok = ([int]$r.Summary.Received + [int]$r.Summary.Recieved) -gt 0   # esxcli has spelled it both ways
            } catch { Write-Verbose "ping $ip from $($h.Name): $($_.Exception.Message)" }
            if (-not $ok) { $h.Name }
        })
        Check "Isolation address $ip reachable" (-not $failed) $(if ($failed) { "no reply from $($failed.Count) of $($testHosts.Count) host(s): $($failed -join ', ')" } else { "all $($testHosts.Count) hosts reply" })
        if ($failed.Count -eq $testHosts.Count) { $noneReach += $ip }
    }
    if ($noneReach) {
        $msg = "Isolation address(es) $($noneReach -join ', ') answer from no host: check the IPs, or use -SkipIsolationTest if ICMP is blocked on purpose."
        if ($Mode -eq 'Apply') { throw "$msg Nothing was changed." }
        Write-VmscLog "  NOTE: $msg Apply will stop on this." 'Yellow'
    }
}

$cv = Get-ClusterView; $c = $cv.ConfigurationEx; $das = $c.DasConfig; $drs = $c.DrsConfig

# =====================================================================
# REPORT
# =====================================================================
if ($Mode -eq 'Report') {
    Write-VmscLog '----- KB 417356 audit -----' 'Cyan'
    $grp = { param($gName) $c.Group | Where-Object { $_ -and $_.Name -eq $gName } }
    Check 'Hosts split over two sites' ($site1.Count -gt 0 -and $site2.Count -gt 0 -and -not $untagged) "$PrimarySite $($site1.Count), $SecondarySite $($site2.Count)$(if ($untagged) { ", not assigned: $($untagged.Name -join ', ')" })"
    Check "DRS: automation = $DrsAutomation$(Get-DesignTag ($DrsAutomation -ne $Kb.DrsAuto))" ($drs.Enabled -and "$($drs.DefaultVmBehavior)" -eq $DrsAutomation) "$($drs.Enabled) / $($drs.DefaultVmBehavior)"
    Check "DRS: migration threshold $DrsMigrationThreshold$(Get-DesignTag ($DrsMigrationThreshold -ne $Kb.DrsRate))" ($drs.VmotionRate -eq $DrsMigrationThreshold) "$($drs.VmotionRate)"
    Check 'HA: host monitoring enabled' ($das.Enabled -and $das.HostMonitoring -eq 'enabled') "$($das.HostMonitoring)"
    Check "HA: host isolation response = $IsolationResponse$(Get-DesignTag ($IsolationResponse -ne $Kb.IsolationResponse))" ("$($das.DefaultVmSettings.IsolationResponse)" -eq $IsolationResponse) "$($das.DefaultVmSettings.IsolationResponse)"
    $vmcp = $das.DefaultVmSettings.VmComponentProtectionSettings
    Check "HA: PDL = $PdlResponse$(Get-DesignTag ($PdlResponse -ne $Kb.PdlResponse))" ($das.VmComponentProtecting -eq 'enabled' -and "$($vmcp.VmStorageProtectionForPDL)" -eq $PdlResponse) "$($das.VmComponentProtecting) / $($vmcp.VmStorageProtectionForPDL)"
    Check "HA: APD = $ApdResponse$(Get-DesignTag ($ApdResponse -ne $Kb.ApdResponse))" ("$($vmcp.VmStorageProtectionForAPD)" -eq $ApdResponse) "$($vmcp.VmStorageProtectionForAPD)"
    if ($ApdTimeoutSeconds -gt 0) { Check "HA: APD timeout $ApdTimeoutSeconds s [design]" ($vmcp.VmTerminateDelayForAPDSec -eq $ApdTimeoutSeconds) "$($vmcp.VmTerminateDelayForAPDSec)" }
    if ($ApdReaction -ne $Kb.ApdReaction) { Check "HA: response when APD clears = $ApdReaction [design]" ("$($vmcp.VmReactionOnAPDCleared)" -eq $ApdReaction) "$($vmcp.VmReactionOnAPDCleared)" }
    Check "HA: VM monitoring = $VmMonitoring$(Get-DesignTag ($VmMonitoring -ne $KbVmMonitoring))" ($das.VmMonitoring -eq $VmMonitoring) "$($das.VmMonitoring)$(if ($VmMonitoring -ne $KbVmMonitoring) { " (KB: $KbVmMonitoring, design: $DesignSource)" })"
    $ac = $das.AdmissionControlPolicy
    $acNow = "$(if ($ac) { "$($ac.GetType().Name) cpu $($ac.CpuFailoverResourcesPercent)% mem $($ac.MemoryFailoverResourcesPercent)% auto $($ac.AutoComputePercentages) hosts $($ac.FailoverLevel)" } else { 'none' }), enabled $($das.AdmissionControlEnabled)"
    $acDesign = ($AdmissionControlMode -ne $Kb.AdmissionControlMode -or $AdmissionControlCpuPercent -ne $Kb.Percent -or $AdmissionControlMemoryPercent -ne $Kb.Percent)
    switch ($AdmissionControlMode) {
        'Percentage'   { Check "HA: admission control $AdmissionControlCpuPercent% CPU / $AdmissionControlMemoryPercent% memory$(Get-DesignTag $acDesign)" ($das.AdmissionControlEnabled -and $ac -is [VMware.Vim.ClusterFailoverResourcesAdmissionControlPolicy] -and -not $ac.AutoComputePercentages -and $ac.CpuFailoverResourcesPercent -eq $AdmissionControlCpuPercent -and $ac.MemoryFailoverResourcesPercent -eq $AdmissionControlMemoryPercent) $acNow }
        'HostFailures' { Check "HA: admission control tolerates $AdmissionControlHostFailures host failure(s) [design]" ($das.AdmissionControlEnabled -and $ac -is [VMware.Vim.ClusterFailoverResourcesAdmissionControlPolicy] -and $ac.AutoComputePercentages -and $ac.FailoverLevel -eq $AdmissionControlHostFailures) $acNow }
        'FailoverHosts'{ $fh = @(if ($ac -is [VMware.Vim.ClusterFailoverHostAdmissionControlPolicy]) { $ac.FailoverHosts | ForEach-Object { Get-Name $_ } }); $wantFh = @(Resolve-HostList $AdmissionControlFailoverHosts | ForEach-Object Name)
                         Check "HA: admission control failover hosts $($wantFh -join ', ') [design]" ($das.AdmissionControlEnabled -and $ac -is [VMware.Vim.ClusterFailoverHostAdmissionControlPolicy] -and -not ($wantFh | Where-Object { $_ -notin $fh }) -and $fh.Count -eq $wantFh.Count) "$($fh -join ', ')" }
        'Disabled'     { Check 'HA: admission control disabled [design]' (-not $das.AdmissionControlEnabled) $acNow }
    }
    if ($AdmissionControlMode -ne 'Disabled') { Check "HA: performance degradation tolerated $PerformanceDegradationPercent%$(Get-DesignTag ($PerformanceDegradationPercent -ne $Kb.Perf))" ($ac.ResourceReductionToToleratePercent -eq $PerformanceDegradationPercent) "$($ac.ResourceReductionToToleratePercent)" }
    $o = @{}; foreach ($x in @($das.Option | Where-Object { $_ })) { $o[$x.Key] = "$($x.Value)" }
    $isoNow = @(0..9 | ForEach-Object { $o["das.isolationaddress$_"] } | Where-Object { $_ })
    foreach ($p in @(@($PrimarySite, $IsolationAddressAz1), @($SecondarySite, $IsolationAddressAz2))) {
        $want = @($p[1] | Where-Object { $_ })
        if ($want) { Check "HA: isolation address(es) site $($p[0])" (-not ($want | Where-Object { $_ -notin $isoNow })) "want $($want -join ', ') | set $($isoNow -join ', ')" }
    }
    if (-not ($IsolationAddressAz1 -or $IsolationAddressAz2)) { Check 'HA: isolation addresses (at least one per site)' ($isoNow.Count -ge 2) "$($isoNow -join ', ')" }
    Check 'HA: das.usedefaultisolationaddress false' ($o['das.usedefaultisolationaddress'] -eq 'false') "$($o['das.usedefaultisolationaddress'])"
    $hbNow = @($das.HeartbeatDatastore | Where-Object { $_ } | ForEach-Object { Get-Name $_ })
    $hbPolWant = if ($HeartbeatPolicy) { $HeartbeatPolicy } elseif ($HeartbeatDatastores) { 'allFeasibleDsWithUserPreference' }
    if ($hbPolWant) { Check "HA: heartbeat datastore policy = $hbPolWant [design]" ("$($das.HBDatastoreCandidatePolicy)" -eq $hbPolWant) "$($das.HBDatastoreCandidatePolicy)" }
    if ($HeartbeatDatastores) { Check "HA: heartbeat datastores $($HeartbeatDatastores -join ', ') [design]" (-not ($HeartbeatDatastores | Where-Object { $_ -notin $hbNow })) "set: $($hbNow -join ', ')" }
    if ($HeartbeatDatastoresPerHost -gt 0) { Check "HA: das.heartbeatDsPerHost $HeartbeatDatastoresPerHost [design]" ($o['das.heartbeatDsPerHost'] -eq "$HeartbeatDatastoresPerHost") "$($o['das.heartbeatDsPerHost'])" }
    Check 'DRS host group site A' ([bool](& $grp $N.HgPrimary)) $N.HgPrimary
    Check 'DRS host group site B' ([bool](& $grp $N.HgSecondary)) $N.HgSecondary
    $g = & $grp $N.VmgMgmt
    $inG = @(if ($g) { $g.Vm | ForEach-Object { Get-Name $_ } })
    $miss = @($mgmtG | Where-Object { $_.Name -notin $inG })
    Check 'DRS VM group management components' ($g -and -not $miss) "$($N.VmgMgmt)$(if ($miss) { ' - missing: ' + ($miss.Name -join ', ') })"
    if ($vspG) {
        $g2 = & $grp $N.VmgVsp; $inG2 = @(if ($g2) { $g2.Vm | ForEach-Object { Get-Name $_ } })
        $miss2 = @($vspG | Where-Object { $_.Name -notin $inG2 })
        Check 'DRS VM group management services nodes' ($g2 -and -not $miss2) "$($N.VmgVsp)$(if ($miss2) { ' - missing (re-run Apply): ' + ($miss2.Name -join ', ') })"
    }
    foreach ($rn in @($(if ($mgmtG) { $N.RuleMgmt })) + @($(if ($vspG) { $N.RuleVsp }))) {
        $r = $c.Rule | Where-Object { $_ -and $_.Name -eq $rn }
        Check "VM/Host rule $rn" ($r -and $r.Enabled -and -not $r.Mandatory -and $r.AffineHostGroupName -eq $N.HgPrimary) "$(if ($r) { "enabled $($r.Enabled), must $($r.Mandatory), host group $($r.AffineHostGroupName)" } else { 'missing' })"
    }
    foreach ($ss in $siteSets) {
        $sg = & $grp $ss.Group; $inS = @(if ($sg) { $sg.Vm | ForEach-Object { Get-Name $_ } }); $missS = @($ss.Vms | Where-Object { $_.Name -notin $inS })
        Check "Site VMs $($ss.Site) $(if ($ss.Must) {'must'} else {'should'}) [design]" ($sg -and -not $missS) "$($ss.Group)$(if ($missS) { ' - missing: ' + ($missS.Name -join ', ') })"
        $r = $c.Rule | Where-Object { $_ -and $_.Name -eq $ss.Rule }
        Check "VM/Host rule $($ss.Rule) [design]" ($r -and $r.Enabled -and ($r.Mandatory -eq $ss.Must) -and $r.AffineHostGroupName -eq $ss.HostGroup) "$(if ($r) { "enabled $($r.Enabled), must $($r.Mandatory), host group $($r.AffineHostGroupName)" } else { 'missing' })"
    }
    $wrongPrio = foreach ($vm in @($mgmt + $vsp)) {
        $role = if ($vm.Name -in $vsp.Name) { 'Vsp' } elseif ($roleOf[$vm.Name]) { $roleOf[$vm.Name] } else { 'Other' }
        $e = $c.DasVmConfig | Where-Object { $_ -and $_.Key.Value -eq $vm.ExtensionData.MoRef.Value }
        $now = if ($e) { "$($e.DasSettings.RestartPriority)" } else { 'cluster default' }
        if ($now -ne $RolePriority[$role]) { "$($vm.Name) $now (want $($RolePriority[$role]))" }
    }
    Check "VM overrides: restart priority per role$(Get-DesignTag ($DesignSource -ne 'KB 417356 defaults'))" (-not $wrongPrio) $(if ($wrongPrio) { $wrongPrio -join '; ' } else { "$(@($mgmt + $vsp).Count) VM(s) as wanted" })
    foreach ($k in $aaWanted.Keys) {
        $cov = Find-AaCover @($aaWanted[$k].Vms.Name)
        Check "Anti-affinity $k$(Get-DesignTag $aaWanted[$k].Design)" ([bool]$cov) $(if ($cov) { "rule $($cov.Name)" } else { 'missing: ' + ($aaWanted[$k].Vms.Name -join ', ') })
    }
}

# =====================================================================
# PLAN / APPLY
# =====================================================================
if ($Mode -in 'Plan','Apply') {
    if ($Mode -eq 'Apply') { Save-Backup }

    Write-VmscLog '----- DRS groups -----' 'Cyan'
    function Sync-Group($name, [switch]$IsHost, $members) {
        if (-not $members) { Write-VmscLog "  skip ${name}: no members"; return }
        $g = Get-DrsClusterGroup -Cluster $cl -Name $name -ErrorAction SilentlyContinue
        if (-not $g) {
            Step "create $(if ($IsHost) {'host'} else {'VM'}) group $name ($($members.Count))"
            if ($Doing) { if ($IsHost) { New-DrsClusterGroup -Cluster $cl -Name $name -VMHost $members | Out-Null } else { New-DrsClusterGroup -Cluster $cl -Name $name -VM $members | Out-Null } }
            return
        }
        $cur = @($g.Member | ForEach-Object { $_.Name })
        $add = @($members | Where-Object { $_.Name -notin $cur }); $rem = @($g.Member | Where-Object { $_.Name -notin $members.Name })
        if (-not $add -and -not $rem) { Write-VmscLog "  ok     $name"; return }
        if ($add) { Step "add to ${name}: $($add.Name -join ', ')"; if ($Doing) { if ($IsHost) { Set-DrsClusterGroup -DrsClusterGroup $g -Add -VMHost $add | Out-Null } else { Set-DrsClusterGroup -DrsClusterGroup $g -Add -VM $add | Out-Null } } }
        if ($rem) { Step "remove from ${name}: $($rem.Name -join ', ')"; if ($Doing) { $g = Get-DrsClusterGroup -Cluster $cl -Name $name; if ($IsHost) { Set-DrsClusterGroup -DrsClusterGroup $g -Remove -VMHost $rem | Out-Null } else { Set-DrsClusterGroup -DrsClusterGroup $g -Remove -VM $rem | Out-Null } } }
    }
    Sync-Group $N.HgPrimary   -IsHost $site1
    Sync-Group $N.HgSecondary -IsHost $site2
    Sync-Group $N.VmgMgmt $mgmtG
    Sync-Group $N.VmgVsp  $vspG
    foreach ($ss in $siteSets) { Sync-Group $ss.Group $ss.Vms }

    Write-VmscLog "----- VM/Host rules (should run on $PrimarySite) -----" 'Cyan'
    function Sync-Rule($name, $vmg, $hg, $type = 'ShouldRunOn') {
        $r = Get-DrsVMHostRule -Cluster $cl -Name $name -ErrorAction SilentlyContinue
        if ($r -and $r.Type -eq $type -and $r.Enabled -and $r.VMGroup.Name -eq $vmg -and $r.VMHostGroup.Name -eq $hg) { Write-VmscLog "  ok     $name"; return }
        if ($r) { Step "update $name"; if ($Doing) { Set-DrsVMHostRule -Rule $r -Type $type -Enabled $true -VMGroup (Get-DrsClusterGroup -Cluster $cl -Name $vmg) -VMHostGroup (Get-DrsClusterGroup -Cluster $cl -Name $hg) | Out-Null }; return }
        Step "create ${name}: $vmg $(if ($type -eq 'MustRunOn') {'MUST'} else {'SHOULD'}) run on $hg$(if ($type -eq 'MustRunOn') {' [design]'})"
        if ($Doing) { New-DrsVMHostRule -Cluster $cl -Name $name -VMGroup (Get-DrsClusterGroup -Cluster $cl -Name $vmg) -VMHostGroup (Get-DrsClusterGroup -Cluster $cl -Name $hg) -Type $type -Enabled $true | Out-Null }
    }
    if ($mgmtG) { Sync-Rule $N.RuleMgmt $N.VmgMgmt $N.HgPrimary }
    if ($vspG)  { Sync-Rule $N.RuleVsp  $N.VmgVsp  $N.HgPrimary }
    foreach ($ss in $siteSets) { Sync-Rule $ss.Rule $ss.Group $ss.HostGroup $(if ($ss.Must) { 'MustRunOn' } else { 'ShouldRunOn' }) }

    Write-VmscLog '----- VM-VM anti-affinity -----' 'Cyan'
    foreach ($k in $aaWanted.Keys) {
        $want = $aaWanted[$k].Vms; $rn = "$NamePrefix-aa-$k"
        $cov = Find-AaCover @($want.Name)
        if ($cov) { Write-VmscLog "  ok     $k separated by rule $($cov.Name)"; continue }
        $own = $existingAa | Where-Object Name -eq $rn
        if ($own) { Step "update $rn : $($want.Name -join ', ')$(Get-DesignTag $aaWanted[$k].Design)"; if ($Doing) { Set-DrsRule -Rule $own.Rule -VM $want -Enabled $true | Out-Null } }
        else      { Step "create $rn : separate $($want.Name -join ', ')$(Get-DesignTag $aaWanted[$k].Design)"; if ($Doing) { New-DrsRule -Cluster $cl -Name $rn -KeepTogether $false -VM $want -Enabled $true | Out-Null } }
    }

    Write-VmscLog "----- vSphere DRS + HA (KB 417356, design: $DesignSource) -----" 'Cyan'
    $acDesignPlan = ($AdmissionControlMode -ne $Kb.AdmissionControlMode -or $AdmissionControlCpuPercent -ne $Kb.Percent -or $AdmissionControlMemoryPercent -ne $Kb.Percent)
    $spec = New-Object VMware.Vim.ClusterConfigSpecEx
    $spec.DrsConfig = New-Object VMware.Vim.ClusterDrsConfigInfo
    $spec.DrsConfig.Enabled = $true; $spec.DrsConfig.DefaultVmBehavior = $DrsAutomation; $spec.DrsConfig.VmotionRate = $DrsMigrationThreshold
    $spec.DasConfig = New-Object VMware.Vim.ClusterDasConfigInfo
    $spec.DasConfig.Enabled = $true; $spec.DasConfig.HostMonitoring = 'enabled'; $spec.DasConfig.VmMonitoring = $VmMonitoring
    $spec.DasConfig.VmComponentProtecting = 'enabled'; $spec.DasConfig.AdmissionControlEnabled = ($AdmissionControlMode -ne 'Disabled')
    switch ($AdmissionControlMode) {
        'Percentage' {
            $ac = New-Object VMware.Vim.ClusterFailoverResourcesAdmissionControlPolicy
            $ac.CpuFailoverResourcesPercent = $AdmissionControlCpuPercent; $ac.MemoryFailoverResourcesPercent = $AdmissionControlMemoryPercent; $ac.AutoComputePercentages = $false
            $ac.FailoverLevel = 1; $ac.ResourceReductionToToleratePercent = $PerformanceDegradationPercent
            try { $ac.PMemAdmissionControlEnabled = $false } catch { Write-Verbose 'PMem admission control not available on this vSphere API version' }
        }
        'HostFailures' {
            # "cluster resource percentage", computed by vSphere from the number of host failures to tolerate
            $ac = New-Object VMware.Vim.ClusterFailoverResourcesAdmissionControlPolicy
            $ac.AutoComputePercentages = $true; $ac.FailoverLevel = $AdmissionControlHostFailures; $ac.ResourceReductionToToleratePercent = $PerformanceDegradationPercent
            try { $ac.PMemAdmissionControlEnabled = $false } catch { Write-Verbose 'PMem admission control not available on this vSphere API version' }
        }
        'FailoverHosts' {
            if (-not $AdmissionControlFailoverHosts) { throw 'AdmissionControlMode FailoverHosts needs -AdmissionControlFailoverHosts.' }
            $fh = @(Resolve-HostList $AdmissionControlFailoverHosts)
            if (-not ($fh | Where-Object { $_.Name -in $site1.Name }) -or -not ($fh | Where-Object { $_.Name -in $site2.Name })) {
                Write-VmscLog '  WARNING: all dedicated failover hosts are in one site - after a site failure there is no failover capacity. Use at least one per site.' 'Yellow' }
            $ac = New-Object VMware.Vim.ClusterFailoverHostAdmissionControlPolicy
            $ac.FailoverHosts = @($fh | ForEach-Object { $_.ExtensionData.MoRef }); $ac.FailoverLevel = $fh.Count; $ac.ResourceReductionToToleratePercent = $PerformanceDegradationPercent
        }
        default { $ac = $null; Write-VmscLog '  WARNING: admission control disabled by design - HA no longer guarantees restart capacity after a failure.' 'Yellow' }
    }
    if ($ac) { $spec.DasConfig.AdmissionControlPolicy = $ac }
    $spec.DasConfig.DefaultVmSettings = New-Object VMware.Vim.ClusterDasVmSettings
    $spec.DasConfig.DefaultVmSettings.IsolationResponse = $IsolationResponse
    $vmcp = New-Object VMware.Vim.ClusterVmComponentProtectionSettings
    $vmcp.VmStorageProtectionForPDL = $PdlResponse; $vmcp.VmStorageProtectionForAPD = $ApdResponse; $vmcp.VmReactionOnAPDCleared = $ApdReaction
    if ($ApdTimeoutSeconds -gt 0) { $vmcp.VmTerminateDelayForAPDSec = $ApdTimeoutSeconds }
    $spec.DasConfig.DefaultVmSettings.VmComponentProtectionSettings = $vmcp
    Step "DRS: $DrsAutomation, migration threshold $DrsMigrationThreshold$(Get-DesignTag (($DrsAutomation -ne $Kb.DrsAuto) -or ($DrsMigrationThreshold -ne $Kb.DrsRate)))"
    Step "HA : host monitoring, restart VMs, isolation $IsolationResponse$(Get-DesignTag ($IsolationResponse -ne $Kb.IsolationResponse)), PDL $PdlResponse$(Get-DesignTag ($PdlResponse -ne $Kb.PdlResponse)), APD $ApdResponse$(Get-DesignTag ($ApdResponse -ne $Kb.ApdResponse))$(if ($ApdTimeoutSeconds -gt 0) { ", APD timeout $ApdTimeoutSeconds s [design]" }), VM monitoring $VmMonitoring$(Get-DesignTag ($VmMonitoring -ne $KbVmMonitoring))"
    $acText = switch ($AdmissionControlMode) {
        'Percentage'   { "$AdmissionControlCpuPercent% CPU / $AdmissionControlMemoryPercent% memory$(Get-DesignTag $acDesignPlan)" }
        'HostFailures' { "tolerate $AdmissionControlHostFailures host failure(s) [design]" }
        'FailoverHosts'{ "dedicated failover hosts $($AdmissionControlFailoverHosts -join ', ') [design]" }
        default        { 'DISABLED [design]' } }
    Step "HA : admission control $acText, performance degradation $PerformanceDegradationPercent%$(Get-DesignTag ($PerformanceDegradationPercent -ne $Kb.Perf)), PMem off"
    $dasOpts = [System.Collections.Generic.List[object]]::new()
    $iso1 = @($IsolationAddressAz1 | Where-Object { $_ }); $iso2 = @($IsolationAddressAz2 | Where-Object { $_ })
    if ($iso1 -and $iso2) {
        $iso = @(); $isoSite = @()
        for ($i = 0; $i -lt [Math]::Max($iso1.Count, $iso2.Count); $i++) {
            if ($i -lt $iso1.Count) { $iso += $iso1[$i]; $isoSite += $PrimarySite }
            if ($i -lt $iso2.Count) { $iso += $iso2[$i]; $isoSite += $SecondarySite }
        }
        if ($iso.Count -gt 10) { throw "vSphere HA supports at most 10 isolation addresses (das.isolationaddress0-9); $($iso.Count) given." }
        $curKeys = @($c.DasConfig.Option | Where-Object { $_ } | ForEach-Object Key)
        $opts = for ($i = 0; $i -lt 10; $i++) {
            $k = "das.isolationaddress$i"
            if ($i -lt $iso.Count) { New-Object VMware.Vim.OptionValue -Property @{ Key = $k; Value = $iso[$i] } }
            elseif ($k -in $curKeys) { New-Object VMware.Vim.OptionValue -Property @{ Key = $k; Value = '' } }   # remove stale higher index
        }
        foreach ($ov in (@($opts) + (New-Object VMware.Vim.OptionValue -Property @{ Key = 'das.usedefaultisolationaddress'; Value = 'false' }))) { if ($ov) { $dasOpts.Add($ov) } }
        $desc = for ($i = 0; $i -lt $iso.Count; $i++) { "das.isolationaddress$i $($iso[$i]) ($($isoSite[$i]))" }
        Step "HA : $($desc -join ', '), das.usedefaultisolationaddress false"
    } else { Write-VmscLog '  skip   isolation addresses: give -IsolationAddressAz1/-IsolationAddressAz2 (a site-local IP per site, not a gateway shared between sites)' 'Yellow' }

    # datastore heartbeating (design)
    $hbPol = if ($HeartbeatPolicy) { $HeartbeatPolicy } elseif ($HeartbeatDatastores) { 'allFeasibleDsWithUserPreference' }
    if ($hbPol -eq 'userSelectedDs' -and -not $HeartbeatDatastores) { throw 'HeartbeatPolicy userSelectedDs needs -HeartbeatDatastores.' }
    if ($hbPol) { $spec.DasConfig.HBDatastoreCandidatePolicy = $hbPol }
    if ($HeartbeatDatastores) {
        $hbDs = @(Get-Datastore -RelatedObject $cl | Where-Object { $_.Name -in $HeartbeatDatastores })
        $hbMissing = @($HeartbeatDatastores | Where-Object { $_ -notin $hbDs.Name })
        if ($hbMissing) { throw "Heartbeat datastore(s) not found on cluster ${ClusterName}: $($hbMissing -join ', ')" }
        foreach ($d in ($hbDs | Where-Object { -not $_.ExtensionData.Summary.MultipleHostAccess })) { Write-VmscLog "  WARNING: heartbeat datastore $($d.Name) is not visible to all hosts" 'Yellow' }
        $spec.DasConfig.HeartbeatDatastore = @($hbDs | ForEach-Object { $_.ExtensionData.MoRef })
    }
    if ($HeartbeatDatastoresPerHost -gt 0) { $dasOpts.Add((New-Object VMware.Vim.OptionValue -Property @{ Key = 'das.heartbeatDsPerHost'; Value = "$HeartbeatDatastoresPerHost" })) }
    if ($hbPol -or $HeartbeatDatastoresPerHost -gt 0) { Step "HA : datastore heartbeating $hbPol$(if ($HeartbeatDatastores) { ' on ' + ($HeartbeatDatastores -join ', ') })$(if ($HeartbeatDatastoresPerHost -gt 0) { ", $HeartbeatDatastoresPerHost per host" }) [design]" }
    if ($dasOpts.Count) { $spec.DasConfig.Option = @($dasOpts) }

    $vmSpecs = foreach ($vm in @($mgmt + $vsp)) {
        $role = if ($vm.Name -in $vsp.Name) { 'Vsp' } elseif ($roleOf[$vm.Name]) { $roleOf[$vm.Name] } else { 'Other' }
        $prio = $RolePriority[$role]
        $e = $c.DasVmConfig | Where-Object { $_ -and $_.Key.Value -eq $vm.ExtensionData.MoRef.Value }
        if ($e -and "$($e.DasSettings.RestartPriority)" -eq $prio) { continue }
        $s = New-Object VMware.Vim.ClusterDasVmConfigSpec
        $s.Operation = $(if ($e) { 'edit' } else { 'add' })
        $s.Info = New-Object VMware.Vim.ClusterDasVmConfigInfo; $s.Info.Key = $vm.ExtensionData.MoRef
        $s.Info.DasSettings = New-Object VMware.Vim.ClusterDasVmSettings; $s.Info.DasSettings.RestartPriority = $prio
        Step "restart priority $($vm.Name) ($role) -> $prio"
        $s
    }
    if ($vmSpecs) { $spec.DasVmConfigSpec = @($vmSpecs) }
    if ($Doing) {
        $t = $cv.ReconfigureComputeResource_Task($spec, $true)
        Wait-Task -Task (Get-Task -Id "Task-$($t.Value)") | Out-Null
        Write-VmscLog '  DRS/HA configuration applied' 'Green'
    }
}

# =====================================================================
# CONSTRAINTS (all modes except Rollback): SIOC + latency
# =====================================================================
Write-VmscLog '----- Constraints: Storage I/O Control, host latency -----' 'Cyan'
$dsList = if ($VmscDatastores) { @(Get-Datastore -Name $VmscDatastores) } else { @(Get-Datastore -RelatedObject $cl | Where-Object { $_.ExtensionData.Summary.MultipleHostAccess }) }
foreach ($ds in $dsList) {
    if ($Mode -eq 'Report') { Check "SIOC off on vMSC datastore $($ds.Name)" (-not $ds.StorageIOControlEnabled) "SIOC enabled: $($ds.StorageIOControlEnabled)" }
    elseif ($ds.StorageIOControlEnabled) { Step "disable Storage I/O Control on $($ds.Name)"; if ($Doing) { Set-Datastore -Datastore $ds -StorageIOControlEnabled $false | Out-Null } }
    else { Write-VmscLog "  ok     SIOC disabled on $($ds.Name)" }
}
try {
    $a = $site1[0]; $b2 = $site2[0]
    $ip = ((Get-View (Get-View $b2.Id -Property ConfigManager).ConfigManager.NetworkSystem -Property NetworkInfo).NetworkInfo.Vnic | Where-Object Device -eq 'vmk0').Spec.Ip.IpAddress
    $p = (Get-EsxCli -VMHost $a -V2).network.diag.ping.Invoke(@{ host = $ip; interface = 'vmk0'; count = 10 })
    $max = [double]$p.Summary.RoundtripMax; $maxMs = if ($max -gt 100) { $max / 1000 } else { $max }   # recent builds report microseconds
    Check "Host-to-host RTT <= $MaxRttMs ms" ($maxMs -le $MaxRttMs) ("{0} -> {1}: max {2:N2} ms" -f $a.Name, $b2.Name, $maxMs)
} catch { Check "Host-to-host RTT <= $MaxRttMs ms" $null "not measured: $($_.Exception.Message)" }
Check 'Storage vendor tested vMSC with VCF 9.x' $null 'manual: confirm with your storage vendor (Broadcom does not test vMSC solutions)'

if ($Report.Count) { $Report | Export-Csv (Join-Path $OutputDir "$ClusterName-report-$Stamp.csv") -NoTypeInformation -Encoding UTF8 }
if ($Mode -eq 'Report') {
    $f = @($Report | Where-Object Status -eq 'FAIL').Count
    Write-VmscLog $(if ($f) { "RESULT: $f item(s) not compliant with KB 417356 / design ($DesignSource)" } else { "RESULT: compliant with KB 417356 and the design ($DesignSource) for the items checked here" }) $(if ($f) {'Red'} else {'Green'})
}
if ($Mode -eq 'Plan') { Write-VmscLog 'Plan only - nothing changed. Run with -Mode Apply to make these changes.' 'Yellow' }
Write-VmscLog "Log: $LogFile"
Disconnect-VIServer -Server $vc -Confirm:$false
