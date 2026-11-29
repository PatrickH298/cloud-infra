# First-boot user data: host-bootstrap, ssh-keys-sync and this VM's
# settings. (stack-sync is not here: the VM runs it from its checkout of this
# repository, so it updates without a rebuild.)
#
# Lightsail accepts user data only as a single line (the provider's
# documentation), so each file travels gzipped and base64-encoded, and the
# line writes them out and runs host-bootstrap. cloud-init runs it once per
# instance.
#
# user_data forces replacement: changing a host script or a setting below
# rebuilds the VM, which comes back from its data disk. What the VM runs
# (hosts/<name>/stacks.json, host/stack-sync.sh) and who may log in
# (ssh/authorized_keys) are read from main at runtime instead, and never
# rebuild anything.
#
# No secrets, ever: the plan, user data included, is printed in public
# Actions logs.

locals {
  host_files = {
    "/usr/local/sbin/host-bootstrap" = "${path.module}/../host/host-bootstrap.sh"
    "/usr/local/sbin/ssh-keys-sync"  = "${path.module}/../host/ssh-keys-sync.sh"
  }

  # /etc/host/host.conf, sourced by the scripts.
  host_conf = {
    for name, vm in local.vms : name => {
      HOST_ROLE       = name
      HOST_NAME       = name
      HOST_GENERATION = tostring(vm.generation)
      TIMEZONE        = local.timezone
      REBOOT_TIME     = vm.reboot_time
      CONFIG_REPO     = "https://github.com/${local.repository}"
      CONFIG_REF      = "main"
      KEYS_URL        = "https://raw.githubusercontent.com/${local.repository}/main/ssh/authorized_keys"
    }
  }

  user_data = {
    for name, conf in local.host_conf : name => join(" && ", concat(
      ["mkdir -p /etc/host /usr/local/sbin"],
      ["printf %s ${base64gzip(join("", [for k, v in conf : "${k}=${v}\n"]))} | base64 -d | gunzip > /etc/host/host.conf"],
      [for dst, src in local.host_files : "printf %s ${base64gzip(file(src))} | base64 -d | gunzip > ${dst}"],
      ["chmod 0755 ${join(" ", keys(local.host_files))}", "/usr/local/sbin/host-bootstrap"],
    ))
  }

  # ssh/authorized_keys must hold a key before a VM exists: sshd reads keys
  # from it alone, so a VM created without one cannot be logged in to.
  admin_keys = [
    for line in split("\n", file("${path.module}/../ssh/authorized_keys")) : trimspace(line)
    if trimspace(line) != "" && !startswith(trimspace(line), "#")
  ]
}

# host.conf is sourced by bash: values must not need quoting.
check "host_conf_values" {
  assert {
    condition = alltrue(flatten([
      for conf in values(local.host_conf) : [for v in values(conf) : can(regex("^[A-Za-z0-9_./:@+-]+$", v))]
    ]))
    error_message = "A host.conf value contains a character that would need quoting."
  }
}
