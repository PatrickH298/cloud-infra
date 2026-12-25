# Cloudflare records for each VM: A to its static IPv4 address, AAAA to its
# IPv6 address (which changes when the VM is rebuilt). DNS only (grey cloud):
# Traefik and CrowdSec must see clients' own addresses, and Tailscale clients
# must reach Headscale itself.

locals {
  dns_comment = "Managed by Terraform in ${local.repository}"

  # "auth.holderhub.net/A" => { vm, fqdn, type }
  dns_records = merge([
    for vm_name, vm in local.vms : {
      for rec in flatten([
        for r in vm.dns_records : [for t in r.types : { name = r.name, type = t, cutover = r.cutover }]
      ]) :
      "${rec.name}.${local.domain}/${rec.type}" => {
        vm   = vm_name
        fqdn = "${rec.name}.${local.domain}"
        type = rec.type
      }
      if !rec.cutover || contains(local.dns_cutover, rec.name)
    }
  ]...)
}

# Records already in Cloudflare for each name and type. Cloudflare serves
# every record of a name, so creating ours next to an old one would send
# some clients to the old server.
data "cloudflare_dns_records" "existing" {
  for_each = local.dns_records

  zone_id = var.cloudflare_zone_id
  type    = each.value.type
  name = {
    exact = each.value.fqdn
  }
}

resource "cloudflare_dns_record" "vm" {
  for_each = local.dns_records

  zone_id = var.cloudflare_zone_id
  name    = each.value.fqdn
  type    = each.value.type
  content = (each.value.type == "A"
    ? aws_lightsail_static_ip.vm[each.value.vm].ip_address
    : aws_lightsail_instance.vm[each.value.vm].ipv6_addresses[0]
  )
  ttl     = 300
  proxied = false
  comment = local.dns_comment

  lifecycle {
    precondition {
      condition = alltrue([
        for r in data.cloudflare_dns_records.existing[each.key].result : try(r.comment, "") == local.dns_comment
      ])
      error_message = "${each.value.fqdn} already has a ${each.value.type} record that Terraform does not manage, and Cloudflare would serve both. Delete it in Cloudflare first (README.md, \"Cutover\"), then re-run the plan."
    }
  }
}
