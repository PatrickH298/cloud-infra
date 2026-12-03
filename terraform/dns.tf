# Cloudflare records for each VM: A to its static IPv4 address, AAAA to its
# IPv6 address (which changes when the VM is rebuilt). DNS only (grey cloud):
# Traefik and CrowdSec must see clients' own addresses. Hosts outside
# Lightsail (external_hosts, below) get an A and an AAAA record to their
# fixed addresses, DNS only too.

locals {
  dns_comment = "Managed by Terraform in ${local.repository}"

  # Hosts outside Lightsail that have a name here: DNS records only, to their
  # fixed addresses. OVH, not Terraform, owns the VM and its addresses.
  external_hosts = {
    # infra-ansible's runner, an OVH VPS for Forgejo's CI jobs.
    runner = {
      ipv4 = "135.148.138.62"
      ipv6 = "2604:2dc0:101:200::1ade"
    }
  }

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

  # "runner.holderhub.net/A" => { fqdn, type, content }
  external_dns_records = merge([
    for name, h in local.external_hosts : {
      "${name}.${local.domain}/A"    = { fqdn = "${name}.${local.domain}", type = "A", content = h.ipv4 }
      "${name}.${local.domain}/AAAA" = { fqdn = "${name}.${local.domain}", type = "AAAA", content = h.ipv6 }
    }
  ]...)
}

# Records already in Cloudflare for each name and type. Cloudflare serves
# every record of a name, so creating ours next to an old one would send
# some clients to the old server.
data "cloudflare_dns_records" "existing" {
  # The name and type of both kinds: one shape, so the maps merge.
  for_each = merge(
    { for k, r in local.dns_records : k => { fqdn = r.fqdn, type = r.type } },
    { for k, r in local.external_dns_records : k => { fqdn = r.fqdn, type = r.type } },
  )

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

resource "cloudflare_dns_record" "external" {
  for_each = local.external_dns_records

  zone_id = var.cloudflare_zone_id
  name    = each.value.fqdn
  type    = each.value.type
  content = each.value.content
  ttl     = 300
  proxied = false
  comment = local.dns_comment

  lifecycle {
    precondition {
      condition = alltrue([
        for r in data.cloudflare_dns_records.existing[each.key].result : try(r.comment, "") == local.dns_comment
      ])
      error_message = "${each.value.fqdn} already has a ${each.value.type} record that Terraform does not manage, and Cloudflare would serve both. Delete it in Cloudflare first, then re-run the plan."
    }
  }
}
