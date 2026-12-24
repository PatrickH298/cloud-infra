# Per VM: the instance, its data disk at /srv, a static IPv4 address and the
# Lightsail firewall.
#
# Rebuilding a VM (a changed first-boot script, generation, blueprint or
# bundle): Terraform detaches the disk (the provider stops the instance
# first, so it shuts down cleanly), destroys the instance, creates the new one
# and attaches the disk again. Pi's setup run mounts it (on a NixOS VM, the
# apply installs the system first: nixos.tf), and the stacks come back with
# their state. The static IPv4 address stays; the IPv6 address
# changes and the AAAA records follow in the same apply.
#
# Lightsail drops the disk attachment, the static IP attachment and the
# firewall with the old instance, and the provider deletes an instance
# without detaching anything first. Terraform would keep all three in its
# state and leave the new instance without them, until a later apply
# noticed. So each is replaced with its instance (replace_triggered_by: an
# instance's ARN is new with every instance, and only then).
# ci/check-plan.sh fails a plan that rebuilds a VM without them.
#
# Removing the disk attachment stops the instance, and Lightsail refuses to
# change an instance's ports while it is stopping. So the static IP
# attachment and the firewall depend on the disk attachment: Terraform
# removes them first, while the instance runs, and creates them after it.

resource "aws_lightsail_disk" "data" {
  for_each = local.vms

  name              = "${each.key}-data"
  size_in_gb        = each.value.disk_size_gb
  availability_zone = local.availability_zone

  # All state lives here: databases, Docker volumes (certificates, CrowdSec),
  # secrets. Removing a VM from local.vms fails the plan instead of deleting
  # its disk; to really delete one, remove this first, in its own change.
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_lightsail_instance" "vm" {
  for_each = local.vms

  name              = each.key
  availability_zone = local.availability_zone
  blueprint_id      = local.blueprint_id
  bundle_id         = each.value.bundle_id
  ip_address_type   = "dualstack"
  user_data         = local.user_data[each.key]
  # No key_pair_name: Lightsail's default key is installed at launch, and
  # first-boot stops sshd from reading it (keys come from ssh-pubkeys only).
  # On a NixOS VM the install replaces it with everything else.

  lifecycle {
    precondition {
      # EC2's limit; Lightsail documents none. Shrink host/first-boot.sh
      # rather than finding out at apply time.
      condition     = length(local.user_data[each.key]) <= 16384
      error_message = "user_data for ${each.key} is ${length(local.user_data[each.key])} bytes, over 16 KiB."
    }
  }
}

resource "aws_lightsail_disk_attachment" "data" {
  for_each = local.vms

  disk_name     = aws_lightsail_disk.data[each.key].name
  instance_name = aws_lightsail_instance.vm[each.key].name
  # Lightsail's name for the attachment point; inside the VM the disk is
  # found by its filesystem label, not by device name.
  disk_path = "/dev/xvdf"

  # Not before NixOS is installed: its installer never sees this disk.
  depends_on = [terraform_data.nixos_install]

  lifecycle {
    replace_triggered_by = [aws_lightsail_instance.vm[each.key].arn]
  }
}

resource "aws_lightsail_static_ip" "vm" {
  for_each = local.vms

  name = "${each.key}-ipv4"
}

resource "aws_lightsail_static_ip_attachment" "vm" {
  for_each = local.vms

  static_ip_name = aws_lightsail_static_ip.vm[each.key].name
  instance_name  = aws_lightsail_instance.vm[each.key].name

  # Removed before the disk attachment, which stops the instance.
  depends_on = [aws_lightsail_disk_attachment.data]

  lifecycle {
    replace_triggered_by = [aws_lightsail_instance.vm[each.key].arn]
  }
}

# The whole firewall: Lightsail closes every port not listed. SSH is open to
# everyone, keys only (first-boot, then infra-ansible's sshd role; or
# nixos/modules/base.nix); 80 and 443 go to Traefik.
resource "aws_lightsail_instance_public_ports" "vm" {
  for_each = local.vms

  instance_name = aws_lightsail_instance.vm[each.key].name

  dynamic "port_info" {
    for_each = [22, 80, 443]
    content {
      protocol   = "tcp"
      from_port  = port_info.value
      to_port    = port_info.value
      cidrs      = ["0.0.0.0/0"]
      ipv6_cidrs = ["::/0"]
    }
  }

  # Removed before the disk attachment, which stops the instance: Lightsail
  # refuses to change the ports of an instance that is stopping.
  depends_on = [aws_lightsail_disk_attachment.data]

  # A new instance starts with Lightsail's default firewall: 22 and 80 only.
  lifecycle {
    replace_triggered_by = [aws_lightsail_instance.vm[each.key].arn]
  }
}
