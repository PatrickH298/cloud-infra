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

output "first_boot_sha256" {
  description = "Hash of host/first-boot.sh, the script in user_data: a change here rebuilds the VMs."
  value       = filesha256("${path.module}/../host/first-boot.sh")
}
