output "elb_public_ip" {
  value = azurerm_public_ip.elb.ip_address
}

output "ilb_frontend_ip" {
  value       = local.ilb_frontend_ip
  description = "Next hop for spoke UDRs."
}

output "mgmt_urls" {
  value = { for k, v in azurerm_public_ip.mgmt : k => format("https://%s", v.ip_address) }
}

output "spoke_route_table_id" {
  value = azurerm_route_table.spokes.id
}
