# First-boot user data: host/first-boot.sh alone, which creates the users
# admin and ansible with their keys from ssh-pubkeys. Pi's setup run does
# the rest (infra-ansible's README, "A new or rebuilt cloud VM").
#
# Lightsail accepts user data only as a single line (the provider's
# documentation), so the script travels gzipped and base64-encoded, and the
# line writes it out and runs it. cloud-init runs it once per instance.
#
# user_data forces replacement: changing host/first-boot.sh rebuilds every
# VM, which comes back from its data disk. Keys are downloaded at first boot
# and never travel in user_data, so a key change rebuilds nothing.
#
# A NixOS VM (nixos = true in main.tf) gets no script, only its generation:
# the install replaces everything a first boot would have set up (nixos.tf).
#
# No secrets, ever: the plan, user data included, is printed in public
# Actions logs.

locals {
  # The generation is first-boot's argument, so bumping it changes user_data
  # and rebuilds the VM.
  user_data = {
    for name, vm in local.vms : name => vm.nixos ? ": NixOS, generation ${vm.generation}" : join(" && ", [
      "mkdir -p /usr/local/sbin",
      "printf %s ${base64gzip(file("${path.module}/../host/first-boot.sh"))} | base64 -d | gunzip > /usr/local/sbin/first-boot",
      "chmod 0755 /usr/local/sbin/first-boot",
      "/usr/local/sbin/first-boot ${vm.generation}",
    ])
  }
}
