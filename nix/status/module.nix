# Spec 10: lsp-status, one read-only command over the enabled services' units and state.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib)
    concatLists
    filterAttrs
    getExe'
    mapAttrsToList
    mkEnableOption
    mkIf
    optional
    optionals
    ;

  cfg = config.services.lsp.status;
  lsp = config.services.lsp;
  address = import ../address.nix lib;

  enabled = service: filterAttrs (_: c: c.enable) lsp.${service};

  # The running system's wrappers: reading them from systemPackages, which holds lsp-status, would recurse.
  bin = name: "/run/current-system/sw/bin/${name}";

  daemon =
    kind: network: unit: extra:
    {
      unit = "${unit}.service";
      inherit kind network;
    }
    // extra;

  # A PostgreSQL or HTTP unit beside a service: its state alone.
  helper = unit: { unit = "${unit}.service"; };

  perNetwork = service: f: concatLists (mapAttrsToList f (enabled service));

  daemons =
    perNetwork "bitcoind" (
      net: _: [ (daemon "bitcoind" net "bitcoind-${net}" { cli = bin "bitcoin-cli-${net}"; }) ]
    )
    ++ perNetwork "esplora" (
      net: c: [ (daemon "esplora" net "esplora-${net}" { url = "http://${address.localTarget c}"; }) ]
    )
    ++ perNetwork "fulcrum" (net: _: [ (daemon "fulcrum" net "fulcrum-${net}" { }) ])
    ++ perNetwork "vss-server" (
      net: c: [
        (daemon "vss-server" net "vss-server-${net}" {
          pgbackrest = if c.backup.enable then bin "pgbackrest-vss-${net}-postgresql" else null;
        })
        (helper "vss-${net}-postgresql")
      ]
    )
    ++ perNetwork "rgs" (
      net: c:
      [
        (daemon "rgs" net "rgs-${net}" {
          update_time = "/var/lib/rgs-${net}/symlinks/update_time.txt";
        })
        (helper "rgs-${net}-postgresql")
      ]
      ++ optional c.http.enable (helper "rgs-${net}-http")
    )
    ++ perNetwork "ldk-server" (
      net: _: [ (daemon "ldk-server" net "ldk-server-${net}" { cli = bin "ldk-server-cli-${net}"; }) ]
    )
    ++ optional (lsp.proxy.enable or false) (helper "nginx");

  pair = unit: {
    service = "${unit}.service";
    timer = "${unit}.timer";
  };

  backupPairs =
    cluster: c:
    optionals c.backup.enable [
      (pair "${cluster}-backup")
      (pair "${cluster}-backup-check")
    ];

  checks =
    perNetwork "vss-server" (net: backupPairs "vss-${net}-postgresql")
    ++ perNetwork "rgs" (
      net: c: backupPairs "rgs-${net}-postgresql" c ++ [ (pair "rgs-${net}-freshness-check") ]
    );

  manifest = {
    inherit daemons checks;
    tools = {
      systemctl = getExe' config.systemd.package "systemctl";
      busctl = getExe' config.systemd.package "busctl";
    };
  };

  lsp-status = pkgs.writeTextFile {
    name = "lsp-status";
    executable = true;
    destination = "/bin/lsp-status";
    text =
      "#!${pkgs.python3}/bin/python3 -I\n"
      +
        builtins.replaceStrings
          [ "@manifest@" ]
          [
            "${pkgs.writeText "lsp-status.json" (builtins.toJSON manifest)}"
          ]
          (builtins.readFile ./lsp-status.py);
    passthru = { inherit manifest; };
  };
in
{
  options.services.lsp.status.enable =
    mkEnableOption "`lsp-status`, which reports the enabled services' unit health and state";

  config = mkIf cfg.enable { environment.systemPackages = [ lsp-status ]; };
}
