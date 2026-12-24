# The VMs with nixos = true in main.tf: NixOS, from nixos/ in this repository.
# Lightsail has no NixOS image, so each starts as Debian, and this apply
# replaces it, once per instance (an instance's ARN is new with every one):
#
#   1. the instance is created, with nothing attached;
#   2. nixos/install.sh installs the VM's system over Debian. The data disk is
#      not there yet, so the installer cannot touch it;
#   3. lightsail.tf attaches the disk, the static IPv4 address and the
#      firewall (its depends_on);
#   4. nixos/start.sh reboots the VM with its disk, unless its ingress answers
#      already, and waits for its ingress.
#
# After that the VM follows main by itself (nixos/modules/deploy.nix), and
# Terraform does not touch its system again.

locals {
  nixos_vms = { for name, vm in local.vms : name => vm if vm.nixos }
}

resource "terraform_data" "nixos_install" {
  for_each = local.nixos_vms

  triggers_replace = [aws_lightsail_instance.vm[each.key].arn]

  provisioner "local-exec" {
    command = "${path.module}/../nixos/install.sh ${each.key}"
  }

  lifecycle {
    precondition {
      # Checked on the pull request, not found out with the VM gone. Until the
      # VM has its key, .sops.yaml names a placeholder, which no secrets file
      # is encrypted to.
      condition = strcontains(
        file("${path.module}/../nixos/secrets/${each.key}.yaml"),
        "recipient: ${regex("&${each.key} (\\S+)", file("${path.module}/../nixos/.sops.yaml"))[0]}\n",
      )
      error_message = "nixos/secrets/${each.key}.yaml is not encrypted to ${each.key}'s key in nixos/.sops.yaml: the VM could not read its secrets (nixos/README.md, \"Moving a VM\")."
    }
  }
}

resource "terraform_data" "nixos_start" {
  for_each = local.nixos_vms

  triggers_replace = [aws_lightsail_instance.vm[each.key].arn]

  provisioner "local-exec" {
    command = "${path.module}/../nixos/start.sh ${each.key} ${aws_lightsail_static_ip.vm[each.key].ip_address}"
  }

  depends_on = [
    aws_lightsail_disk_attachment.data,
    aws_lightsail_static_ip_attachment.vm,
    aws_lightsail_instance_public_ports.vm,
  ]
}
