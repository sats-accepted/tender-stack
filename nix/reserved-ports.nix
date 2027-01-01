# Spec: specs/architecture.md: automatic net.ipv4.ip_local_reserved_ports reservation for enabled services.
{
  key = "tender-stack#reserved-ports";
  _file = ./reserved-ports.nix;
  imports = [
    (
      {
        config,
        lib,
        ...
      }:
      let
        inherit (lib)
          attrValues
          concatMap
          concatStringsSep
          filter
          filterAttrs
          foldl'
          init
          last
          mkDefault
          mkIf
          mkOption
          optional
          optionals
          sort
          types
          unique
          ;

        stack = config.services.tender-stack;
        cfg = stack.reservedPorts;

        enabledAttrs = attrs: attrValues (filterAttrs (_: c: c.enable or false) attrs);

        bitcoindPorts = concatMap (c: [ c.rpc.port ] ++ optional c.p2p.listen c.p2p.port) (
          enabledAttrs (stack.bitcoind or { })
        );

        esploraPorts = concatMap (c: [ c.port ] ++ optional (c.monitoringPort != null) c.monitoringPort) (
          enabledAttrs (stack.esplora or { })
        );

        fulcrumPorts = map (c: c.port) (enabledAttrs (stack.fulcrum or { }));

        vssPorts = map (c: c.port) (enabledAttrs (stack.vss-server or { }));

        ldkPorts = concatMap (c: [
          c.port
          c.grpc.port
        ]) (enabledAttrs (stack.ldk-server or { }));

        rgsPorts = concatMap (c: optional c.http.enable c.port) (enabledAttrs (stack.rgs or { }));

        metricsCfg = stack.metrics or { enable = false; };
        metricsPorts = optionals (metricsCfg.enable or false) (
          [ metricsCfg.nodeExporter.port ]
          ++ optional (metricsCfg.vmagent.enable or false) metricsCfg.vmagent.listenPort
        );

        relayCfg = stack.relay or { enable = false; };
        relayPorts = optionals (relayCfg.enable or false) (
          [ relayCfg.tunnel.port ]
          ++ concatMap (t: map (f: f.listenPort) t.tcpForwards) (attrValues relayCfg.tunnels)
        );

        # Hardcoded listeners started by nix/regtest/module.nix (payer P2P/gRPC and gRPC forwarders).
        regtestPorts = optionals (stack.regtest.enable or false) [
          13537
          23536
          23537
          29735
        ];

        ports = sort (a: b: a < b) (
          unique (
            filter (p: p >= 1024) (
              bitcoindPorts
              ++ esploraPorts
              ++ fulcrumPorts
              ++ vssPorts
              ++ ldkPorts
              ++ rgsPorts
              ++ metricsPorts
              ++ relayPorts
              ++ regtestPorts
              ++ cfg.extraPorts
            )
          )
        );

        collapseRanges =
          ps:
          foldl' (
            acc: p:
            if acc == [ ] then
              [
                {
                  start = p;
                  end = p;
                }
              ]
            else
              let
                prev = last acc;
              in
              if p == prev.end + 1 then
                init acc
                ++ [
                  {
                    inherit (prev) start;
                    end = p;
                  }
                ]
              else
                acc
                ++ [
                  {
                    start = p;
                    end = p;
                  }
                ]
          ) [ ] ps;

        formatRange =
          r: if r.start == r.end then toString r.start else "${toString r.start}-${toString r.end}";

        formatRanges = ps: concatStringsSep "," (map formatRange (collapseRanges ps));
      in
      {
        options.services.tender-stack.reservedPorts = {
          enable = mkOption {
            type = types.bool;
            default = true;
            description = "Reserve unprivileged listening ports (>= 1024) of enabled `services.tender-stack` services in `boot.kernel.sysctl.\"net.ipv4.ip_local_reserved_ports\"` (with `mkDefault`, so an explicit host sysctl setting still wins). Linux enforces this reservation for ephemeral port allocation on both IPv4 and IPv6 TCP/UDP sockets.";
          };

          extraPorts = mkOption {
            type = types.listOf (types.ints.between 1024 65535);
            default = [ ];
            example = [
              8080
              9090
            ];
            description = "Additional unprivileged ports (1024 to 65535) to merge into `boot.kernel.sysctl.\"net.ipv4.ip_local_reserved_ports\"` alongside enabled service ports.";
          };
        };

        config = {
          assertions = [
            {
              assertion = cfg.enable || cfg.extraPorts == [ ];
              message = "services.tender-stack.reservedPorts.extraPorts is set while services.tender-stack.reservedPorts.enable is false: enable services.tender-stack.reservedPorts or clear extraPorts.";
            }
          ];

          boot.kernel.sysctl."net.ipv4.ip_local_reserved_ports" = mkIf (cfg.enable && ports != [ ]) (
            mkDefault (formatRanges ports)
          );
        };
      }
    )
  ];
}
