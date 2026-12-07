#!/usr/bin/env bash
# FortiGate in Azure: find the image, accept marketplace terms, and wire spoke subnets to the ILB.
# Usage:
#   ./fgt-prereqs.sh images                       # list current FortiGate images
#   URN=fortinet:fortinet_fortigate-vm_v5:<sku>:<version> ./fgt-prereqs.sh terms
#   RG=rg-hub-fortigate SPOKE_RG=rg-app VNET=vnet-spoke-app SUBNET=snet-workload ./fgt-prereqs.sh attach
set -eo pipefail

case "$1" in
  images)
    az vm image list --publisher fortinet --offer fortinet_fortigate-vm_v5 --all \
      --query "[].{sku:sku, version:version, urn:urn}" -o table
    ;;
  terms)
    if [ -z "$URN" ]; then echo "Set URN"; exit 1; fi
    az vm image terms show --urn "$URN" -o table
    az vm image terms accept --urn "$URN" -o none
    echo "Terms accepted for $URN"
    ;;
  attach)
    for v in RG SPOKE_RG VNET SUBNET; do
      if [ -z "$(printenv $v)" ]; then echo "Set $v first"; exit 1; fi
    done
    RTID=$(az network route-table show -g "$RG" -n rt-spokes-via-fgt --query id -o tsv)
    az network vnet subnet update -g "$SPOKE_RG" --vnet-name "$VNET" -n "$SUBNET" --route-table "$RTID" -o none
    echo "Attached rt-spokes-via-fgt to $VNET/$SUBNET. Check effective routes on a VM in that subnet."
    ;;
  *)
    echo "Usage: $0 images | terms | attach"; exit 1 ;;
esac
