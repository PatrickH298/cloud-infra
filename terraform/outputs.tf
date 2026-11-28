output "vms" {
  description = "Addresses of each VM, and how to log in."
  value = {
    for name, vm in aws_lightsail_instance.vm : name => {
      ipv4 = aws_lightsail_static_ip.vm[name].ip_address
      ipv6 = vm.ipv6_addresses
      ssh  = "ssh admin@${aws_lightsail_static_ip.vm[name].ip_address}"
    }
  }
}

output "dns_records" {
  description = "The records Terraform manages, and where they point."
  value       = { for key, r in cloudflare_dns_record.vm : key => r.content }
}

output "host_files_sha256" {
  description = "Hashes of the files in user_data: a change here rebuilds the VMs."
  value       = { for dst, src in local.host_files : dst => filesha256(src) }
}
