locals {
  subnets = {
    external = "10.200.1.0/24"
    internal = "10.200.2.0/24"
    hasync   = "10.200.3.0/24"
    hamgmt   = "10.200.4.0/24"
  }

  # host part of each unit's address in every subnet (.5 = A, .6 = B)
  units = {
    a = { zone = "1", host = 5, conf = "fgt-a.conf", name = "fgt-a" }
    b = { zone = "2", host = 6, conf = "fgt-b.conf", name = "fgt-b" }
  }

  ports = {
    port1 = { subnet = "external", fwd = true }
    port2 = { subnet = "internal", fwd = true }
    port3 = { subnet = "hasync", fwd = false }
    port4 = { subnet = "hamgmt", fwd = false }
  }

  nics = merge([
    for u, uv in local.units : {
      for p, pv in local.ports : format("%s-%s", u, p) => {
        unit   = u
        port   = p
        subnet = pv.subnet
        fwd    = pv.fwd
        host   = uv.host
      }
    }
  ]...)

  ilb_frontend_ip = cidrhost(local.subnets.internal, 4)
}

resource "azurerm_resource_group" "rg" {
  name     = var.resource_group
  location = var.location
}

resource "azurerm_virtual_network" "hub" {
  name                = "vnet-hub-fgt"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name
  address_space       = ["10.200.0.0/16"]
}

resource "azurerm_subnet" "s" {
  for_each             = local.subnets
  name                 = format("snet-%s", each.key)
  resource_group_name  = azurerm_resource_group.rg.name
  virtual_network_name = azurerm_virtual_network.hub.name
  address_prefixes     = [each.value]
}

# ---------------- NSGs ----------------
resource "azurerm_network_security_group" "external" {
  name                = "nsg-fgt-external"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name

  security_rule {
    name                       = "allow-ipsec"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Udp"
    source_port_range          = "*"
    destination_port_ranges    = ["500", "4500"]
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }
}

resource "azurerm_network_security_group" "mgmt" {
  name                = "nsg-fgt-mgmt"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name

  security_rule {
    name                       = "allow-admin"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_ranges    = ["443", "22"]
    source_address_prefix      = var.admin_source_cidr
    destination_address_prefix = "*"
  }
}

resource "azurerm_subnet_network_security_group_association" "external" {
  subnet_id                 = azurerm_subnet.s["external"].id
  network_security_group_id = azurerm_network_security_group.external.id
}

resource "azurerm_subnet_network_security_group_association" "mgmt" {
  subnet_id                 = azurerm_subnet.s["hamgmt"].id
  network_security_group_id = azurerm_network_security_group.mgmt.id
}

# ---------------- Public IPs ----------------
resource "azurerm_public_ip" "elb" {
  name                = "pip-fgt-elb"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name
  allocation_method   = "Static"
  sku                 = "Standard"
  zones               = ["1", "2", "3"]
}

resource "azurerm_public_ip" "mgmt" {
  for_each            = local.units
  name                = format("pip-%s-mgmt", each.value.name)
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name
  allocation_method   = "Static"
  sku                 = "Standard"
  zones               = [each.value.zone]
}

# ---------------- External (public) load balancer ----------------
resource "azurerm_lb" "elb" {
  name                = "lb-fgt-external"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name
  sku                 = "Standard"

  frontend_ip_configuration {
    name                 = "fe-public"
    public_ip_address_id = azurerm_public_ip.elb.id
  }
}

resource "azurerm_lb_backend_address_pool" "elb" {
  name            = "be-fgt-port1"
  loadbalancer_id = azurerm_lb.elb.id
}

resource "azurerm_lb_probe" "elb" {
  name                = "probe-8008"
  loadbalancer_id     = azurerm_lb.elb.id
  protocol            = "Tcp"
  port                = 8008
  interval_in_seconds = 5
  number_of_probes    = 2
}

resource "azurerm_lb_rule" "elb_udp" {
  for_each                       = toset([for p in var.published_udp_ports : tostring(p)])
  name                           = format("udp-%s", each.value)
  loadbalancer_id                = azurerm_lb.elb.id
  protocol                       = "Udp"
  frontend_port                  = tonumber(each.value)
  backend_port                   = tonumber(each.value)
  frontend_ip_configuration_name = "fe-public"
  backend_address_pool_ids       = [azurerm_lb_backend_address_pool.elb.id]
  probe_id                       = azurerm_lb_probe.elb.id
  floating_ip_enabled            = true # FortiGate sees the public frontend IP as destination
  disable_outbound_snat          = true
}

resource "azurerm_lb_outbound_rule" "elb" {
  name                    = "outbound-snat"
  loadbalancer_id         = azurerm_lb.elb.id
  protocol                = "All"
  backend_address_pool_id = azurerm_lb_backend_address_pool.elb.id

  frontend_ip_configuration {
    name = "fe-public"
  }
}

# ---------------- Internal load balancer (HA ports) ----------------
resource "azurerm_lb" "ilb" {
  name                = "lb-fgt-internal"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name
  sku                 = "Standard"

  frontend_ip_configuration {
    name                          = "fe-internal"
    subnet_id                     = azurerm_subnet.s["internal"].id
    private_ip_address_allocation = "Static"
    private_ip_address            = local.ilb_frontend_ip
    zones                         = ["1", "2", "3"]
  }
}

resource "azurerm_lb_backend_address_pool" "ilb" {
  name            = "be-fgt-port2"
  loadbalancer_id = azurerm_lb.ilb.id
}

resource "azurerm_lb_probe" "ilb" {
  name                = "probe-8008"
  loadbalancer_id     = azurerm_lb.ilb.id
  protocol            = "Tcp"
  port                = 8008
  interval_in_seconds = 5
  number_of_probes    = 2
}

resource "azurerm_lb_rule" "ilb_haports" {
  name                           = "ha-ports"
  loadbalancer_id                = azurerm_lb.ilb.id
  protocol                       = "All"
  frontend_port                  = 0
  backend_port                   = 0
  frontend_ip_configuration_name = "fe-internal"
  backend_address_pool_ids       = [azurerm_lb_backend_address_pool.ilb.id]
  probe_id                       = azurerm_lb_probe.ilb.id
  floating_ip_enabled            = false
}

# ---------------- NICs ----------------
resource "azurerm_network_interface" "nic" {
  for_each                       = local.nics
  name                           = format("nic-fgt-%s", each.key)
  location                       = azurerm_resource_group.rg.location
  resource_group_name            = azurerm_resource_group.rg.name
  ip_forwarding_enabled          = each.value.fwd
  accelerated_networking_enabled = true

  ip_configuration {
    name                          = "ipconfig1"
    subnet_id                     = azurerm_subnet.s[each.value.subnet].id
    private_ip_address_allocation = "Static"
    private_ip_address            = cidrhost(local.subnets[each.value.subnet], each.value.host)
    public_ip_address_id          = each.value.port == "port4" ? azurerm_public_ip.mgmt[each.value.unit].id : null
  }
}

resource "azurerm_network_interface_backend_address_pool_association" "elb" {
  for_each                = local.units
  network_interface_id    = azurerm_network_interface.nic[format("%s-port1", each.key)].id
  ip_configuration_name   = "ipconfig1"
  backend_address_pool_id = azurerm_lb_backend_address_pool.elb.id
}

resource "azurerm_network_interface_backend_address_pool_association" "ilb" {
  for_each                = local.units
  network_interface_id    = azurerm_network_interface.nic[format("%s-port2", each.key)].id
  ip_configuration_name   = "ipconfig1"
  backend_address_pool_id = azurerm_lb_backend_address_pool.ilb.id
}

# ---------------- FortiGate VMs ----------------
resource "azurerm_linux_virtual_machine" "fgt" {
  for_each                        = local.units
  name                            = each.value.name
  location                        = azurerm_resource_group.rg.location
  resource_group_name             = azurerm_resource_group.rg.name
  size                            = var.vm_size
  zone                            = each.value.zone
  admin_username                  = var.admin_username
  admin_password                  = var.admin_password
  disable_password_authentication = false

  network_interface_ids = [
    for p in ["port1", "port2", "port3", "port4"] : azurerm_network_interface.nic[format("%s-%s", each.key, p)].id
  ]

  custom_data = base64encode(replace(file(format("%s/%s", path.module, each.value.conf)), "__HA_PASSWORD__", var.ha_password))

  identity {
    type = "SystemAssigned"
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Premium_LRS"
  }

  source_image_reference {
    publisher = var.image_publisher
    offer     = var.image_offer
    sku       = var.image_sku
    version   = var.image_version
  }

  plan {
    publisher = var.image_publisher
    product   = var.image_offer
    name      = var.image_sku
  }
}

# Log disk (FortiGate expects a second disk for logging)
resource "azurerm_managed_disk" "log" {
  for_each             = local.units
  name                 = format("disk-%s-log", each.value.name)
  location             = azurerm_resource_group.rg.location
  resource_group_name  = azurerm_resource_group.rg.name
  storage_account_type = "Premium_LRS"
  create_option        = "Empty"
  disk_size_gb         = 30
  zone                 = each.value.zone
}

resource "azurerm_virtual_machine_data_disk_attachment" "log" {
  for_each           = local.units
  managed_disk_id    = azurerm_managed_disk.log[each.key].id
  virtual_machine_id = azurerm_linux_virtual_machine.fgt[each.key].id
  lun                = 0
  caching            = "ReadWrite"
}

# SDN connector: Reader on the resource group via managed identity
resource "azurerm_role_assignment" "sdn" {
  for_each             = local.units
  scope                = azurerm_resource_group.rg.id
  role_definition_name = "Reader"
  principal_id         = azurerm_linux_virtual_machine.fgt[each.key].identity[0].principal_id
}

# ---------------- Spoke route table (associate to spoke subnets) ----------------
resource "azurerm_route_table" "spokes" {
  name                          = "rt-spokes-via-fgt"
  location                      = azurerm_resource_group.rg.location
  resource_group_name           = azurerm_resource_group.rg.name
  bgp_route_propagation_enabled = false

  route {
    name                   = "default-to-fgt-ilb"
    address_prefix         = "0.0.0.0/0"
    next_hop_type          = "VirtualAppliance"
    next_hop_in_ip_address = local.ilb_frontend_ip
  }
}
