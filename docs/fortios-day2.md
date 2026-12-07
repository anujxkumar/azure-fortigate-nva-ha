# Day-2 FortiOS configuration (run on the primary; HA syncs it)

## Address objects
~~~
config firewall address
    edit "SPOKE-APP"
        set subnet 10.1.0.0 255.255.0.0
    next
    edit "SPOKE-DATA"
        set subnet 10.2.0.0 255.255.0.0
    next
    edit "ONPREM"
        set subnet 10.10.0.0 255.255.0.0
    next
end
~~~

## Outbound internet for spokes (SNAT to port1)
~~~
config firewall policy
    edit 0
        set name "spokes-to-internet"
        set srcintf "port2"
        set dstintf "port1"
        set srcaddr "SPOKE-APP" "SPOKE-DATA"
        set dstaddr "all"
        set action accept
        set schedule "always"
        set service "HTTP" "HTTPS" "DNS"
        set utm-status enable
        set ssl-ssh-profile "certificate-inspection"
        set av-profile "default"
        set webfilter-profile "default"
        set nat enable
    next
end
~~~

## East-west (spoke to spoke, hairpin on port2)
~~~
config firewall policy
    edit 0
        set name "app-to-data-sql"
        set srcintf "port2"
        set dstintf "port2"
        set srcaddr "SPOKE-APP"
        set dstaddr "SPOKE-DATA"
        set action accept
        set schedule "always"
        set service "MS-SQL"
        set nat disable
    next
end
~~~

## Inbound publishing through the external LB (floating IP)
The VIP external IP is the **ELB frontend public IP**, because the LB rule has floating IP enabled. Add a matching ELB rule for the port.
~~~
config firewall vip
    edit "VIP-WEB-443"
        set extip <ELB_FRONTEND_PUBLIC_IP>
        set mappedip "10.1.1.10"
        set extintf "port1"
        set portforward enable
        set extport 443
        set mappedport 443
    next
end
config firewall policy
    edit 0
        set name "inbound-web"
        set srcintf "port1"
        set dstintf "port2"
        set srcaddr "all"
        set dstaddr "VIP-WEB-443"
        set action accept
        set schedule "always"
        set service "HTTPS"
        set utm-status enable
        set ips-sensor "default"
        set nat disable
    next
end
~~~

## Site-to-site VPN from the Azure FortiGate pair to on-prem
- Remote side points to the **ELB frontend public IP** (UDP 500/4500 rules with floating IP are in Terraform).
- On the Azure FortiGate, set `local-gw` to the ELB frontend public IP in phase1 so IKE identities match, and enable dead-peer detection.
- Route `ONPREM` via the tunnel interface; add policies port2 ↔ tunnel.

## Checks
~~~
get system ha status
diagnose sys ha checksum cluster
diagnose sniffer packet any "host 168.63.129.16 and port 8008" 4 5
diagnose debug flow filter addr 10.1.1.10
diagnose debug flow trace start 10
diagnose debug enable
~~~
