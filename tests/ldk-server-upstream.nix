# Spec 05: the node on upstream LDK Server without LSPS2, on regtest: it starts with no LSPS2 section and follows bitcoind.
{ module, package }:
{
  name = "ldk-server-upstream";

  nodes.server =
    { config, pkgs, ... }:
    let
      bitcoind = config.services.bitcoind.regtest;
      inherit (config.services.lsp.bitcoind.regtest) rpc;
    in
    {
      imports = [ module ];
      services.lsp.ldk-server.regtest = {
        enable = true;
        inherit package;
        rpc.passwordFile = "/etc/ldk-server-regtest-rpc-password";
      };
      environment.etc."ldk-server-regtest-rpc-password".text = "test-only-password";
      environment.systemPackages = [
        (pkgs.writeShellScriptBin "bitcoin-cli-regtest" ''
          exec ${bitcoind.package}/bin/bitcoin-cli -regtest -rpcport=${toString rpc.port} -rpccookiefile=${rpc.cookieFile} "$@"
        '')
      ];
    };

  testScript = ''
    import json
    import tomllib

    unit = "ldk-server-regtest"
    cli = "ldk-server-cli-regtest"

    server.wait_for_unit(f"{unit}.service")

    with subtest("runs the upstream build, its config without an LSPS2 section"):
        script = server.succeed(f"systemctl show -P ExecStart {unit}").split("path=")[1].split(" ")[0]
        start = server.succeed(f"cat {script}")
        assert "exec ${package}/bin/ldk-server /nix/store/" in start, start
        path = server.succeed(f"grep -o '/nix/store/[^ ]*\\.toml' {script}").strip()
        config = tomllib.loads(server.succeed(f"cat {path}"))
        assert "liquidity" not in config, config
        assert config["node"]["enable_zero_fee_commitments"] is True, config["node"]

    with subtest("follows bitcoind over its own RPC user"):
        server.succeed("bitcoin-cli-regtest generatetodescriptor 101 'raw(51)'")
        tip = json.loads(server.succeed("bitcoin-cli-regtest getblockchaininfo"))
        server.wait_until_succeeds(
            f"{cli} get-node-info | grep -q '\"block_hash\": \"{tip['bestblockhash']}\"'", timeout=120
        )
        users = server.succeed("journalctl -u bitcoind-regtest -o cat")
        assert "ThreadRPCServer incorrect password" not in users
        assert "not allowed to call method" not in users
  '';
}
