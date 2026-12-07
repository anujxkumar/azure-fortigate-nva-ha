<#
.SYNOPSIS
  Check a FortiGate A-P HA deployment from the Azure side:
  - IP forwarding on data NICs
  - LB backend health (which unit is answering the 8008 probe)
  - Effective routes on a spoke VM NIC

.EXAMPLE
  .\Test-FgtHa.ps1 -ResourceGroup rg-hub-fortigate -SpokeNicName nic-vm-app01 -SpokeResourceGroup rg-app
#>
param(
    [Parameter(Mandatory)] [string] $ResourceGroup,
    [string] $SpokeNicName,
    [string] $SpokeResourceGroup
)

'== IP forwarding on FortiGate NICs =='
Get-AzNetworkInterface -ResourceGroupName $ResourceGroup |
    Where-Object Name -like 'nic-fgt-*' |
    Select-Object Name, EnableIPForwarding, EnableAcceleratedNetworking,
        @{n='PrivateIp';e={$_.IpConfigurations[0].PrivateIpAddress}} | Format-Table -AutoSize

'== Load balancer backend health (via Azure Monitor metric DipAvailability) =='
foreach ($lbName in 'lb-fgt-external','lb-fgt-internal') {
    $lb = Get-AzLoadBalancer -Name $lbName -ResourceGroupName $ResourceGroup
    $m  = Get-AzMetric -ResourceId $lb.Id -MetricName 'DipAvailability' -TimeGrain 00:01:00 -StartTime (Get-Date).AddMinutes(-10) -AggregationType Average -WarningAction SilentlyContinue
    $last = ($m.Data | Where-Object Average -ne $null | Select-Object -Last 1).Average
    [pscustomobject]@{ LoadBalancer = $lbName; ProbeHealthPercent = $last } | Format-Table
}
'Expect about 50% per pool: only the active FortiGate answers the probe.'

if ($SpokeNicName) {
    "== Effective routes on $SpokeNicName =="
    Get-AzEffectiveRouteTable -NetworkInterfaceName $SpokeNicName -ResourceGroupName $SpokeResourceGroup |
        Where-Object { $_.AddressPrefix -contains '0.0.0.0/0' } |
        Select-Object @{n='Prefix';e={$_.AddressPrefix -join ','}}, NextHopType,
            @{n='NextHop';e={$_.NextHopIpAddress -join ','}}, State | Format-Table
}
