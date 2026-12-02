# The VMs. What runs on each is not here but in hosts/<name>/stacks.json,
# which the VM reads from main every few minutes (README.md, "How a VM works").

locals {
  aws_region        = "us-east-2"
  availability_zone = "us-east-2a"
  repository        = "PatrickH298/cloud-infra"
  domain            = "holderhub.net"
  timezone          = "America/New_York"

  # Lightsail image for both VMs. The plan workflow checks that it exists
  # (ci/check-lightsail-ids.sh lists the Debian ones if it does not).
  # Changing it replaces both VMs.
  blueprint_id = "debian_13"

  # Names cut over from the old servers: records marked cutover = true below
  # are created only once their name is listed here (README.md, "Cutover").
  # The plan refuses to create a record while a record for the same name and
  # type exists outside Terraform.
  dns_cutover = ["auth", "bytebandit"]

  vms = {
    authentik = {
      # What sets the VM up after it is built: "host-bootstrap" (stack-sync,
      # the system before infra-ansible) or "infra-ansible" (users only, then
      # Pi's setup run). Changing it rebuilds the VM (README.md, "Moving a VM
      # to infra-ansible").
      first_boot = "host-bootstrap"
      # Bump to rebuild this VM from scratch (README.md, "Rebuilding a VM").
      generation = 1
      # 2 vCPU, 4 GB RAM, 80 GB system disk, $24/month. The plan workflow
      # checks the ID. Changing it replaces the VM.
      bundle_id = "medium_3_0"
      # The data disk at /srv. Lightsail disks cannot grow: a bigger one
      # means a snapshot and a new disk.
      disk_size_gb = 16
      # Local time (timezone above). Unattended upgrades run at about 04:00
      # and reboot here only when an update needs it.
      reboot_time = "04:30"
      dns_records = [
        { name = "auth", types = ["A", "AAAA"], cutover = true },
      ]
    }

    ip-valet = {
      # infra-ansible calls this VM "bytebandit".
      first_boot = "host-bootstrap"
      generation = 1
      # 2 vCPU, 2 GB RAM, 60 GB system disk, $12/month.
      bundle_id    = "small_3_0"
      disk_size_gb = 16
      # After authentik's, which ip-valet's sign-in depends on.
      reboot_time = "05:00"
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
