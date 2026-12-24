# What stands in for the outside in a VM's test (ip-valet.nix, authentik.nix):
# small stacks under the real ones' names, an empty disk, secrets made for the
# test, a Borg repository on the VM, and a web server that writes down what
# healthchecks.io and Pushover would get.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  secrets =
    pkgs.runCommand "test-secrets"
      {
        nativeBuildInputs = [
          pkgs.age
          pkgs.sops
        ];
        plain = builtins.toJSON (
          lib.mapAttrs (_: _: "test") config.sops.secrets
          // {
            heartbeat-url = "http://127.0.0.1:8080/heartbeat";
            pushover-e2ee-key = lib.strings.replicate 64 "a";
          }
          // config.test.secrets
        );
      }
      ''
        mkdir $out
        # Post-quantum, as the real one.
        age-keygen -pq -o $out/age.key
        echo "$plain" > plain.json
        sops encrypt --age "$(age-keygen -y $out/age.key)" --output-type yaml plain.json > $out/secrets.yaml
      '';
  image = pkgs.dockerTools.buildImage {
    name = "stack-test";
    tag = "latest";
    copyToRoot = [ pkgs.busybox ];
  };
  # Answers every request with Pushover's "status 1", and writes each one
  # down.
  standIn = pkgs.writers.writePython3 "stand-in" { } ''
    from http.server import BaseHTTPRequestHandler, HTTPServer


    class Handler(BaseHTTPRequestHandler):
        def answer(self):
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length).decode()
            with open("/var/log/stand-in.log", "a") as log:
                log.write(f"{self.command} {self.path} {body}\n")
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b'{"status": 1}')

        do_GET = do_POST = answer


    HTTPServer(("127.0.0.1", 8080), Handler).serve_forever()
  '';
in
{
  options.test.secrets = lib.mkOption {
    type = lib.types.attrsOf lib.types.str;
    default = { };
    description = "Secrets whose value the test checks. The others are \"test\".";
  };

  config = {
    virtualisation = {
      memorySize = 2048;
      emptyDiskImages = [ 1024 ];
      # Only the interface the VM reaches the outside with, as on Lightsail.
      vlans = [ ];
      fileSystems = import ../modules/data-disk-mounts.nix;
    };

    sops.defaultSopsFile = lib.mkForce "${secrets}/secrets.yaml";
    # It is checked at evaluation, before the test's file is built.
    sops.validateSopsFiles = false;
    environment.etc."test/age.key".source = "${secrets}/age.key";

    cloud.stacks.ingress = {
      src = lib.mkForce ./stacks/ingress;
      files = lib.mkForce { };
      env = lib.mkForce "";
    };
    # There is no registry to pull from.
    # Wants, not Requires, so that a restart of Docker reaches the stacks
    # through their own units alone (../modules/stacks.nix). And nothing
    # without the data disk, as the stacks, or `docker load` would have the
    # socket start Docker again and again.
    systemd.services.load-test-image = {
      wants = [ "docker.service" ];
      after = [ "docker.service" ];
      unitConfig.RequiresMountsFor = [ "/srv" ];
      wantedBy = [ "stack-ingress.service" ];
      before = [ "stack-ingress.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = "${lib.getExe config.virtualisation.docker.package} load -i ${image}";
    };

    cloud.nightly = {
      repo = lib.mkForce "/var/lib/borg-repo";
      keepLast = 2;
    };
    cloud.alerts.pushoverApi = "http://127.0.0.1:8080/pushover";
    systemd.services.stand-in = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = standIn;
    };
  };
}
