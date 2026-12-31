# Spec: specs/architecture.md: VSS on a LAN, as the desktop runs it, with signed requests from either side of its firewall.
{ module }:
let
  # Upstream's ping test bodies (.github/workflows/ping-tests.yml:60,64 at 406370659b56):
  # put k1 = "k1v1" in store "storeId", unconditionally (version -1), then get k1.
  put = "0A0773746F726549641A150A026B3110FFFFFFFFFFFFFFFFFF011A046B317631";
  get = "0A0773746F7265496412026B31";
  # GetObjectResponse { value: KeyValue { key: "k1", version: 1, value: "k1v1" } }
  stored = "120c0a026b3110011a046b317631";
  alice = "0100000000000000000000000000000000000000000000000000000000000000";
  bob = "0200000000000000000000000000000000000000000000000000000000000000";
in
{
  name = "vss-server-lan";

  nodes = {
    server = {
      imports = [ module ];
      virtualisation.vlans = [
        1
        2
      ];
      services.tender-stack.vss-server.mainnet = {
        enable = true;
        acknowledgeNoBackup = true;
        bindAddress = "0.0.0.0";
        firewall.interfaces = [ "eth1" ];
      };
    };

    lan =
      { pkgs, ... }:
      {
        virtualisation.vlans = [ 1 ];
        environment.systemPackages = [
          (pkgs.writers.writePython3Bin "vss-call" {
            libraries = [ pkgs.python3Packages.coincurve ];
          } (builtins.readFile ./vss-call.py))
        ];
      };

    other =
      { pkgs, ... }:
      {
        virtualisation.vlans = [ 2 ];
        environment.systemPackages = [ pkgs.curl ];
      };
  };

  testScript =
    { nodes, ... }:
    let
      endpoint = "http://${nodes.server.networking.primaryIPAddress}:8080/vss";
      eth2 = (builtins.head nodes.server.networking.interfaces.eth2.ipv4.addresses).address;
    in
    ''
      start_all()
      server.wait_for_open_port(8080)

      def call(key, path, body):
          status, _, response = lan.succeed(f"vss-call ${endpoint}/{path} {key} {body}").strip().partition(" ")
          return int(status), response

      def get(key):
          return call(key, "getObject", "${get}")

      status, _ = call("${alice}", "putObjects", "${put}")
      assert status == 200, f"put answered {status}"
      assert get("${alice}") == (200, "${stored}"), get("${alice}")

      # Storage is per key: another key sees nothing under the same store id.
      status, _ = get("${bob}")
      assert status == 404, f"bob's get answered {status}"

      server.succeed("systemctl restart vss-server-mainnet")
      server.wait_for_open_port(8080)
      assert get("${alice}") == (200, "${stored}"), f"after a vss-server-mainnet restart: {get('${alice}')}"

      # A PostgreSQL crash: requests fail until systemd restarts it, then the same
      # vss-server-mainnet process serves them again.
      pid = server.succeed("systemctl show -P MainPID vss-server-mainnet")
      server.succeed("systemctl kill --signal=KILL vss-mainnet-postgresql")
      status, _ = get("${alice}")
      assert status == 500, f"during the outage: {status}"
      retry(lambda _: get("${alice}") == (200, "${stored}"))
      assert server.succeed("systemctl show -P MainPID vss-server-mainnet") == pid, "vss-server-mainnet restarted"

      # eth2 reaches the server but not the port.
      other.succeed("ping -c 1 -W 5 ${eth2}")
      other.fail("curl -sS --connect-timeout 5 http://${eth2}:8080/metrics")
    '';
}
