# --- Address list: networks allowed to reach Hubitat -------------------------

resource "routeros_ip_firewall_addr_list" "hubitat_clients" {
  for_each = local.hubitat.clients

  list    = "hubitat-clients"
  address = each.value
  comment = "Hubitat client network (${each.key})"
}

# --- Forward chain: permit client -> Hubitat ---------------------------------

resource "routeros_firewall_filter" "accept_hubitat_clients" {
  chain            = "forward"
  action           = "accept"
  src_address_list = "hubitat-clients"
  dst_address      = local.hubitat.ip
  # RouterOS stores the states in this order; matching it avoids a perpetual diff.
  connection_state = "established,related,new"

  place_before = routeros_firewall_filter.accept_iot_to_wan.id
  depends_on   = [routeros_ip_firewall_addr_list.hubitat_clients]
  comment      = "Allow routed client access to Hubitat"
}

# --- Forward chain: permit Hubitat return path (NAT replies) ----------------
# Required because drop_iot_east_west drops all in-interface=IOT forward
# traffic with no connection-state matcher. dst_address_list is evaluated
# after conntrack reverses the source NAT, so it matches the restored client
# destination.

resource "routeros_firewall_filter" "accept_hubitat_replies" {
  chain            = "forward"
  action           = "accept"
  in_interface     = local.vlans["iot"].name
  src_address      = local.hubitat.ip
  dst_address_list = "hubitat-clients"
  connection_state = "established,related"

  place_before = routeros_firewall_filter.accept_hubitat_clients.id
  depends_on   = [routeros_ip_firewall_addr_list.hubitat_clients]
  comment      = "Allow Hubitat replies back to client VLANs"
}

# --- Source NAT: present clients as the router IOT address ------------------

resource "routeros_ip_firewall_nat" "hubitat_srcnat" {
  chain            = "srcnat"
  action           = "src-nat"
  src_address_list = "hubitat-clients"
  dst_address      = local.hubitat.ip
  to_addresses     = local.hubitat.router_ip
  out_interface    = local.vlans["iot"].name

  place_before = routeros_ip_firewall_nat.masquerade.id
  depends_on   = [routeros_ip_firewall_addr_list.hubitat_clients]
  comment      = "Allow routed access to Hubitat"
}
