#Requires -Modules VMware.VimAutomation.Core

Add-Type -AssemblyName System.Web

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "VMware vSphere Networking Configuration Pulling & Mapping Script" -ForegroundColor Cyan
Write-Host "Scripted and tested by Hesham Awad https://github.com/Heschamm/ Hesham.awad@kyndryl.com" -ForegroundColor Cyan
Write-Host "In case of any bug or improvement ideas, please reach out." -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host ""

Set-PowerCLIConfiguration -InvalidCertificateAction Ignore -Scope Session -Confirm:$false | Out-Null

$vCenterServer = (Read-Host "Enter vCenter Server FQDN or IP").Trim()
if ([string]::IsNullOrWhiteSpace($vCenterServer)) {
    Write-Error "vCenter Server address cannot be empty."
    exit 1
}

$Creds = Get-Credential -UserName "administrator@vsphere.local" -Message "Enter credentials for $vCenterServer"

$viConnection = $null
try {
    Write-Host "Connecting to $vCenterServer..." -ForegroundColor Cyan
    $viConnection = Connect-VIServer -Server $vCenterServer -Credential $Creds -ErrorAction Stop

    Write-Host "`nRetrieving clusters and ESXi hosts..." -ForegroundColor Cyan
    $AllClusters = Get-Cluster | Sort-Object Name
    $AllHostsRaw = Get-VMHost | Sort-Object Name

    $ClusterMap = @{}
    foreach ($cl in $AllClusters) {
        $ClusterMap[$cl.Id] = $cl.Name
    }

    $IndexedHosts = [System.Collections.Generic.List[PSObject]]::new()
    $idx = 1

    $GroupedHosts = $AllHostsRaw | Group-Object -Property {
        if ($_.ParentId -and $ClusterMap.ContainsKey($_.ParentId)) {
            $ClusterMap[$_.ParentId]
        }
        else {
            "[Standalone / Non-Clustered]"
        }
    } | Sort-Object Name

    Write-Host "`n==================== ESXi HOSTS BY CLUSTER ====================" -ForegroundColor Yellow
    foreach ($grp in $GroupedHosts) {
        Write-Host "`nCluster: $($grp.Name)" -ForegroundColor Green
        foreach ($h in ($grp.Group | Sort-Object Name)) {
            $IndexedHosts.Add([PSCustomObject]@{
                Index       = $idx
                ClusterName = $grp.Name
                VMHost      = $h
            })
            Write-Host ("  [{0,2}] {1,-38} ({2}, v{3})" -f $idx, $h.Name, $h.ConnectionState, $h.Version)
            $idx++
        }
    }
    Write-Host "===============================================================" -ForegroundColor Yellow

    if ($IndexedHosts.Count -eq 0) {
        Write-Warning "No ESXi hosts found in $vCenterServer."
        exit 0
    }

    $SelectedHosts = $null
    while (-not $SelectedHosts) {
        $SelectionInput = Read-Host "`nSelect host number(s) (e.g. 1 or 1,2,4 or 1-3, or A for all)"
        if ($SelectionInput.Trim().ToUpper() -eq "A") {
            $SelectedHosts = @($IndexedHosts | ForEach-Object { $_.VMHost })
            break
        }

        $ChosenIndices = [System.Collections.Generic.HashSet[int]]::new()
        $ValidInput = $true

        foreach ($token in ($SelectionInput -split ",")) {
            $t = $token.Trim()
            if ($t -match '^(\d+)\s*-\s*(\d+)$') {
                $start = [int]$matches[1]
                $end   = [int]$matches[2]
                if ($start -le $end -and $start -ge 1 -and $end -le $IndexedHosts.Count) {
                    for ($n = $start; $n -le $end; $n++) { [void]$ChosenIndices.Add($n) }
                }
                else { $ValidInput = $false; break }
            }
            elseif ($t -match '^\d+$') {
                $num = [int]$t
                if ($num -ge 1 -and $num -le $IndexedHosts.Count) {
                    [void]$ChosenIndices.Add($num)
                }
                else { $ValidInput = $false; break }
            }
            else {
                $ValidInput = $false; break
            }
        }

        if ($ValidInput -and $ChosenIndices.Count -gt 0) {
            $SelectedHosts = @($IndexedHosts | Where-Object { $ChosenIndices.Contains($_.Index) } | ForEach-Object { $_.VMHost })
        }
        else {
            Write-Warning "Invalid selection. Enter valid numbers between 1 and $($IndexedHosts.Count), ranges (e.g. 1-3), comma-separated values, or 'A'."
        }
    }

    $Timestamp = Get-Date -Format "yyyyMMdd-HHmmss"
    $OutputDir = Join-Path -Path (Get-Location) -ChildPath "vsphere-network-topology-$Timestamp"
    New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null

    Write-Host "`nCollecting vSS, vDS, VMkernel, VM, and Physical NIC mappings for selected host(s)..." -ForegroundColor Cyan

    $AllVds   = Get-VDSwitch
    $AllVdPgs = Get-VDPortgroup

    $DvPgNameByKey = @{}
    foreach ($dvpg in $AllVdPgs) {
        $DvPgNameByKey[$dvpg.Key] = $dvpg.Name
    }

    $VdsByUuid = @{}
    foreach ($vds in $AllVds) {
        $VdsByUuid[$vds.ExtensionData.Uuid] = $vds
    }

    $ReferencedVdsUuids = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($esx in $SelectedHosts) {
        foreach ($proxy in $esx.ExtensionData.Config.Network.ProxySwitch) {
            [void]$ReferencedVdsUuids.Add($proxy.DvsUuid)
        }
    }

    foreach ($vds in $AllVds) {
        if ($ReferencedVdsUuids.Contains($vds.ExtensionData.Uuid)) {
            $SafeName = $vds.Name -replace '[^\w\-]', '_'
            $ZipPath  = Join-Path -Path $OutputDir -ChildPath "vds_${SafeName}.zip"
            Export-VDSwitch -VDSwitch $vds -Destination $ZipPath -Force | Out-Null
        }
    }

    $HtmlHostsBlock  = [System.Text.StringBuilder]::new()
    $CsvRecords      = [System.Collections.Generic.List[PSObject]]::new()
    $PnicRows        = [System.Collections.Generic.List[PSObject]]::new()
    $VssRows         = [System.Collections.Generic.List[PSObject]]::new()
    $VdsRows         = [System.Collections.Generic.List[PSObject]]::new()
    $UplinkRows      = [System.Collections.Generic.List[PSObject]]::new()
    $VmkRows         = [System.Collections.Generic.List[PSObject]]::new()
    $VnicRows        = [System.Collections.Generic.List[PSObject]]::new()

    foreach ($esx in $SelectedHosts) {
        $esxView   = $esx.ExtensionData
        $netSystem = $esxView.Config.Network
        $vnicMgr   = Get-View $esxView.ConfigManager.VirtualNicManager

        $clusterLabel = if ($esx.ParentId -and $ClusterMap.ContainsKey($esx.ParentId)) {
            $ClusterMap[$esx.ParentId]
        }
        else {
            "Standalone"
        }

        $pNicAttachmentMap = @{}
        foreach ($vss in $netSystem.Vswitch) {
            foreach ($pnicKey in $vss.Pnic) {
                $dev = ($pnicKey -split '-')[-1]
                $pNicAttachmentMap[$dev] = "vSS: $($vss.Name)"
            }
        }
        foreach ($proxy in $netSystem.ProxySwitch) {
            $vdsObj = $VdsByUuid[$proxy.DvsUuid]
            $vdsLabel = if ($vdsObj) { $vdsObj.Name } else { $proxy.Name }
            if ($proxy.Spec.Backing.PnicSpec) {
                foreach ($ps in $proxy.Spec.Backing.PnicSpec) {
                    $pNicAttachmentMap[$ps.PnicDevice] = "vDS: $vdsLabel (Uplink: $($ps.PnicUplinkPortKey))"
                }
            }
        }

        $pNicMap = @{}
        foreach ($pnic in $netSystem.Pnic) {
            $speed = if ($pnic.LinkSpeed) { "$($pnic.LinkSpeed.SpeedMb) Mbps" } else { "Down" }
            $driver = if ($pnic.Driver) { $pnic.Driver } else { "" }
            $pNicMap[$pnic.Device] = $speed
            $PnicRows.Add([PSCustomObject]@{
                Cluster         = $clusterLabel
                Host            = $esx.Name
                vmnic           = $pnic.Device
                Speed           = $speed
                MAC             = $pnic.Mac
                Driver          = $driver
                ConnectedSwitch = if ($pNicAttachmentMap.ContainsKey($pnic.Device)) { $pNicAttachmentMap[$pnic.Device] } else { "Unassigned" }
            })
        }

        $dvPgByKey = @{}
        foreach ($dvpg in $AllVdPgs) {
            $dvPgByKey[$dvpg.Key] = $dvpg
        }

        $VmNicLookup = @{}
        $HostVMs = Get-VM -Location $esx
        foreach ($vm in $HostVMs) {
            $devices = $vm.ExtensionData.Config.Hardware.Device
            if (-not $devices) { continue }
            foreach ($dev in $devices) {
                if ($dev -is [VMware.Vim.VirtualEthernetCard]) {
                    $netName = $null
                    $swType  = "Unknown"
                    $swName  = "Unknown"
                    $vlanInfo = ""

                    if ($dev.Backing -is [VMware.Vim.VirtualEthernetCardNetworkBackingInfo]) {
                        $netName = $dev.Backing.DeviceName
                        $swType  = "vSS"
                        $matchedPg = $netSystem.Portgroup | Where-Object { $_.Spec.Name -eq $netName } | Select-Object -First 1
                        if ($matchedPg) {
                            $vlanInfo = $matchedPg.Spec.VlanId
                            $matchedVss = $netSystem.Vswitch | Where-Object { $_.Key -eq $matchedPg.Vswitch } | Select-Object -First 1
                            if ($matchedVss) { $swName = $matchedVss.Name }
                        }
                    }
                    elseif ($dev.Backing -is [VMware.Vim.VirtualEthernetCardDistributedVirtualPortBackingInfo]) {
                        $pgKey = $dev.Backing.Port.PortgroupKey
                        if ($pgKey -and $dvPgByKey.ContainsKey($pgKey)) {
                            $dvpgObj = $dvPgByKey[$pgKey]
                            $netName = $dvpgObj.Name
                            $swType  = "vDS"
                            $swName  = $dvpgObj.VDSwitch.Name
                            $vlanInfo = if ($dvpgObj.VlanConfiguration.VlanId) { $dvpgObj.VlanConfiguration.VlanId } else { "Trunk/Range" }
                        }
                    }

                    if ($netName) {
                        if (-not $VmNicLookup.ContainsKey($netName)) {
                            $VmNicLookup[$netName] = [System.Collections.Generic.List[string]]::new()
                        }
                        $VmNicLookup[$netName].Add("$($vm.Name) ($($dev.DeviceInfo.Label))")

                        $VnicRows.Add([PSCustomObject]@{
                            Cluster      = $clusterLabel
                            Host         = $esx.Name
                            VM           = $vm.Name
                            vNIC         = $dev.DeviceInfo.Label
                            AdapterType  = $dev.GetType().Name
                            MAC          = $dev.MacAddress
                            PortGroup    = $netName
                            VLAN         = $vlanInfo
                            SwitchType   = $swType
                            SwitchName   = $swName
                        })
                    }
                }
            }
        }

        $vmkByPgName = @{}
        $vmkByDvPort = @{}
        foreach ($vnic in $netSystem.Vnic) {
            $services = @()
            foreach ($netCfg in $vnicMgr.Info.NetConfig) {
                if ($netCfg.SelectedVnic -contains $vnic.Key) {
                    $services += $netCfg.NicType
                }
            }
            $svcText = if ($services.Count -gt 0) { $services -join ", " } else { "None" }
            $vmkObj = [PSCustomObject]@{
                Device   = $vnic.Device
                IP       = $vnic.Spec.Ip.IpAddress
                Mask     = $vnic.Spec.Ip.SubnetMask
                MTU      = $vnic.Spec.Mtu
                Services = $svcText
            }

            $connPg = ""
            $connSwType = ""
            $connSwName = ""
            $connVlan = ""

            if ($vnic.Portgroup) {
                if (-not $vmkByPgName.ContainsKey($vnic.Portgroup)) { $vmkByPgName[$vnic.Portgroup] = @() }
                $vmkByPgName[$vnic.Portgroup] += $vmkObj
                $connPg = $vnic.Portgroup
                $connSwType = "vSS"
                $matchedPg = $netSystem.Portgroup | Where-Object { $_.Spec.Name -eq $vnic.Portgroup } | Select-Object -First 1
                if ($matchedPg) {
                    $connVlan = $matchedPg.Spec.VlanId
                    $matchedVss = $netSystem.Vswitch | Where-Object { $_.Key -eq $matchedPg.Vswitch } | Select-Object -First 1
                    if ($matchedVss) { $connSwName = $matchedVss.Name }
                }
            }
            elseif ($vnic.Spec.DistributedVirtualPort) {
                $pgKey = $vnic.Spec.DistributedVirtualPort.PortgroupKey
                if (-not $vmkByDvPort.ContainsKey($pgKey)) { $vmkByDvPort[$pgKey] = @() }
                $vmkByDvPort[$pgKey] += $vmkObj
                if ($dvPgByKey.ContainsKey($pgKey)) {
                    $dvpgObj = $dvPgByKey[$pgKey]
                    $connPg = $dvpgObj.Name
                    $connSwType = "vDS"
                    $connSwName = $dvpgObj.VDSwitch.Name
                    $connVlan = if ($dvpgObj.VlanConfiguration.VlanId) { $dvpgObj.VlanConfiguration.VlanId } else { "Trunk/Range" }
                }
            }

            $VmkRows.Add([PSCustomObject]@{
                Cluster    = $clusterLabel
                Host       = $esx.Name
                vmk        = $vnic.Device
                IP         = $vnic.Spec.Ip.IpAddress
                SubnetMask = $vnic.Spec.Ip.SubnetMask
                MTU        = $vnic.Spec.Mtu
                Services   = $svcText
                PortGroup  = $connPg
                VLAN       = $connVlan
                SwitchType = $connSwType
                SwitchName = $connSwName
            })
        }

        foreach ($vss in $netSystem.Vswitch) {
            $uplinksList = @($vss.Pnic | ForEach-Object { ($_ -split '-')[-1] })
            $pgsOnVss = @($netSystem.Portgroup | Where-Object { $_.Vswitch -eq $vss.Key })
            $VssRows.Add([PSCustomObject]@{
                Cluster     = $clusterLabel
                Host        = $esx.Name
                vSS         = $vss.Name
                MTU         = $vss.Mtu
                Ports       = $vss.NumPorts
                Uplinks     = ($uplinksList -join ", ")
                PortGroups  = (($pgsOnVss | ForEach-Object { "$($_.Spec.Name) (VLAN $($_.Spec.VlanId))" }) -join "; ")
            })
            foreach ($ul in $uplinksList) {
                $UplinkRows.Add([PSCustomObject]@{
                    Cluster    = $clusterLabel
                    Host       = $esx.Name
                    Uplink     = $ul
                    LinkSpeed  = if ($pNicMap.ContainsKey($ul)) { $pNicMap[$ul] } else { "Unknown" }
                    SwitchType = "vSS"
                    SwitchName = $vss.Name
                    PortGroups = (($pgsOnVss | ForEach-Object { $_.Spec.Name }) -join ", ")
                })
            }
        }

        foreach ($proxy in $netSystem.ProxySwitch) {
            $vdsObj = $VdsByUuid[$proxy.DvsUuid]
            $vdsName = if ($vdsObj) { $vdsObj.Name } else { $proxy.Name }
            $vdsVer  = if ($vdsObj) { $vdsObj.Version } else { "" }
            $vdsMtu  = if ($vdsObj) { $vdsObj.Mtu } else { "" }
            $dvPgsForVds = if ($vdsObj) { @($AllVdPgs | Where-Object { $_.VDSwitch.Id -eq $vdsObj.Id -and -not $_.IsUplink }) } else { @() }
            $proxyUplinks = if ($proxy.Spec.Backing.PnicSpec) { @($proxy.Spec.Backing.PnicSpec.PnicDevice) } else { @() }

            $VdsRows.Add([PSCustomObject]@{
                Cluster     = $clusterLabel
                Host        = $esx.Name
                vDS         = $vdsName
                Version     = $vdsVer
                MTU         = $vdsMtu
                HostUplinks = ($proxyUplinks -join ", ")
                PortGroups  = (($dvPgsForVds | ForEach-Object { $_.Name }) -join "; ")
            })

            foreach ($ul in $proxyUplinks) {
                $UplinkRows.Add([PSCustomObject]@{
                    Cluster    = $clusterLabel
                    Host       = $esx.Name
                    Uplink     = $ul
                    LinkSpeed  = if ($pNicMap.ContainsKey($ul)) { $pNicMap[$ul] } else { "Unknown" }
                    SwitchType = "vDS"
                    SwitchName = $vdsName
                    PortGroups = (($dvPgsForVds | ForEach-Object { $_.Name }) -join ", ")
                })
            }
        }

        $safeHostName    = [System.Net.WebUtility]::HtmlEncode($esx.Name)
        $safeClusterName = [System.Net.WebUtility]::HtmlEncode($clusterLabel)
        $safeConnState   = [System.Net.WebUtility]::HtmlEncode("$($esx.ConnectionState) | v$($esx.Version)")

        [void]$HtmlHostsBlock.AppendLine("<div class='host-section'><h2>ESXi Host: $safeHostName <span class='badge'>Cluster: $safeClusterName</span><span class='badge'>$safeConnState</span></h2>")

        foreach ($vss in $netSystem.Vswitch) {
            $uplinksHtml = if ($vss.Pnic) {
                ($vss.Pnic | ForEach-Object {
                    $dev = ($_ -split '-')[-1]
                    $safeDev   = [System.Net.WebUtility]::HtmlEncode($dev)
                    $safeSpeed = [System.Net.WebUtility]::HtmlEncode($pNicMap[$dev])
                    "<div class='nic-box'><strong>$safeDev</strong><span>$safeSpeed</span></div>"
                }) -join ""
            }
            else { "<div class='nic-box empty'>No Uplinks</div>" }

            $pgsOnVss = $netSystem.Portgroup | Where-Object { $_.Vswitch -eq $vss.Key }
            $pgRowsHtml = [System.Text.StringBuilder]::new()

            foreach ($pg in $pgsOnVss) {
                $pgName = $pg.Spec.Name
                $vlan   = $pg.Spec.VlanId
                $vmks   = $vmkByPgName[$pgName]
                $vms    = $VmNicLookup[$pgName]

                $leftCol = @()
                if ($vmks) {
                    foreach ($v in $vmks) {
                        $txt = [System.Net.WebUtility]::HtmlEncode("$($v.Device): $($v.IP) [$($v.Services)]")
                        $leftCol += "<span class='tag vmk'>$txt</span>"
                    }
                }
                if ($vms) {
                    $txt = [System.Net.WebUtility]::HtmlEncode("VMs ($($vms.Count)): $($vms -join ', ')")
                    $leftCol += "<span class='tag vm'>$txt</span>"
                }
                if ($leftCol.Count -eq 0) { $leftCol += "<span class='tag muted'>No active endpoints</span>" }

                $safePgName = [System.Net.WebUtility]::HtmlEncode($pgName)
                $safeVlan   = [System.Net.WebUtility]::HtmlEncode("VLAN $vlan")

                [void]$pgRowsHtml.AppendLine(@"
                <div class='pg-row'>
                    <div class='endpoints'>$($leftCol -join '<br/>')</div>
                    <div class='connector'>&#8596;</div>
                    <div class='pg-box'><strong>$safePgName</strong><span>$safeVlan</span></div>
                </div>
"@)
                $CsvRecords.Add([PSCustomObject]@{
                    Cluster     = $clusterLabel
                    Host        = $esx.Name
                    SwitchType  = "vSS"
                    SwitchName  = $vss.Name
                    MTU         = $vss.Mtu
                    PortGroup   = $pgName
                    VLAN        = $vlan
                    VMKernels   = if ($vmks) { ($vmks | ForEach-Object { "$($_.Device)($($_.IP))" }) -join ";" } else { "" }
                    VMs         = if ($vms) { $vms -join ";" } else { "" }
                    Uplinks     = ($vss.Pnic | ForEach-Object { ($_ -split '-')[-1] }) -join ";"
                })
            }

            $safeVssName = [System.Net.WebUtility]::HtmlEncode($vss.Name)
            [void]$HtmlHostsBlock.AppendLine(@"
            <div class='switch-card vss'>
                <div class='switch-header'><span>vSphere Standard Switch: <strong>$safeVssName</strong></span><span>MTU: $($vss.Mtu) | Ports: $($vss.NumPorts)</span></div>
                <div class='topology-grid'>
                    <div class='col-pgs'>$($pgRowsHtml.ToString())</div>
                    <div class='col-core vss-core'>vSS<br/><small>$safeVssName</small></div>
                    <div class='col-uplinks'>$uplinksHtml</div>
                </div>
            </div>
"@)
        }

        foreach ($proxy in $netSystem.ProxySwitch) {
            $vdsObj = $VdsByUuid[$proxy.DvsUuid]
            if (-not $vdsObj) { continue }

            $uplinksHtml = if ($proxy.Spec.Backing.PnicSpec) {
                ($proxy.Spec.Backing.PnicSpec | ForEach-Object {
                    $dev = $_.PnicDevice
                    $safeDev   = [System.Net.WebUtility]::HtmlEncode($dev)
                    $safeSpeed = [System.Net.WebUtility]::HtmlEncode($pNicMap[$dev])
                    "<div class='nic-box'><strong>$safeDev</strong><span>$safeSpeed</span></div>"
                }) -join ""
            }
            else { "<div class='nic-box empty'>No Uplinks</div>" }

            $dvPgs = $AllVdPgs | Where-Object { $_.VDSwitch.Id -eq $vdsObj.Id -and -not $_.IsUplink }
            $pgRowsHtml = [System.Text.StringBuilder]::new()

            foreach ($dvpg in $dvPgs) {
                $pgKey  = $dvpg.Key
                $pgName = $dvpg.Name
                $vlan   = if ($dvpg.VlanConfiguration.VlanId) { $dvpg.VlanConfiguration.VlanId } else { "Trunk/Range" }
                $vmks   = $vmkByDvPort[$pgKey]
                $vms    = $VmNicLookup[$pgName]

                $leftCol = @()
                if ($vmks) {
                    foreach ($v in $vmks) {
                        $txt = [System.Net.WebUtility]::HtmlEncode("$($v.Device): $($v.IP) [$($v.Services)]")
                        $leftCol += "<span class='tag vmk'>$txt</span>"
                    }
                }
                if ($vms) {
                    $txt = [System.Net.WebUtility]::HtmlEncode("VMs ($($vms.Count)): $($vms -join ', ')")
                    $leftCol += "<span class='tag vm'>$txt</span>"
                }
                if ($leftCol.Count -eq 0) { $leftCol += "<span class='tag muted'>No local VMs/VMKs</span>" }

                $safePgName = [System.Net.WebUtility]::HtmlEncode($pgName)
                $safeVlan   = [System.Net.WebUtility]::HtmlEncode("VLAN $vlan")

                [void]$pgRowsHtml.AppendLine(@"
                <div class='pg-row'>
                    <div class='endpoints'>$($leftCol -join '<br/>')</div>
                    <div class='connector'>&#8596;</div>
                    <div class='pg-box vds-pg'><strong>$safePgName</strong><span>$safeVlan</span></div>
                </div>
"@)
                $CsvRecords.Add([PSCustomObject]@{
                    Cluster     = $clusterLabel
                    Host        = $esx.Name
                    SwitchType  = "vDS"
                    SwitchName  = $vdsObj.Name
                    MTU         = $vdsObj.Mtu
                    PortGroup   = $pgName
                    VLAN        = $vlan
                    VMKernels   = if ($vmks) { ($vmks | ForEach-Object { "$($_.Device)($($_.IP))" }) -join ";" } else { "" }
                    VMs         = if ($vms) { $vms -join ";" } else { "" }
                    Uplinks     = ($proxy.Spec.Backing.PnicSpec.PnicDevice) -join ";"
                })
            }

            $safeVdsName = [System.Net.WebUtility]::HtmlEncode($vdsObj.Name)
            $safeVdsVer  = [System.Net.WebUtility]::HtmlEncode($vdsObj.Version)
            [void]$HtmlHostsBlock.AppendLine(@"
            <div class='switch-card vds'>
                <div class='switch-header'><span>vSphere Distributed Switch: <strong>$safeVdsName</strong></span><span>Version: $safeVdsVer | MTU: $($vdsObj.Mtu)</span></div>
                <div class='topology-grid'>
                    <div class='col-pgs'>$($pgRowsHtml.ToString())</div>
                    <div class='col-core vds-core'>vDS<br/><small>$safeVdsName</small></div>
                    <div class='col-uplinks'>$uplinksHtml</div>
                </div>
            </div>
"@)
        }

        [void]$HtmlHostsBlock.AppendLine("</div>")
    }

    function ConvertTo-HtmlTableSection {
        param (
            [string]$Title,
            [array]$Rows,
            [string[]]$Columns
        )
        $sb = [System.Text.StringBuilder]::new()
        [void]$sb.AppendLine("<div class='table-section'><h2>$([System.Net.WebUtility]::HtmlEncode($Title)) <span class='badge'>$($Rows.Count)</span></h2>")
        if (-not $Rows -or $Rows.Count -eq 0) {
            [void]$sb.AppendLine("<p class='empty-msg'>No entries found.</p></div>")
            return $sb.ToString()
        }
        [void]$sb.AppendLine("<table><thead><tr>")
        foreach ($col in $Columns) {
            [void]$sb.AppendLine("<th>$([System.Net.WebUtility]::HtmlEncode($col))</th>")
        }
        [void]$sb.AppendLine("</tr></thead><tbody>")
        foreach ($r in $Rows) {
            [void]$sb.AppendLine("<tr>")
            foreach ($col in $Columns) {
                $val = [string]$r.$col
                [void]$sb.AppendLine("<td>$([System.Net.WebUtility]::HtmlEncode($val))</td>")
            }
            [void]$sb.AppendLine("</tr>")
        }
        [void]$sb.AppendLine("</tbody></table></div>")
        return $sb.ToString()
    }

    $TablesBlock = [System.Text.StringBuilder]::new()
    [void]$TablesBlock.AppendLine(
        (ConvertTo-HtmlTableSection -Title "Physical NICs (vmnic) & Switch Connections" -Rows @($PnicRows) -Columns @("Cluster", "Host", "vmnic", "Speed", "MAC", "Driver", "ConnectedSwitch"))
    )
    [void]$TablesBlock.AppendLine(
        (ConvertTo-HtmlTableSection -Title "vSphere Standard Switches (vSS) & Port Group Connections" -Rows @($VssRows) -Columns @("Cluster", "Host", "vSS", "MTU", "Ports", "Uplinks", "PortGroups"))
    )
    [void]$TablesBlock.AppendLine(
        (ConvertTo-HtmlTableSection -Title "vSphere Distributed Switches (vDS) & Port Group Connections" -Rows @($VdsRows) -Columns @("Cluster", "Host", "vDS", "Version", "MTU", "HostUplinks", "PortGroups"))
    )
    [void]$TablesBlock.AppendLine(
        (ConvertTo-HtmlTableSection -Title "Uplinks to Switches & Port Groups" -Rows @($UplinkRows) -Columns @("Cluster", "Host", "Uplink", "LinkSpeed", "SwitchType", "SwitchName", "PortGroups"))
    )
    [void]$TablesBlock.AppendLine(
        (ConvertTo-HtmlTableSection -Title "VMkernel Adapters (vmk) & Network Connections" -Rows @($VmkRows) -Columns @("Cluster", "Host", "vmk", "IP", "SubnetMask", "MTU", "Services", "PortGroup", "VLAN", "SwitchType", "SwitchName"))
    )
    [void]$TablesBlock.AppendLine(
        (ConvertTo-HtmlTableSection -Title "Virtual Machine NICs (vNIC) & Port Group / Switch Connections" -Rows @($VnicRows) -Columns @("Cluster", "Host", "VM", "vNIC", "AdapterType", "MAC", "PortGroup", "VLAN", "SwitchType", "SwitchName"))
    )

    $CsvPath  = Join-Path -Path $OutputDir -ChildPath "network_topology_inventory.csv"
    $JsonPath = Join-Path -Path $OutputDir -ChildPath "network_topology_inventory.json"
    $CsvRecords | Export-Csv -Path $CsvPath -NoTypeInformation
    $CsvRecords | ConvertTo-Json -Depth 4 | Out-File -FilePath $JsonPath -Encoding UTF8

    $safeVcTitle  = [System.Net.WebUtility]::HtmlEncode($vCenterServer)
    $generatedStr = Get-Date -Format "yyyy-MM-dd HH:mm:ss"

    $HtmlPage = @"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<title>vSphere Virtual Networking Topology - $safeVcTitle</title>
<style>
    body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; background: #f4f6f9; color: #1f2937; margin: 0; padding: 24px; }
    .top-bar { background: #ffffff; border: 1px solid #d1d5db; border-radius: 6px; padding: 16px 24px; margin-bottom: 24px; display: flex; justify-content: space-between; align-items: center; }
    .top-bar h1 { margin: 0; font-size: 20px; color: #111827; }
    .host-section, .table-section { background: #ffffff; border: 1px solid #d1d5db; border-radius: 6px; padding: 20px; margin-bottom: 24px; box-shadow: 0 1px 2px rgba(0,0,0,0.04); }
    .host-section h2, .table-section h2 { margin-top: 0; font-size: 16px; border-bottom: 2px solid #e5e7eb; padding-bottom: 10px; }
    .badge { font-size: 12px; font-weight: normal; background: #e5e7eb; padding: 2px 8px; border-radius: 12px; margin-left: 8px; }
    .switch-card { border: 1px solid #cbd5e1; border-radius: 6px; margin-bottom: 16px; overflow: hidden; }
    .switch-header { background: #f8fafc; padding: 10px 16px; border-bottom: 1px solid #cbd5e1; display: flex; justify-content: space-between; font-size: 13px; }
    .topology-grid { display: grid; grid-template-columns: 1fr 140px 180px; gap: 16px; padding: 16px; align-items: center; background: #ffffff; }
    .pg-row { display: flex; align-items: center; justify-content: flex-end; margin-bottom: 8px; }
    .endpoints { text-align: right; font-size: 12px; margin-right: 10px; }
    .connector { color: #64748b; font-weight: bold; margin: 0 8px; }
    .pg-box { border: 1px solid #94a3b8; border-left: 4px solid #3b82f6; background: #f8fafc; padding: 6px 12px; border-radius: 4px; min-width: 190px; font-size: 12px; }
    .pg-box.vds-pg { border-left-color: #0ea5e9; }
    .pg-box span, .nic-box span { display: block; font-size: 11px; color: #64748b; }
    .col-core { height: 100%; min-height: 90px; display: flex; flex-direction: column; justify-content: center; align-items: center; text-align: center; border-radius: 6px; font-weight: bold; font-size: 14px; border: 2px solid #475569; background: #f1f5f9; }
    .vds-core { border-color: #0284c7; background: #e0f2fe; color: #0369a1; }
    .nic-box { border: 1px solid #16a34a; border-left: 4px solid #16a34a; background: #f0fdf4; padding: 8px 12px; border-radius: 4px; margin-bottom: 8px; font-size: 12px; }
    .nic-box.empty { border-color: #9ca3af; background: #f3f4f6; }
    .tag { display: inline-block; padding: 2px 6px; border-radius: 4px; margin-bottom: 2px; }
    .tag.vmk { background: #fef3c7; color: #92400e; border: 1px solid #f59e0b; }
    .tag.vm { background: #eff6ff; color: #1e40af; border: 1px solid #93c5fd; }
    .tag.muted { color: #9ca3af; font-style: italic; }
    table { width: 100%; border-collapse: collapse; font-size: 12px; }
    th, td { border: 1px solid #d1d5db; padding: 8px 10px; text-align: left; vertical-align: top; }
    th { background: #f8fafc; color: #111827; font-weight: 600; }
    tr:nth-child(even) td { background: #f9fafb; }
    .empty-msg { color: #6b7280; font-style: italic; margin: 8px 0 0 0; }
</style>
</head>
<body>
    <div class="top-bar">
        <h1>vSphere Virtual Switch Topology &mdash; $safeVcTitle</h1>
        <span>Generated: $generatedStr | Selected Hosts: $($SelectedHosts.Count)</span>
    </div>
    $($HtmlHostsBlock.ToString())
    $($TablesBlock.ToString())
</body>
</html>
"@

    $HtmlPath = Join-Path -Path $OutputDir -ChildPath "vSphere_Network_Topology.html"
    $HtmlPage | Out-File -FilePath $HtmlPath -Encoding UTF8

    Write-Host "Export complete! Files saved to: $OutputDir" -ForegroundColor Green
    if (Test-Path $HtmlPath) {
        Invoke-Item $HtmlPath
    }
}
catch {
    Write-Error "An error occurred during execution: $_"
}
finally {
    if ($null -ne $viConnection) {
        Disconnect-VIServer -Server $viConnection -Confirm:$false -ErrorAction SilentlyContinue
    }
}