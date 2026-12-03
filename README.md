# VMware vSphere Network Topology Mapper

A PowerCLI-based automation script designed to discover, map, and document VMware vSphere virtual networking configurations across ESXi hosts and clusters.

The script collects networking information from vCenter Server and generates a visual HTML topology report, alongside structured CSV and JSON inventories for further analysis and documentation.

## Overview

Understanding the relationship between physical network adapters, virtual switches, port groups, VLANs, VMkernel interfaces, and virtual machine network connections can be challenging, especially in environments with multiple clusters and ESXi hosts.

**vSphere Network Topology Mapper** simplifies this process by automatically collecting and correlating networking information from your vSphere environment and presenting it in an organized, easy-to-understand format.

## Features

### 1. vSphere Environment Discovery
- Connects to VMware vCenter Server using PowerCLI.
- Discovers all clusters and ESXi hosts.
- Groups hosts by cluster, including standalone hosts.
- Allows interactive selection of individual hosts, multiple hosts, host ranges, or all hosts.

### 2. Physical Network Adapter Mapping
- Lists physical NICs (vmnic) per ESXi host.
- Collects link speed, MAC address, and driver information.
- Maps physical NICs to their connected vSphere Standard Switches (vSS) and Distributed Switches (vDS).
- Identifies unassigned physical network adapters.

### 3. Virtual Switch Mapping
- Discovers and maps:
  - vSphere Standard Switches (vSS).
  - vSphere Distributed Switches (vDS).
- Collects switch versions, MTU, uplinks, and port group information.
- Exports configurations of distributed switches referenced by the selected hosts.

### 4. VMkernel Network Mapping
- Discovers VMkernel adapters (vmk).
- Collects IP addresses, subnet masks, MTU, and enabled network services.
- Maps VMkernel adapters to their corresponding port groups, VLANs, and virtual switches.

### 5. Virtual Machine Network Mapping
- Discovers virtual machine network adapters (vNIC).
- Maps VMs to their connected port groups.
- Identifies the associated VLAN, switch type, and switch name.
- Collects virtual NIC adapter types and MAC addresses.

### 6. Automated Reporting and Export
Generates the following outputs:

| Output | Description |
|---|---|
| HTML | Visual network topology report with switch, port group, endpoint, and uplink relationships |
| CSV | Consolidated port group and network topology inventory |
| JSON | Structured version of the consolidated inventory |
| vDS ZIP | Exported distributed switch configurations for referenced vDS instances |

The HTML report also includes detailed inventory tables covering physical NICs, virtual switches, uplinks, VMkernel adapters, and VM network adapters.

## Example HTML Report

The generated HTML report provides a visual representation of each selected ESXi host's networking configuration.

It displays:
- Standard and distributed virtual switches.
- Port groups and VLAN information.
- Connected VMkernel adapters and virtual machines.
- Physical NICs and their link speeds.
- Uplink relationships.

*Add a screenshot of your generated HTML report here.*

## Requirements

- VMware vCenter Server.
- VMware ESXi hosts.
- Windows PowerShell with VMware PowerCLI installed.
- VMware PowerCLI Core module.

### PowerCLI Installation

If VMware PowerCLI is not already installed, run:

```powershell
Install-Module -Name VMware.PowerCLI -Scope CurrentUser
```

Verify the installation:

```powershell
Get-Module -Name VMware.VimAutomation.Core -ListAvailable
```

## Usage

1. Download or clone this repository:

```bash
git clone https://github.com/Heschamm/vSphere-Network-Topology-Mapper.git
```

2. Open PowerShell.

3. Navigate to the script directory.

4. Execute the script:

```powershell
.\vSphere-Network-Topology-Mapper.ps1
```

5. Enter your vCenter Server FQDN or IP address.

6. Provide your vCenter credentials when prompted.

7. Select the ESXi hosts you want to analyze.

### Host Selection Examples

| Input | Action |
|---|---|
| `1` | Select host number 1 |
| `1,2,4` | Select multiple individual hosts |
| `1-3` | Select hosts from 1 to 3 |
| `1-3,5,7-9` | Combine ranges and individual hosts |
| `A` | Select all discovered hosts |

## Output Structure

The script creates a timestamped output directory in the current working directory.

Example:

```text
vsphere-network-topology-20261203-120000/
│
├── vSphere_Network_Topology.html
├── network_topology_inventory.csv
├── network_topology_inventory.json
│
├── vds_vDS_Production.zip
├── vds_vDS_Management.zip
│
└── ...
```

The HTML report opens automatically after successful generation.

## Security Considerations

- Credentials are requested interactively using `Get-Credential`.
- Credentials are not hardcoded into the script.
- The script sets the PowerCLI invalid certificate action to `Ignore` for the current session. Review this setting and your vCenter certificate trust configuration before using it in production.
- Use an account with sufficient read permissions to retrieve the required vSphere inventory and export distributed switch configurations.
- Treat generated reports and exports as sensitive infrastructure documentation, as they may contain hostnames, IP addresses, MAC addresses, and network configuration details.

## Notes and Limitations

- The script performs inventory and reporting operations; it does not intentionally modify ESXi networking configurations.
- The CSV and JSON files contain the consolidated port group topology records. Detailed inventory for other network components is presented in the HTML report.
- Distributed switch exports are generated for vDS instances referenced by the selected ESXi hosts.
- Review generated reports against the actual vCenter configuration before using them as formal infrastructure documentation.

## Author

**Hesham Awad**

Multi-cloud Solution Architect/ Infrastructure Consultant

- GitHub: [@Heschamm](https://github.com/Heschamm)

For bug reports, improvement suggestions, or contributions, feel free to open an issue or submit a pull request.

