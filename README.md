# VCF 9.x vMSC stretched cluster: the manual steps from KB 417356, scripted

VMware Cloud Foundation 9.x supports a cluster stretched over two sites on
array-based replicated storage (vSphere Metro Storage Cluster, vMSC), for example
FC or NFS principal storage in the management domain. Unlike a vSAN stretched
cluster there is no VCF workflow for it: VCF treats a vMSC like any other cluster.
[KB 417356](https://knowledge.broadcom.com/external/article/417356) therefore lists
the steps you do by hand. `Set-VcfVmscStretchedCluster.ps1` does those steps,
and audits them.

## What the script does, per KB step

| KB 417356 step | Script |
|---|---|
| Configure vSphere HA settings | Host monitoring, restart VMs, isolation = power off and restart, PDL = power off and restart, APD = conservative, VM and application monitoring |
| Admission control | 1 host, cluster resource percentage, override 50% CPU / 50% memory, performance degradation 100%, PMem off |
| Advanced options | `das.isolationaddress0..9`: one or more per site (index 0 = site A, 1 = site B as in the KB, extra addresses alternate after that), `das.usedefaultisolationaddress=false` |
| Configure vSphere DRS settings | Fully automated, migration threshold 3 |
| Configure DRS host groups | `<cluster>-az1-hosts`, `<cluster>-az2-hosts` from vSphere tags or a host list |
| Configure DRS VM groups | `<cluster>-mgmt-vms` (all VMs, discovered dynamically) and `<cluster>-vsp-vms` (VCF Management Services nodes) |
| Create VM/Host rules | VM groups **should** run on the primary site host group |
| Configure VM overrides (restart priority) | Follows the VCF 9.1 management domain startup order: vCenter highest, SDDC Manager high, NSX Manager medium, NSX Edge / VNA and protection and recovery appliances low; VCF Operations, VCF management services (VSP), license server, cloud proxy, Ops for networks and VCF Automation lowest. HA has five priority levels, so the last six startup steps share one level (roles from the SDDC Manager API or name patterns) |
| Storage I/O Control not supported on a vMSC datastore | Checked and disabled on the shared datastores |
| Max 10 ms RTT between hosts | Measured from a site A host to a site B host |

## Design choices

- **Dynamic VMs.** Every VM in the cluster gets the primary-site preference unless it
  matches `ExcludeVmPatterns`. In the first management cluster only management
  components should run, so nothing is forgotten when you add VCF Automation or
  VCF Operations for logs later. Re-run the script and they join the group.
- **VCF Management Services nodes** get their own VM group. They are recreated with
  new names during lifecycle operations, so re-run the script afterwards.
- **Roles from the source of truth.** With `SddcManager` set, the script asks SDDC
  Manager (`/v1/vcenters`, `/v1/sddc-managers`, `/v1/nsxt-clusters`) which VMs are
  vCenter, SDDC Manager and NSX Manager, and sets restart priorities from that.
- **Should, not must.** DRS keeps the VMs on the primary site. vSphere HA can still
  restart them on the secondary site when the primary site fails. KB 417356 does not
  prescribe should or must; a must-rule would block that failover.
- **Sites as vSphere tags** (category `AZ`, tags `AZ1`/`AZ2`). Visible in vCenter,
  self-documenting. `-Az1Hosts`/`-Az2Hosts` with `-SetHostTags` creates them.

## Usage

```powershell
Copy-Item .\vmsc-config.example.psd1 .\vmsc-config.psd1   # edit it
.\Set-VcfVmscStretchedCluster.ps1 -ConfigFile .\vmsc-config.psd1                 # Plan (default): shows every change
.\Set-VcfVmscStretchedCluster.ps1 -ConfigFile .\vmsc-config.psd1 -Mode Apply     # backup + changes
.\Set-VcfVmscStretchedCluster.ps1 -ConfigFile .\vmsc-config.psd1 -Mode Report    # audit, OK/FAIL per KB item, CSV
.\Set-VcfVmscStretchedCluster.ps1 -ConfigFile .\vmsc-config.psd1 -Mode Rollback -RollbackFile .\vmsc-output\backup-<cluster>-<time>.json
```

Plan, Apply and Report also ping every isolation address from every host over vmk0, the
interface vSphere HA uses. A host that loses its HA heartbeats and reaches none of these
addresses declares itself isolated and powers off its VMs, so every line must be OK, for
the addresses of both sites. Apply stops before any change when an address answers no host
at all (usually a typo or a wrong IP). Use `-SkipIsolationTest` if ICMP is blocked on purpose.

`Test-IsolationAddresses.ps1` runs only that ping test, for quick troubleshooting without
the rest of the script.

Requirements: PowerShell 7+, VMware PowerCLI. An account with rights to change
cluster configuration (and to read SDDC Manager, if used).

## What the script cannot do for you

- **Storage vendor validation.** Broadcom does not test vMSC solutions; confirm with
  your vendor that the solution is tested with VCF 9.x, and check its replication
  latency limit (often 5 ms RTT).
- **Network model.** For the *initial* management domain cluster, KB 417356 supports
  only "Stretch All Layer-2 Networks" in the VCF Installer and SDDC Manager workflows.
- **Isolation addresses.** Choose one always-reachable IP per site. A first-hop
  gateway that can move between sites is not a good choice.
- **VCF Management Services anti-affinity.** With more nodes than primary-site hosts,
  some nodes stay on the secondary site. Expected with a should-rule.

## Conformance: KB 417356 as baseline, your design is leading

The script applies and audits every KB 417356 recommendation. Where the customer design (LLD) decides
differently, the design wins: put the design values in the config file and the script applies those
instead, and Report checks against them and marks the line `[design]`.

| Config key | KB 417356 / script default | Example design override |
|---|---|---|
| `DesignSource` | `KB 417356 defaults` | `Customer LLD v1.0` (shown in log and report) |
| `VmMonitoring` | `vmAndAppMonitoring` | `vmMonitoringDisabled` |
| `RolePriority` | VCF 9.1 startup order | vCenter and NSX `high` |
| `AntiAffinity` | NSX Manager nodes only | extra rules, e.g. VCF Operations nodes and collectors |
| `IsolationResponse` | `powerOff` | `shutdown` (needs VMware Tools) or `none` (leave powered on) |
| `PdlResponse` | `restartAggressive` | `warning` or `disabled` |
| `ApdResponse` | `restartConservative` | `restartAggressive`, `warning` or `disabled` |
| `ApdTimeoutSeconds` | not set (vSphere default 180) | `120` |
| `ApdReaction` | `none` | `reset` (reset VMs when the APD clears) |
| `AdmissionControlMode` | `Percentage`, 50% CPU / 50% memory | `HostFailures`, `FailoverHosts` or `Disabled` |
| `AdmissionControlCpuPercent` / `AdmissionControlMemoryPercent` | `50` / `50` | `40` / `40` for sites with unequal capacity |
| `AdmissionControlHostFailures` | `1` (only with `HostFailures`) | `2` |
| `AdmissionControlFailoverHosts` | none (only with `FailoverHosts`) | one dedicated failover host per site |
| `PerformanceDegradationPercent` | `100` | `25` (stricter: VMs may only slow down 25% after a failure) |
| `DrsAutomation` | `fullyAutomated` | `partiallyAutomated` (during a migration period) |
| `DrsMigrationThreshold` | `3` | `2` or `4` |
| `VmSitePreference` | all VMs prefer the primary site | `@{ 'AZ2' = @('*-ops1b') }`: these VMs prefer AZ2 (should-rule) |
| `VmSiteMustRun` | none | `@{ 'AZ1' = @('*-license*') }`: pinned to AZ1 (must-rule, see warning) |
| `HeartbeatPolicy` | not touched | `allFeasibleDsWithUserPreference`, `userSelectedDs`, `allFeasibleDs` |
| `HeartbeatDatastores` | not touched | one preferred datastore per site |
| `HeartbeatDatastoresPerHost` | not touched (vSphere default 2) | `4` |

Notes on the overrides:

- **Admission control.** `Percentage` is the KB setting. `HostFailures` lets vSphere compute the percentage from
  the number of hosts to tolerate. `FailoverHosts` uses dedicated failover hosts; put at least one in each site,
  otherwise a site failure leaves no failover capacity (the script warns). `Disabled` is allowed but logged as a warning.
- **Must-rules (`VmSiteMustRun`).** A must-rule is also enforced by vSphere HA: if the site fails, the VM is
  **not** restarted on the other site. Use it only for VMs that cannot run on the other site anyway.
  The script logs a warning for every must-rule.
- **Site per VM.** Matching VMs leave the default management groups and get their own VM group and rule per
  site and kind (`<cluster>-pref-az2-vms`, `<cluster>-pin-az1-vms`). A VM that matches more than one entry stays
  in the first one (must before should).
- **Heartbeat datastores.** In a vMSC it is wise to name at least one datastore per site. Without any of the
  heartbeat keys the script leaves the cluster setting as it is.
- Rollback restores the previous HA/DRS values, admission control policy, heartbeat settings and APD settings
  from the backup, and removes the site groups and rules the script created.

Anti-affinity: an existing enabled VM-VM anti-affinity rule that already separates the same VMs (such as
the one VCF creates for NSX) is kept; otherwise the script creates `<cluster>-aa-<name>`. Rollback removes
the anti-affinity rules the script created.

## Security

- The repository is scanned with [Aikido Security](https://www.aikido.dev) (dependencies, SAST,
  secrets including the git history, licenses, IaC, malware): no findings.
- Every push and pull request runs [PSScriptAnalyzer](https://github.com/PowerShell/PSScriptAnalyzer)
  (see `.github/workflows/psscriptanalyzer.yml`).
- No credentials are stored: the scripts ask for them with `Get-Credential` and keep them in memory only.
- `Plan` is the default mode and changes nothing; `Apply` writes a JSON backup before any change.

## Disclaimer

Community script, provided as-is, not supported by Broadcom. Run `Plan` and `Report`
first, keep the backup JSON, and test in a lab.

## Author

Eric van der Meer. Issues and pull requests are welcome.
