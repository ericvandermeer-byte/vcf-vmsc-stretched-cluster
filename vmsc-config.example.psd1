@{
    # ----- environment -----
    vCenter      = 'vcenter-mgmt.example.local'
    ClusterName  = 'mgmt-cluster-01'
    SddcManager  = 'sddc-manager.example.local'     # optional: role discovery for restart priorities

    # ----- sites -----
    # Default: hosts are read from vSphere tags (category AZ, tags AZ1 / AZ2).
    # Or list them here and add -SetHostTags on the first run to create the tags.
    PrimarySite   = 'AZ1'
    SecondarySite = 'AZ2'
    AzTagCategory = 'AZ'
    # Az1Hosts    = @('esx01.example.local','esx03.example.local','esx05.example.local','esx07.example.local')
    # Az2Hosts    = @('esx02.example.local','esx04.example.local','esx06.example.local','esx08.example.local')

    # ----- HA isolation addresses: one always-reachable IP per site, NOT a gateway that moves between sites -----
    # One or more per site (e.g. both switches of a pair); max 10 in total. A host is isolated only when none answer.
    IsolationAddressAz1 = @('192.0.2.10','192.0.2.11')
    IsolationAddressAz2 = @('198.51.100.10','198.51.100.11')
    # SkipIsolationTest = $true                     # skip the reachability ping (only if ICMP is blocked on purpose)

    # ----- VM discovery -----
    ExcludeVmPatterns = @('vCLS*')                 # VMs that must NOT get a site preference
    VspNamePatterns   = @('*-sr[0-9][0-9]-*')      # VCF Management Services nodes (names change during lifecycle)

    # ----- design overrides: where your design (LLD) differs from KB 417356, the design is leading -----
    # DesignSource = 'Customer LLD v1.0'
    # VmMonitoring = 'vmMonitoringDisabled'         # KB: vmAndAppMonitoring
    # RolePriority = @{ vCenter = 'high'; SddcManager = 'high'; Nsx = 'high'; NsxEdge = 'low'; Vlsr = 'low'; Other = 'lowest'; Vsp = 'lowest' }
    # AntiAffinity = @{ 'ops-nodes' = @('*-ops1[a-c]'); 'ops-collectors' = @('*-ops1-cp*') }

    # HA: what happens to VMs on an isolated host / when a datastore fails (KB: powerOff, restartAggressive, restartConservative)
    # IsolationResponse = 'shutdown'                # powerOff | shutdown (needs VMware Tools) | none
    # PdlResponse       = 'restartAggressive'       # disabled | warning | restartAggressive
    # ApdResponse       = 'restartAggressive'       # disabled | warning | restartConservative | restartAggressive
    # ApdTimeoutSeconds = 120                       # 0 = leave the vSphere default (180)
    # ApdReaction       = 'none'                    # none | reset

    # HA admission control (KB: Percentage 50 / 50) and performance degradation (KB: 100)
    # AdmissionControlMode          = 'Percentage'  # Percentage | HostFailures | FailoverHosts | Disabled
    # AdmissionControlCpuPercent    = 40
    # AdmissionControlMemoryPercent = 40
    # AdmissionControlHostFailures  = 2             # only with HostFailures
    # AdmissionControlFailoverHosts = @('esx01.example.local','esx02.example.local')   # only with FailoverHosts, one per site
    # PerformanceDegradationPercent = 25

    # DRS (KB: fullyAutomated, threshold 3)
    # DrsAutomation         = 'partiallyAutomated'
    # DrsMigrationThreshold = 2

    # VMs per site. Keys are the site names (PrimarySite / SecondarySite), values are VM name patterns.
    # VmSitePreference = @{ 'AZ2' = @('*-ops1b') }   # should-rule: prefers AZ2, HA may still restart it on AZ1
    # VmSiteMustRun    = @{ 'AZ1' = @('*-license*') }  # must-rule: pinned to AZ1, HA will NOT restart it on AZ2

    # Datastore heartbeating (not touched when omitted)
    # HeartbeatPolicy            = 'allFeasibleDsWithUserPreference'
    # HeartbeatDatastores        = @('vmsc-ds-az1','vmsc-ds-az2')
    # HeartbeatDatastoresPerHost = 4

    # ----- optional -----
    # NamePrefix     = 'mgmt-cluster-01'           # default: cluster name
    # VmscDatastores = @('vmsc-ds-01')             # default: all shared datastores of the cluster
    # OutputDir      = 'C:\vmsc-output'
}
