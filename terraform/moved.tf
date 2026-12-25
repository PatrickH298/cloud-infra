# The netbird VM under its new key in local.vms: the same VM, disk and address,
# not new ones. To go once applied.

moved {
  from = aws_lightsail_disk.data["headscale"]
  to   = aws_lightsail_disk.data["netbird"]
}

moved {
  from = aws_lightsail_instance.vm["headscale"]
  to   = aws_lightsail_instance.vm["netbird"]
}

moved {
  from = aws_lightsail_disk_attachment.data["headscale"]
  to   = aws_lightsail_disk_attachment.data["netbird"]
}

moved {
  from = aws_lightsail_static_ip.vm["headscale"]
  to   = aws_lightsail_static_ip.vm["netbird"]
}

moved {
  from = aws_lightsail_static_ip_attachment.vm["headscale"]
  to   = aws_lightsail_static_ip_attachment.vm["netbird"]
}

moved {
  from = aws_lightsail_instance_public_ports.vm["headscale"]
  to   = aws_lightsail_instance_public_ports.vm["netbird"]
}

moved {
  from = terraform_data.nixos_install["headscale"]
  to   = terraform_data.nixos_install["netbird"]
}

moved {
  from = terraform_data.nixos_start["headscale"]
  to   = terraform_data.nixos_start["netbird"]
}
