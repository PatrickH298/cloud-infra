# Temporary: a VM of ip-valet's size, to see whether nixos-anywhere can turn a
# 2 GB Lightsail VM into NixOS (nixos-test/). No data disk, no static address,
# no DNS: nothing depends on it. Remove this file, nixos-test/ and the Nix
# steps in the workflows once the answer is in, and the apply deletes the VM.

resource "aws_lightsail_instance" "nixos_test" {
  name              = "nixos-test"
  availability_zone = local.availability_zone
  blueprint_id      = local.blueprint_id
  bundle_id         = local.vms["ip-valet"].bundle_id
  ip_address_type   = "dualstack"
  # No user_data: the installer replaces the stock Debian whole.
}

# SSH alone, keys only.
resource "aws_lightsail_instance_public_ports" "nixos_test" {
  instance_name = aws_lightsail_instance.nixos_test.name

  port_info {
    protocol   = "tcp"
    from_port  = 22
    to_port    = 22
    cidrs      = ["0.0.0.0/0"]
    ipv6_cidrs = ["::/0"]
  }

  # A new instance starts with Lightsail's default firewall.
  lifecycle {
    replace_triggered_by = [aws_lightsail_instance.nixos_test.arn]
  }
}

# The install, once per instance: an instance's ARN is new with every one.
resource "terraform_data" "nixos_test_install" {
  triggers_replace = [aws_lightsail_instance.nixos_test.arn]

  provisioner "local-exec" {
    command = "${path.module}/../nixos-test/install.sh ${aws_lightsail_instance.nixos_test.name}"
  }

  # Not while its ports change.
  depends_on = [aws_lightsail_instance_public_ports.nixos_test]
}
