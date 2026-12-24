# The VMs. What runs on each is not here: with nixos = false infra-ansible
# sets the VM up and runs its stacks (README.md, "How a VM is set up"), with
# nixos = true the VM runs NixOS from this repository (nixos/README.md).

locals {
  aws_region        = "us-east-2"
  availability_zone = "us-east-2a"
  repository        = "PatrickH298/cloud-infra"
  domain            = "holderhub.net"

  # Lightsail image for both VMs, also where NixOS is installed over it. The
  # plan workflow checks that it exists (ci/check-lightsail-ids.sh lists the
  # Debian ones if it does not). Changing it replaces both VMs.
  blueprint_id = "debian_13"

  # Names cut over from the old servers: records marked cutover = true below
  # are created only once their name is listed here (README.md, "Cutover").
  # The plan refuses to create a record while a record for the same name and
  # type exists outside Terraform.
  dns_cutover = ["auth", "bytebandit"]

  vms = {
    authentik = {
      # Bump to rebuild this VM from scratch (README.md, "Rebuilding a VM").
      generation = 1
      # Changing it rebuilds the VM (nixos/README.md, "Moving a VM").
      nixos = false
      # 2 vCPU, 4 GB RAM, 80 GB system disk, $24/month. The plan workflow
      # checks the ID. Changing it replaces the VM.
      bundle_id = "medium_3_0"
      # The data disk at /srv. Lightsail disks cannot grow: a bigger one
      # means a snapshot and a new disk.
      disk_size_gb = 16
      dns_records = [
        { name = "auth", types = ["A", "AAAA"], cutover = true },
      ]
    }

    ip-valet = {
      # infra-ansible calls this VM "bytebandit". The key stays "ip-valet":
      # Lightsail names the VM, its disk and its address after it, so
      # renaming it would replace all three.
      generation = 1
      # Changing it rebuilds the VM (nixos/README.md, "Moving a VM").
      nixos = false
      # 2 vCPU, 2 GB RAM, 60 GB system disk, $12/month.
      bundle_id    = "small_3_0"
      disk_size_gb = 16
      dns_records = [
        { name = "bytebandit", types = ["A", "AAAA"], cutover = true },
        { name = "ipvalet-api", types = ["A", "AAAA"], cutover = false },
        # Address detection: exactly one address family each, or the site
        # cannot learn the family the browser did not use.
        { name = "ipv4-detect", types = ["A"], cutover = false },
        { name = "ipv6-detect", types = ["AAAA"], cutover = false },
      ]
    }
  }
}
