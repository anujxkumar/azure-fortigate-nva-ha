# FortiGate-VM active-passive HA in Azure (ELB/ILB sandwich)

> **Use this when:** the client standardises on FortiGate (same policies, VPNs, SD-WAN and FortiManager/FortiAnalyzer as on-prem) and wants a FortiGate pair as the hub firewall in Azure instead of, or in front of, Azure Firewall.
> **Platforms:** FortiGate-VM (PAYG or BYOL) from Azure Marketplace, FortiOS 7.2/7.4, Azure Standard Load Balancer (public + internal), Terraform / Azure CLI / PowerShell  ·  **Effort:** 1–2 days  ·  **Risk:** High (all traffic flows through the NVA)

| What | Path |
|---|---|
| Terraform (full HA build) | [`terraform/`](terraform/) |
| FortiOS bootstrap (HA, SDN connector, probes) | [`terraform/fgt-a.conf`](terraform/fgt-a.conf), [`terraform/fgt-b.conf`](terraform/fgt-b.conf) |
| Azure CLI helpers (image discovery, terms, UDRs) | [`scripts/cli/fgt-prereqs.sh`](scripts/cli/fgt-prereqs.sh) |
| PowerShell checks (effective routes, LB health) | [`scripts/powershell/Test-FgtHa.ps1`](scripts/powershell/Test-FgtHa.ps1) |
| Day-2 FortiOS config (policies, VIPs, S2S VPN) | [`docs/fortios-day2.md`](docs/fortios-day2.md) |

---

## 1. Overview & scope

~~~mermaid
flowchart TB
  INET((Internet)) --> ELB["Public Standard LB<br/>frontend PIP(s)<br/>floating IP rules"]
  ELB --> A1["FGT-A port1 (external)"]
  ELB -.-> B1["FGT-B port1 (external)"]
  subgraph HUB["Hub VNet 10.200.0.0/16"]
    A1 --- A["FortiGate A<br/>active"]
    B1 --- B["FortiGate B<br/>passive"]
    A -- "port3 HA sync<br/>unicast heartbeat" --- B
    A --- A2["port2 (internal)"]
    B --- B2["port2 (internal)"]
    ILB["Internal Standard LB<br/>frontend 10.200.2.4<br/>HA ports rule"]
    A2 --- ILB
    B2 --- ILB
  end
  SPOKES["Spokes: UDR 0.0.0.0/0 → 10.200.2.4"] --> ILB
~~~

| NIC | Subnet | Purpose |
|---|---|---|
| port1 | `snet-external` 10.200.1.0/24 | Untrusted, ELB backend, outbound internet |
| port2 | `snet-internal` 10.200.2.0/24 | Trusted, ILB backend, next hop for spokes |
| port3 | `snet-hasync` 10.200.3.0/24 | FGCP heartbeat + session sync (unicast) |
| port4 | `snet-hamgmt` 10.200.4.0/24 | Dedicated management with its own public IP per VM |

**How failover works:** both VMs are in the LB backend pools, but only the active unit answers the LB health probe (TCP 8008, FortiGate probe-response). When A fails, B starts answering and both LBs send traffic to B within seconds. Sessions are synced over port3.

**In scope:** marketplace terms, networking, LBs, two FortiGate VMs with bootstrap, HA, SDN connector, UDRs, inbound VIPs, outbound SNAT, failover testing.
**Out of scope:** FortiManager/FortiAnalyzer deployment, SD-WAN, Gateway Load Balancer (GWLB) designs.

---

## 2. Review / discovery
| Item | Why |
|---|---|
| License model: PAYG or BYOL (+ FortiFlex) | Marketplace SKU and licensing steps |
| Throughput / sessions / VPN tunnels needed | VM size (e.g. 4 vCPU for ~1–2 Gbps firewall). **Check Fortinet's Azure sizing guide** |
| Existing FortiOS version on-prem | Keep Azure on the same major version |
| Inbound services to publish | ELB frontend IPs and rules |
| Outbound source-IP requirements (partner allow-lists) | NAT design: ELB outbound rules vs instance public IPs |
| Spokes, on-prem prefixes, existing VPN gateway | UDR design, BGP |
| Accelerated networking support for the VM size | Required for good throughput |

---

## 3. Planning

### Design decisions
| Decision | Recommendation | Reason |
|---|---|---|
| HA model | **Active-passive with ELB + ILB** (Fortinet reference design) | Fast LB-probe failover, no API calls in the data path |
| Alternative | A-P with **SDN connector failover** (moves PIPs/UDRs via API) | When you need one specific public IP for both inbound and outbound |
| Heartbeat | **Unicast** over port3 | Azure doesn't support multicast/broadcast |
| ILB rule | **HA ports** (all protocols, all ports), **floating IP disabled** | Symmetric flows through the same active unit |
| ELB rules | One rule per published service (TCP/UDP), **floating IP enabled** | FortiGate sees the frontend PIP as destination, so VIPs match on it |
| IP forwarding | **Enabled** on port1 and port2 NICs | Azure drops forwarded packets otherwise |
| Accelerated networking | Enabled on data NICs | Throughput and latency |
| Availability | Two VMs in different **availability zones** | Zone resilience |
| SDN connector | Managed identity with Reader on the resource group | Dynamic address objects, and HA SDN failover if used |

### Address plan (example)
| Item | FGT-A | FGT-B |
|---|---|---|
| port1 | 10.200.1.5 | 10.200.1.6 |
| port2 | 10.200.2.5 | 10.200.2.6 |
| port3 | 10.200.3.5 | 10.200.3.6 |
| port4 | 10.200.4.5 (+PIP) | 10.200.4.6 (+PIP) |
| ILB frontend | 10.200.2.4 (next hop for all spokes) | |

Azure reserves the first 4 and the last address of every subnet, so .4 is the first usable address.

---

## 4. Deployment / configuration

### Phase 1: Marketplace prerequisites
1. Find the current image: `az vm image list --publisher fortinet --offer fortinet_fortigate-vm_v5 --all -o table`.
2. Accept the terms for the exact URN: `az vm image terms accept --urn <publisher:offer:sku:version>`.

### Phase 2: Network
3. Hub VNet with the four subnets; NSGs on port1 (allow published ports + IPsec UDP 500/4500) and port4 (management from admin IPs only). No NSG restrictions between port3 peers.
4. Public IPs: one per published service on the ELB, one per VM on port4.

### Phase 3: Load balancers
5. **External (public) Standard LB:** backend pool = port1 of both VMs; health probe TCP 8008; one rule per service with **floating IP enabled**; outbound rule for SNAT if the VMs have no instance public IP on port1.
6. **Internal Standard LB:** frontend 10.200.2.4 in snet-internal; backend pool = port2 of both VMs; probe TCP 8008; **HA ports** rule.

### Phase 4: FortiGate VMs
7. Two VMs (zones 1 and 2), 4 NICs each (port1 primary), IP forwarding on port1/port2, accelerated networking on, system-assigned managed identity.
8. Boot with the custom data in [`fgt-a.conf`](terraform/fgt-a.conf) / [`fgt-b.conf`](terraform/fgt-b.conf): hostname, static IPs, **probe-response** on port1/port2, **HA a-p with unicast-hb** over port3, **ha-mgmt-interface** port4, default route via the port1 subnet gateway (10.200.1.1), routes to spokes via the port2 gateway (10.200.2.1), and the **Azure SDN connector**.
9. BYOL: upload the licence files (or FortiFlex tokens) to both units.

### Phase 5: Routing
10. Spokes: route table with `0.0.0.0/0 → 10.200.2.4` (ILB frontend), gateway propagation disabled.
11. Spoke-to-spoke: covered by the same default route, so traffic hairpins through the FortiGate.
12. GatewaySubnet (if a VPN/ER gateway is in the hub): routes for each spoke prefix → 10.200.2.4.
13. On FortiGate: static routes for every spoke and on-prem prefix via port2 → 10.200.2.1.

### Phase 6: Policies and publishing
14. Outbound: policy port2 → port1, NAT enabled (source NAT to port1 IP; Azure then SNATs to the ELB/instance public IP).
15. Inbound: VIP with **external IP = ELB frontend public IP** (floating IP makes the PIP the destination), mapped to the internal server, plus a policy port1 → port2.
16. East-west: policies port2 → port2 per spoke pair.
See [`docs/fortios-day2.md`](docs/fortios-day2.md) for CLI.

---

## 5. Validation & testing
| # | Test | Expected | How |
|---|---|---|---|
| 1 | HA status | A = primary, B = secondary, in sync | `get system ha status`, `diagnose sys ha checksum cluster` |
| 2 | LB probe health | Only the active unit healthy in both backend pools | Portal → LB → Insights, or [`Test-FgtHa.ps1`](scripts/powershell/Test-FgtHa.ps1) |
| 3 | Spoke VM → internet | Works; source IP = ELB/outbound PIP | `curl ifconfig.me` |
| 4 | Spoke → spoke | Allowed only by policy | `Test-NetConnection` |
| 5 | Inbound VIP | Published service reachable on the ELB PIP | External client |
| 6 | **Failover** | Traffic resumes in seconds; existing TCP sessions survive (session pickup) | `execute ha failover set 1` on A, or stop the A VM |
| 7 | Failback | Clean | `execute ha failover unset 1` |
| 8 | Effective routes on a spoke NIC | 0.0.0.0/0 → 10.200.2.4 | Portal / PowerShell |

---

## 6. Rollback
- **Routing first:** dissociate the spoke route tables (traffic goes back to system routes or to the previous firewall).
- The FortiGate pair can then be stopped or removed without affecting workloads.
- Keep the previous firewall (Azure Firewall or old NVA) running until the FortiGate pair has run for a full business cycle.

---

## 7. Common pitfalls (from Fortinet and Microsoft documentation)
| # | Pitfall | Effect | Prevention |
|---|---|---|---|
| P1 | IP forwarding disabled on port1/port2 NICs | Traffic silently dropped | Enable on both data NICs of both VMs |
| P2 | Multicast heartbeat (default FGCP) | HA never forms | `set unicast-hb enable` + `unicast-hb-peerip` |
| P3 | ILB rule not HA ports, or floating IP enabled on the ILB | Asymmetric flows, dropped sessions | HA ports rule, floating IP off |
| P4 | Probe-response not enabled on the interface | LB marks both units down | `config system probe-response` + `allowaccess probe-response` on port1/port2 |
| P5 | Spoke route table with gateway propagation on | On-prem traffic bypasses the FortiGate | Disable propagation on spoke route tables |
| P6 | Marketplace terms not accepted | Deployment fails | Accept terms for the exact URN first |
| P7 | VIP external IP set to the port1 private IP while ELB floating IP is on | Inbound fails | Use the ELB frontend PIP as the VIP external IP |
| P8 | Undersized VM without accelerated networking | Low throughput | Size per Fortinet guide; enable accelerated networking |

## 8. Lessons learned (apply on every build)
1. Build and test HA and failover **before** moving any routes.
2. Keep FortiOS config in source control (bootstrap + day-2), and back up both units after every change.
3. Use management NICs (port4) with source-restricted NSGs. Never manage through the data path.

## 9. Handover
Topology, IP plan, LB rules list, FortiOS backups (both units), HA failover test results, licence records (BYOL), admin access procedure.

## References
Fortinet Docs: *FortiGate-VM on Azure: Active-Passive HA with Azure load balancers*, *Azure SDN connector*, *Unicast HA heartbeat*. Fortinet `azure-templates` repository on GitHub. Microsoft Learn: *High availability ports overview*, *Deploy highly available NVAs*, *Load balancer floating IP*.
