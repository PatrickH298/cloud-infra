# What stands in for Nexus in a VM's test: the real programs that take in and
# keep a VM's logs and metrics (../modules/monitoring.nix), on the VM itself,
# at the name and with the password that machine.nix puts in the secrets.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cert = pkgs.runCommand "test-certificate" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -days 3650 -nodes \
      -keyout $out/key.pem -out $out/cert.pem -subj /CN=ingest.test -addext subjectAltName=DNS:ingest.test
  '';
  settings = pkgs.writeText "vmauth.json" (
    builtins.toJSON {
      users = [
        {
          username = config.networking.hostName;
          password = "test";
          url_map = [
            {
              src_paths = [ "/insert/native" ];
              url_prefix = "http://127.0.0.1:9428/";
            }
            {
              src_paths = [ "/api/v1/write" ];
              url_prefix = "http://127.0.0.1:8428/";
            }
          ];
        }
      ];
    }
  );
in
{
  # Trusted by the agents alone.
  systemd.services.vlagent.environment.SSL_CERT_FILE = "${cert}/cert.pem";
  systemd.services.vmagent.environment.SSL_CERT_FILE = "${cert}/cert.pem";
  services.victorialogs = {
    enable = true;
    listenAddress = "127.0.0.1:9428";
  };
  services.victoriametrics = {
    enable = true;
    listenAddress = "127.0.0.1:8428";
  };
  systemd.services.vmauth = {
    wantedBy = [ "multi-user.target" ];
    serviceConfig.ExecStart = lib.concatStringsSep " " [
      "${pkgs.victoriametrics}/bin/vmauth"
      "-auth.config=${settings}"
      "-httpListenAddr=127.0.0.1:8443"
      "-tls"
      "-tlsCertFile=${cert}/cert.pem"
      "-tlsKeyFile=${cert}/key.pem"
    ];
  };
}
