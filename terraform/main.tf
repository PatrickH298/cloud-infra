# The VMs. What runs on each is not here: it is in nixos/ (nixos/README.md).

locals {
  aws_region        = "us-east-2"
  availability_zone = "us-east-2a"
  repository        = "PatrickH298/cloud-infra"
  domain            = "holderhub.net"

  # The Lightsail image each VM starts from, for the minutes until NixOS is
  # installed over it (nixos.tf). The plan workflow checks that it exists
  # (ci/check-lightsail-ids.sh lists the Debian ones if it does not). Changing
  # it replaces every VM.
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

    netbird = {
      # What Lightsail calls the VM, and what its disk's and its address's
      # names start with, where that is not the key here. Lightsail renames
      # nothing: another name here replaces all three.
      lightsail_name = "headscale"
      generation     = 1
      # 2 vCPU, 2 GB RAM, 60 GB system disk, $12/month. The VM builds its own
      # system, and evaluating one takes about 1 GB (nixos/modules/deploy.nix).
      bundle_id = "small_3_0"
      # NetBird's databases take a few MB: this is Lightsail's smallest disk.
      disk_size_gb = 8
      dns_records = [
        { name = "netbird", types = ["A", "AAAA"], cutover = false },
      ]
    }

    ip-valet = {
      # The VM's own name is "bytebandit". The key stays "ip-valet",
      # which is Lightsail's name for it (see lightsail_name above).
      generation = 1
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

  # VMs elsewhere, which Terraform neither creates nor installs: only their
  # records are here.
  other_vms = {
    # NetBird's relay, a VPS at OVH (nixos/README.md, "The VM at OVH"). Its
    # IPv6 address is in nixos/hosts/netbird-relay/default.nix too.
    netbird-relay = { A = "135.148.138.62", AAAA = "2604:2dc0:101:200::1ade" }
  }

  lightsail_names = { for name, vm in local.vms : name => try(vm.lightsail_name, name) }
}
