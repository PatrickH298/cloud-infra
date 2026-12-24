# First-boot user data: one line that does nothing. The install replaces
# everything a first boot would have set up (nixos.tf).
#
# user_data forces replacement, so the line carries the VM's generation:
# bumping that rebuilds the VM, which comes back from its data disk. Changing
# the line itself rebuilds every VM.
#
# No secrets, ever: the plan, user data included, is printed in public
# Actions logs.

locals {
  user_data = { for name, vm in local.vms : name => ": NixOS, generation ${vm.generation}" }
}
