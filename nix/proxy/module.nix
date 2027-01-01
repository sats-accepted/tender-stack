# Spec: specs/architecture.md: optional TLS reverse proxy (nginx + ACME) fronting VSS, Esplora, and RGS.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib)
    all
    any
    concatMap
    concatMapStringsSep
    concatStringsSep
    elem
    escapeShellArg
    escapeShellArgs
    filter
    genAttrs
    getExe
    getExe'
    hasInfix
    length
    listToAttrs
    mkBefore
    mkDefault
    mkEnableOption
    mkIf
    mkOption
    nameValuePair
    optional
    optionalAttrs
    optionals
    optionalString
    replaceStrings
    toLower
    types
    unique
    ;

  cfg = config.services.tender-stack.proxy;
  address = import ../address.nix lib;
  hardening = import ../hardening.nix;

  secretFileType =
    types.addCheck (types.pathWith {
      inStore = false;
      absolute = true;
    }) (p: !hasInfix "%" (toString p))
    // {
      description = "absolute path outside /nix/store without '%'";
    };

  rateLimitType = types.strMatching "[1-9][0-9]*r/[sm]";

  allNetworks = [
    "mainnet"
    "mutinynet"
    "testnet4"
    "signet"
    "regtest"
  ];

  rgsNetworks = [
    "mainnet"
    "mutinynet"
    "signet"
    "regtest"
  ];

  serviceDefaults = {
    vss = {
      rateLimit = "10r/s";
      burst = 80;
    };
    esplora = {
      rateLimit = "20r/s";
      burst = 40;
    };
    rgs = {
      rateLimit = "5r/s";
      burst = 10;
    };
  };

  mkVhostOptions =
    kind: net:
    {
      enable = mkEnableOption "TLS proxy vhost for ${kind}.${net}";

      domain = mkOption {
        type = address.dnsHostnameType;
        example = "${kind}.example.test";
        description = "DNS hostname served on port 443 (and port 80 when `httpRedirect` is enabled). Matched case-insensitively for uniqueness.";
      };

      rateLimit = mkOption {
        type = rateLimitType;
        default = serviceDefaults.${kind}.rateLimit;
        description = "Per-IPv4 /32 or IPv6 /64 nginx `limit_req_zone` rate (for example `10r/s` or `30r/m`).";
      };

      burst = mkOption {
        type = types.ints.positive;
        default = serviceDefaults.${kind}.burst;
        description = "nginx `limit_req` burst size applied with `nodelay`.";
      };

      allowNonLoopbackBackend = mkOption {
        type = types.bool;
        default = false;
        description = "Allow proxying to a backend whose `bindAddress` is not loopback.";
      };

      sslCertificate = mkOption {
        type = types.nullOr secretFileType;
        default = null;
        example = "/etc/ssl/certs/${kind}.crt";
        description = "Absolute path outside `/nix/store` (without `%`) to a TLS certificate chain readable by the `nginx` user (only `sslCertificateKey` uses `LoadCredential=`). Required when `acme.enable = false`; forbidden when `acme.enable = true`.";
      };

      sslCertificateKey = mkOption {
        type = types.nullOr secretFileType;
        default = null;
        example = "/run/secrets/${kind}.key";
        description = "Absolute path outside `/nix/store` (without `%`) to the TLS private key, loaded into `nginx.service` via `LoadCredential=`. Required when `acme.enable = false`; forbidden when `acme.enable = true`.";
      };
    }
    // optionalAttrs (kind == "vss") {
      connLimit = mkOption {
        type = types.ints.positive;
        default = 20;
        description = "Maximum concurrent connections per IPv4 /32 or IPv6 /64 (`limit_conn`).";
      };
    }
    // optionalAttrs (kind == "esplora") {
      accessLog = mkOption {
        type = types.bool;
        default = false;
        description = "Write nginx access and error logs for this Esplora vhost. False by default to avoid recording queried addresses or txids.";
      };
    };

  normalizeAddr = a: if address.isIPv6 a then address.normalizeIPv6 a else a;
  listenAddr = a: if address.isIPv6 a then "[${address.normalizeIPv6 a}]" else a;
  trustedProxyCidr = a: if address.isIPv6 a then "${address.normalizeIPv6 a}/128" else "${a}/32";

  v4Addrs = filter address.isIPv4 cfg.bindAddresses;
  v6Addrs = filter address.isIPv6 cfg.bindAddresses;
  hasV4Wildcard = any address.isWildcard v4Addrs;
  hasV6Wildcard = any address.isWildcard v6Addrs;

  normalizedBindAddrs = unique (map normalizeAddr cfg.bindAddresses);
  normalizedProxyProtocolAddrs = unique (map normalizeAddr cfg.proxyProtocol.bindAddresses);
  proxyProtocolListenAddrs = map listenAddr normalizedProxyProtocolAddrs;

  missingProxyProtocolAddrs = filter (a: !(elem a normalizedBindAddrs)) normalizedProxyProtocolAddrs;
  wildcardProxyProtocolAddrs = filter address.isWildcard normalizedProxyProtocolAddrs;
  explicitProxyProtocolHasV4 = any (
    a: address.isIPv4 a && !address.isWildcard a
  ) normalizedProxyProtocolAddrs;
  explicitProxyProtocolHasV6 = any (
    a: address.isIPv6 a && !address.isWildcard a
  ) normalizedProxyProtocolAddrs;
  wildcardTrustedProxies = filter address.isWildcard cfg.proxyProtocol.trustedProxies;
  allBindsUseProxyProtocol = all (a: elem a normalizedProxyProtocolAddrs) normalizedBindAddrs;

  listenAddrs =
    (if hasV4Wildcard then [ "0.0.0.0" ] else unique v4Addrs)
    ++ (
      if hasV6Wildcard then [ "[::]" ] else map (a: "[${a}]") (unique (map address.normalizeIPv6 v6Addrs))
    );

  httpsListen = map (addr: {
    inherit addr;
    port = 443;
    ssl = true;
    proxyProtocol = cfg.proxyProtocol.enable && elem addr proxyProtocolListenAddrs;
  }) listenAddrs;

  httpBindAddrs =
    if cfg.proxyProtocol.enable then
      filter (a: !(elem (normalizeAddr a) normalizedProxyProtocolAddrs)) cfg.bindAddresses
    else
      cfg.bindAddresses;

  hasNonLoopbackHttpBind = any (a: !address.isLoopback a) httpBindAddrs;

  httpListenAddrs =
    if cfg.proxyProtocol.enable then
      filter (addr: !(elem addr proxyProtocolListenAddrs)) listenAddrs
    else
      listenAddrs;

  httpListen = map (addr: {
    inherit addr;
    port = 80;
    ssl = false;
  }) httpListenAddrs;

  awaitedBinds =
    optionals (!hasV4Wildcard) (unique (filter (a: !address.isLoopback a) v4Addrs))
    ++ optionals (!hasV6Wildcard) (
      unique (map address.normalizeIPv6 (filter (a: !address.isLoopback a) v6Addrs))
    );

  awaitBinds =
    addresses:
    pkgs.writeShellScript "proxy-await-binds" ''
      export HOME=/var/empty
      deadline=$((SECONDS + 60))
      addresses=(${escapeShellArgs addresses})
      for address in "''${addresses[@]}"; do
        # Skip tentative and dadfailed IPv6 addresses so nginx does not race DAD with EADDRNOTAVAIL.
        until [ -n "$(${getExe' pkgs.iproute2 "ip"} -o addr show to "$address" -tentative -dadfailed)" ]; do
          if ((SECONDS >= deadline)); then
            if [ -n "$(${getExe' pkgs.iproute2 "ip"} -o addr show to "$address")" ]; then
              echo "$address is still tentative or dadfailed after 60 s; not starting without it" >&2
            else
              echo "no interface has $address after 60 s; not starting without it" >&2
            fi
            exit 1
          fi
          sleep 1
        done
      done
    '';

  collectVhosts =
    kind: nets:
    concatMap (
      net:
      let
        v = cfg.${kind}.${net};
      in
      optional v.enable {
        inherit kind net v;
        id = "${kind}_${replaceStrings [ "-" ] [ "_" ] net}";
        domain = toLower v.domain;
        path = "services.tender-stack.proxy.${kind}.${net}";
      }
    ) nets;

  enabledVhosts =
    collectVhosts "vss" allNetworks
    ++ collectVhosts "esplora" allNetworks
    ++ collectVhosts "rgs" rgsNetworks;

  backendFor =
    entry:
    if entry.kind == "vss" then
      config.services.tender-stack.vss-server.${entry.net}
    else if entry.kind == "esplora" then
      config.services.tender-stack.esplora.${entry.net}
    else
      config.services.tender-stack.rgs.${entry.net};

  rgsDirectGroups = concatMap (
    entry: optional (entry.kind == "rgs" && !(backendFor entry).http.enable) "rgs-${entry.net}"
  ) enabledVhosts;

  keyCredentials = concatMap (
    entry:
    optional (
      !cfg.acme.enable && entry.v.sslCertificateKey != null
    ) "tls-key-${entry.id}:${toString entry.v.sslCertificateKey}"
  ) enabledVhosts;

  hasNonLoopbackBind = any (a: !address.isLoopback a) cfg.bindAddresses;
  isHttp01 = cfg.acme.enable && cfg.acme.dnsProvider == null;
  isDns01 = cfg.acme.enable && cfg.acme.dnsProvider != null;

  privacyConfig = "access_log off;\nerror_log /dev/null crit;\n";

  proxyProtocolConfig = optionalString cfg.proxyProtocol.enable (
    concatMapStringsSep "\n" (a: "set_real_ip_from ${trustedProxyCidr a};") (
      unique (map normalizeAddr cfg.proxyProtocol.trustedProxies)
    )
    + "\nreal_ip_header proxy_protocol;\n"
  );

  certGroups = unique (map (entry: config.security.acme.certs.${entry.domain}.group) enabledVhosts);

  certCheckScript =
    let
      minValidDays = cfg.acme.certCheckMinValidDays;
      minValidSeconds = minValidDays * 86400;
      graceSeconds = cfg.acme.certCheckGraceSeconds;
      challengeHint =
        if isDns01 then
          "check DNS CAA records and services.tender-stack.proxy.acme.environmentFile"
        else
          "check port 80 reachability for /.well-known/acme-challenge/ and DNS CAA records";
      renewHint = if isDns01 then "DNS-01 credentials or CAA" else "port 80 HTTP-01 reachability or CAA";
      certChecks = concatMapStringsSep "\n" (
        entry:
        "check_cert ${escapeShellArg entry.domain} ${escapeShellArg "${config.security.acme.certs.${entry.domain}.directory}/cert.pem"}"
      ) enabledVhosts;
    in
    pkgs.writeShellScript "tender-stack-proxy-cert-check" ''
      set -euo pipefail

      openssl_bin=${escapeShellArg (getExe pkgs.openssl)}
      min_valid_days=${toString minValidDays}
      min_valid_seconds=${toString minValidSeconds}
      grace_seconds=${toString graceSeconds}
      challenge_hint=${escapeShellArg challengeHint}
      renew_hint=${escapeShellArg renewHint}
      now=$(${getExe' pkgs.coreutils "date"} +%s)
      failed=0

      check_cert() {
        local domain=$1 cert=$2 issuer mtime age enddate

        if [ ! -r "$cert" ] || [ ! -s "$cert" ]; then
          echo "tender-stack-proxy-cert-check: $domain: certificate missing or unreadable ($cert); inspect journalctl -u acme-$domain.service and acme-order-renew-$domain.service, $challenge_hint, then run systemctl start acme-order-renew-$domain.service (or systemctl restart acme-$domain.service before first issuance)" >&2
          failed=1
          return
        fi

        if ! issuer=$("$openssl_bin" x509 -in "$cert" -noout -issuer); then
          echo "tender-stack-proxy-cert-check: $domain: failed to parse certificate ($cert); inspect journalctl -u acme-order-renew-$domain.service and run systemctl start acme-order-renew-$domain.service (or systemctl restart acme-$domain.service for a bootstrap placeholder)" >&2
          failed=1
          return
        fi

        if [[ ''${issuer,,} == *minica* ]]; then
          if ! mtime=$(${getExe' pkgs.coreutils "stat"} -L -c %Y "$cert"); then
            echo "tender-stack-proxy-cert-check: $domain: failed to stat placeholder certificate ($cert); inspect permissions on $(${getExe' pkgs.coreutils "dirname"} "$cert") and journalctl -u acme-$domain.service" >&2
            failed=1
            return
          fi
          age=$((now - mtime))
          if [ "$grace_seconds" -gt 0 ] && [ "$age" -ge 0 ] && [ "$age" -lt "$grace_seconds" ]; then
            echo "tender-stack-proxy-cert-check: $domain: minica placeholder within grace (''${age}s < ''${grace_seconds}s)"
            return
          fi
          echo "tender-stack-proxy-cert-check: $domain: certificate is still a minica placeholder (self-signed bootstrap cert) after ''${age}s (grace ''${grace_seconds}s); inspect journalctl -u acme-order-renew-$domain.service, $challenge_hint, and run systemctl start acme-order-renew-$domain.service once fixed" >&2
          failed=1
          return
        fi

        if ! "$openssl_bin" x509 -in "$cert" -noout -checkend "$min_valid_seconds" >/dev/null; then
          enddate=$("$openssl_bin" x509 -in "$cert" -noout -enddate || echo "unknown")
          echo "tender-stack-proxy-cert-check: $domain: certificate expires within ''${min_valid_days}d ($enddate); inspect journalctl -u acme-order-renew-$domain.service and run systemctl start acme-order-renew-$domain.service after fixing $renew_hint" >&2
          failed=1
          return
        fi
      }

      ${certChecks}

      exit "$failed"
    '';

  mkServiceLocations =
    entry:
    let
      backend = backendFor entry;
      reqZone = "tender_stack_req_${entry.id}";
      connZone = "tender_stack_conn_${entry.id}";
      limitReq = "limit_req zone=${reqZone} burst=${toString entry.v.burst} nodelay;\n";
    in
    if entry.kind == "vss" then
      {
        "~ ^/vss/(getObject|putObjects|deleteObject|listKeyVersions|getLease|acquireLease|renewLease|releaseLease)$" =
          {
            proxyPass = "http://${address.localTarget backend}";
            recommendedProxySettings = false;
            extraConfig = ''
              proxy_http_version 1.1;
              proxy_request_buffering off;
              proxy_set_header Host $host;
              ${limitReq}limit_conn ${connZone} ${toString entry.v.connLimit};
            '';
          };
        "/" = {
          return = "404";
        };
      }
    else if entry.kind == "esplora" then
      {
        "/" = {
          proxyPass = "http://${address.localTarget backend}";
          recommendedProxySettings = false;
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header Host $host;
            ${limitReq}
          '';
        };
      }
    else if !backend.http.enable then
      {
        "~ \"^/snapshot/v2/(?<variant>pruned/|)(?<ts>[0-9]{1,10})$\"" = {
          tryFiles = "/v2/$variant$ts.bin /v2/\${variant}0.bin =404";
          extraConfig = ''
            default_type application/octet-stream;
            ${limitReq}
          '';
        };
        "/" = {
          return = "404";
        };
      }
    else
      {
        "~ \"^/snapshot/v2/(?<variant>pruned/|)(?<ts>[0-9]{1,10})$\"" = {
          proxyPass = "http://${address.localTarget backend}";
          recommendedProxySettings = false;
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header Host $host;
            ${limitReq}
          '';
        };
        "/" = {
          return = "404";
        };
      };

  mkHttpsVhost =
    entry:
    let
      backend = backendFor entry;
      isRgsDirect = entry.kind == "rgs" && !backend.http.enable;
      bodyLimit =
        if entry.kind == "vss" && backend.maxRequestBodySize != null then
          "client_max_body_size ${toString backend.maxRequestBodySize};\n"
        else
          "";
      limitStatus =
        "limit_req_status 429;\n" + optionalString (entry.kind == "vss") "limit_conn_status 429;\n";
      esploraPrivacy = optionalString (entry.kind == "esplora" && !entry.v.accessLog) privacyConfig;
    in
    nameValuePair entry.domain (
      {
        serverName = entry.domain;
        onlySSL = true;
        listen = httpsListen;
        locations = mkServiceLocations entry;
        extraConfig = proxyProtocolConfig + limitStatus + bodyLimit + esploraPrivacy;
      }
      // optionalAttrs isRgsDirect {
        root = "/var/lib/rgs-${entry.net}/symlinks";
      }
      // optionalAttrs isHttp01 {
        enableACME = true;
      }
      // optionalAttrs isDns01 {
        # Bypass nginx's enableACME HTTP-listener assertion (nginx/default.nix:1518-1556), which rejects proxyProtocol-only vhosts even on DNS-01.
        useACMEHost = entry.domain;
      }
      //
        optionalAttrs
          (!cfg.acme.enable && entry.v.sslCertificate != null && entry.v.sslCertificateKey != null)
          {
            sslCertificate = toString entry.v.sslCertificate;
            sslCertificateKey = "/run/credentials/nginx.service/tls-key-${entry.id}";
          }
    );

  mkHttpVhost =
    entry:
    nameValuePair "${entry.domain}-http" {
      serverName = entry.domain;
      listen = httpListen;
      extraConfig = optionalString (entry.kind == "esplora" && !entry.v.accessLog) privacyConfig;
      locations = {
        "/" = {
          return = "301 https://$host$request_uri";
        };
      }
      // optionalAttrs isHttp01 {
        "^~ /.well-known/acme-challenge/" = {
          root = config.security.acme.certs.${entry.domain}.webroot;
          extraConfig = ''
            auth_basic off;
            auth_request off;
          '';
        };
      };
    };

  domainsSeen = map (e: e.domain) enabledVhosts;
  duplicateDomains = filter (d: length (filter (x: x == d) domainsSeen) > 1) (unique domainsSeen);
in
{
  options.services.tender-stack.proxy = {
    enable = mkEnableOption "TLS reverse proxy (nginx + ACME) fronting VSS, Esplora, and RGS";

    bindAddresses = mkOption {
      type = types.nonEmptyListOf address.ipType;
      default = [ "127.0.0.1" ];
      example = [
        "0.0.0.0"
        "::"
      ];
      description = "IPv4 or non-link-local IPv6 addresses (excluding `::ffff:0:0/96` and `fe80::/10`) nginx listens on for port 443 (and port 80 on direct non-`proxyProtocol` addresses when `httpRedirect` is enabled). Explicit non-loopback non-wildcard addresses are awaited up to 60 s (with IPv6 DAD exclusion) before `nginx -t`.";
    };

    defaultServer = mkOption {
      type = types.bool;
      default = true;
      description = "Emit non-logging catch-all `default_server` blocks rejecting unknown SNI (`ssl_reject_handshake on`) and unknown `Host` headers (`return 444`). Disabling weakens Esplora privacy unless the host provides its own non-logging `default_server` on ports 443 and 80.";
    };

    httpRedirect = mkOption {
      type = types.bool;
      default = cfg.acme.enable && cfg.acme.dnsProvider == null;
      defaultText = lib.literalExpression "config.services.tender-stack.proxy.acme.enable && config.services.tender-stack.proxy.acme.dnsProvider == null";
      description = "Serve port-80 redirect vhosts (and HTTP-01 ACME challenge locations when active) on direct non-`proxyProtocol` `bindAddresses`, and open TCP 80 on `firewall.interfaces` when any direct `bindAddress` is non-loopback.";
    };

    firewall = {
      managed = mkOption {
        type = types.bool;
        default = true;
        description = "Require `networking.firewall.enable` when binding beyond loopback and manage `firewall.interfaces`.";
      };

      interfaces = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "eth0" ];
        description = "Interfaces whose firewall admits TCP 443 (and TCP 80 when `httpRedirect` is enabled with a direct non-loopback `bindAddress`).";
      };
    };

    proxyProtocol = {
      enable = mkEnableOption "PROXY protocol (v1/v2) on selected HTTPS listeners behind an L4 relay";

      bindAddresses = mkOption {
        type = types.listOf address.ipType;
        default = cfg.bindAddresses;
        defaultText = lib.literalExpression "config.services.tender-stack.proxy.bindAddresses";
        example = [ "198.51.100.2" ];
        description = "Subset of `bindAddresses` expecting PROXY protocol headers on port 443. Other `bindAddresses` (for example loopback or LAN) stay direct TLS.";
      };

      trustedProxies = mkOption {
        type = types.listOf address.ipType;
        default = [ ];
        example = [ "198.51.100.1" ];
        description = "Exact IPv4 or non-link-local IPv6 addresses trusted to supply real client IPs via PROXY protocol (rendered as `/32` or `/128` in `set_real_ip_from`).";
      };
    };

    acme = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Manage TLS certificates with `security.acme`. When false, every enabled vhost must set `sslCertificate` and `sslCertificateKey`.";
      };

      email = mkOption {
        type = types.nullOr types.nonEmptyStr;
        default = null;
        example = "ops@example.test";
        description = "Account email passed to `security.acme.certs.<domain>.email`. Required when `acme.enable = true`.";
      };

      acceptTerms = mkOption {
        type = types.bool;
        default = false;
        description = "Accept the ACME CA's terms of service (`security.acme.acceptTerms`). Must be true when `acme.enable = true`.";
      };

      dnsProvider = mkOption {
        type = types.nullOr types.nonEmptyStr;
        default = null;
        example = "cloudflare";
        description = "lego DNS-01 provider name. When null, HTTP-01 challenges are served on port 80.";
      };

      environmentFile = mkOption {
        type = types.nullOr secretFileType;
        default = null;
        example = "/run/secrets/acme-env";
        description = "Absolute path outside `/nix/store` (without `%`) to a DNS-01 credentials file passed to `security.acme.certs.<domain>.environmentFile`.";
      };

      certCheckMinValidDays = mkOption {
        type = types.ints.positive;
        default = 14;
        description = "Minimum remaining certificate validity (days) required by `tender-stack-proxy-cert-check.service` when `acme.enable = true`.";
      };

      certCheckGraceSeconds = mkOption {
        type = types.ints.unsigned;
        default = 900;
        description = "Initial grace window (seconds) after placeholder certificate creation before `tender-stack-proxy-cert-check.service` fails on a `minica` placeholder certificate.";
      };
    };

    vss = genAttrs allNetworks (mkVhostOptions "vss");
    esplora = genAttrs allNetworks (mkVhostOptions "esplora");
    rgs = genAttrs rgsNetworks (mkVhostOptions "rgs");
  };

  config = mkIf cfg.enable {
    services.nginx = {
      enable = true;
      recommendedTlsSettings = mkDefault true;

      appendHttpConfig = ''
        map $binary_remote_addr $tender_stack_rl_key {
          "~^(?s)(.{8}).{8}$" $1;
          default $binary_remote_addr;
        }
      ''
      + concatMapStringsSep "\n" (
        entry:
        "limit_req_zone $tender_stack_rl_key zone=tender_stack_req_${entry.id}:10m rate=${entry.v.rateLimit};"
      ) enabledVhosts
      + "\n"
      + concatMapStringsSep "\n" (
        entry: "limit_conn_zone $tender_stack_rl_key zone=tender_stack_conn_${entry.id}:10m;"
      ) (filter (e: e.kind == "vss") enabledVhosts);

      virtualHosts = listToAttrs (
        optionals cfg.defaultServer (
          [
            (nameValuePair "_tender-stack-default-https" {
              serverName = "_";
              default = true;
              rejectSSL = true;
              listen = httpsListen;
              locations."/".return = "444";
              extraConfig = proxyProtocolConfig + privacyConfig;
            })
          ]
          ++ optional cfg.httpRedirect (
            nameValuePair "_tender-stack-default-http" {
              serverName = "_";
              default = true;
              listen = httpListen;
              locations."/".return = "444";
              extraConfig = privacyConfig;
            }
          )
        )
        ++ map mkHttpsVhost enabledVhosts
        ++ optionals cfg.httpRedirect (map mkHttpVhost enabledVhosts)
      );
    };

    security.acme = mkIf cfg.acme.enable {
      acceptTerms = mkIf cfg.acme.acceptTerms true;
      certs = listToAttrs (
        map (
          entry:
          nameValuePair entry.domain (
            {
              inherit (cfg.acme) email;
            }
            // optionalAttrs isDns01 {
              inherit (cfg.acme) dnsProvider;
              # Override any host-wide security.acme.defaults.webroot (security/acme/default.nix:753-755).
              webroot = null;
              # useACMEHost wires reloadServices only, not group or serverAliases (nginx/default.nix:1800,1807,1811-1816).
              group = mkDefault config.services.nginx.group;
              extraDomainNames = config.services.nginx.virtualHosts.${entry.domain}.serverAliases;
            }
            // optionalAttrs (isDns01 && cfg.acme.environmentFile != null) {
              inherit (cfg.acme) environmentFile;
            }
          )
        ) enabledVhosts
      );
    };

    systemd.services = {
      nginx = {
        serviceConfig =
          optionalAttrs (awaitedBinds != [ ]) {
            ExecStartPre = mkBefore [ "+${awaitBinds awaitedBinds}" ];
            TimeoutStartSec = mkDefault "120s";
          }
          // optionalAttrs (keyCredentials != [ ]) {
            LoadCredential = keyCredentials;
            RefreshOnReload = "extensions credentials";
          }
          // optionalAttrs (rgsDirectGroups != [ ]) {
            SupplementaryGroups = unique rgsDirectGroups;
          };
      };

      tender-stack-proxy-cert-check = mkIf cfg.acme.enable {
        description = "Check that tender-stack proxy ACME certificates are real and not near expiry";
        # Never starts nginx when stopped; fails immediately instead.
        requisite = [ "nginx.service" ];
        after = [ "nginx.service" ];
        serviceConfig = hardening // {
          Type = "oneshot";
          ExecStart = certCheckScript;
          DynamicUser = true;
          SupplementaryGroups = certGroups;
          PrivateUsers = true;
          PrivateNetwork = true;
          IPAddressDeny = "any";
          RestrictAddressFamilies = "none";
          SystemCallFilter = hardening.SystemCallFilter ++ [ "~@resources" ];
        };
      };
    };

    systemd.timers.tender-stack-proxy-cert-check = mkIf cfg.acme.enable {
      description = "Hourly ACME certificate check for tender-stack proxy";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "hourly";
        Unit = "tender-stack-proxy-cert-check.service";
      };
    };

    networking.firewall.interfaces = genAttrs cfg.firewall.interfaces (_: {
      allowedTCPPorts = [ 443 ] ++ optional (cfg.httpRedirect && hasNonLoopbackHttpBind) 80;
    });

    assertions = [
      {
        assertion = enabledVhosts != [ ];
        message = "services.tender-stack.proxy.enable is true, but no vhosts are enabled under services.tender-stack.proxy.{vss,esplora,rgs}.";
      }
      {
        assertion = duplicateDomains == [ ];
        message = "services.tender-stack.proxy domains must be unique (case-insensitive): duplicate ${concatStringsSep ", " duplicateDomains}.";
      }
      {
        assertion = cfg.firewall.interfaces == [ ] || hasNonLoopbackBind;
        message = "services.tender-stack.proxy.firewall.interfaces names interfaces, but bindAddresses contains only loopback addresses: add a non-loopback address to services.tender-stack.proxy.bindAddresses or clear services.tender-stack.proxy.firewall.interfaces.";
      }
      {
        assertion = !cfg.firewall.managed || !hasNonLoopbackBind || config.networking.firewall.enable;
        message = "services.tender-stack.proxy.bindAddresses binds beyond loopback with firewall.managed enabled, but networking.firewall.enable is false: enable networking.firewall, set services.tender-stack.proxy.firewall.managed = false if an external firewall filters it, or bind to loopback.";
      }
      {
        assertion = cfg.firewall.managed || cfg.firewall.interfaces == [ ];
        message = "services.tender-stack.proxy.firewall.interfaces names interfaces while firewall.managed is false: clear interfaces or enable firewall.managed.";
      }
      {
        assertion = !cfg.acme.enable || (cfg.acme.email != null && cfg.acme.acceptTerms);
        message = "services.tender-stack.proxy.acme.enable requires both services.tender-stack.proxy.acme.email and services.tender-stack.proxy.acme.acceptTerms = true.";
      }
      {
        assertion = !isHttp01 || hasNonLoopbackBind;
        message = "services.tender-stack.proxy HTTP-01 ACME requires at least one non-loopback address in services.tender-stack.proxy.bindAddresses.";
      }
      {
        assertion = !isHttp01 || cfg.httpRedirect;
        message = "services.tender-stack.proxy HTTP-01 ACME requires services.tender-stack.proxy.httpRedirect = true to serve /.well-known/acme-challenge/ on port 80.";
      }
      {
        assertion = !cfg.acme.enable || cfg.acme.environmentFile == null || cfg.acme.dnsProvider != null;
        message = "services.tender-stack.proxy.acme.environmentFile requires services.tender-stack.proxy.acme.dnsProvider to be set.";
      }
      {
        assertion = !cfg.proxyProtocol.enable || cfg.proxyProtocol.trustedProxies != [ ];
        message = "services.tender-stack.proxy.proxyProtocol.enable requires at least one exact address in services.tender-stack.proxy.proxyProtocol.trustedProxies.";
      }
      {
        assertion = !cfg.proxyProtocol.enable || cfg.proxyProtocol.bindAddresses != [ ];
        message = "services.tender-stack.proxy.proxyProtocol.enable requires at least one address in services.tender-stack.proxy.proxyProtocol.bindAddresses.";
      }
      {
        assertion = cfg.proxyProtocol.enable || cfg.proxyProtocol.trustedProxies == [ ];
        message = "services.tender-stack.proxy.proxyProtocol.trustedProxies is set while services.tender-stack.proxy.proxyProtocol.enable is false: enable proxyProtocol or clear trustedProxies.";
      }
      {
        assertion = !cfg.proxyProtocol.enable || missingProxyProtocolAddrs == [ ];
        message = "services.tender-stack.proxy.proxyProtocol.bindAddresses contains address(es) not in services.tender-stack.proxy.bindAddresses: ${concatStringsSep ", " missingProxyProtocolAddrs}.";
      }
      {
        assertion = !cfg.proxyProtocol.enable || wildcardProxyProtocolAddrs == [ ];
        message = "services.tender-stack.proxy.proxyProtocol.bindAddresses cannot contain wildcard address(es) (${concatStringsSep ", " wildcardProxyProtocolAddrs}): name explicit tunnel or interface address(es).";
      }
      {
        assertion = !cfg.proxyProtocol.enable || !(hasV4Wildcard && explicitProxyProtocolHasV4);
        message = "services.tender-stack.proxy.bindAddresses cannot contain IPv4 wildcard 0.0.0.0 while services.tender-stack.proxy.proxyProtocol.bindAddresses names IPv4 address(es) (wildcard collapse would drop proxy_protocol): list explicit LAN and tunnel IPv4 addresses in bindAddresses instead of 0.0.0.0.";
      }
      {
        assertion = !cfg.proxyProtocol.enable || !(hasV6Wildcard && explicitProxyProtocolHasV6);
        message = "services.tender-stack.proxy.bindAddresses cannot contain IPv6 wildcard :: while services.tender-stack.proxy.proxyProtocol.bindAddresses names IPv6 address(es) (wildcard collapse would drop proxy_protocol): list explicit LAN and tunnel IPv6 addresses in bindAddresses instead of ::.";
      }
      {
        assertion = !cfg.proxyProtocol.enable || wildcardTrustedProxies == [ ];
        message = "services.tender-stack.proxy.proxyProtocol.trustedProxies cannot contain wildcard address(es) (${concatStringsSep ", " wildcardTrustedProxies}): name exact proxy address(es).";
      }
      {
        assertion = !cfg.proxyProtocol.enable || !isHttp01;
        message = "services.tender-stack.proxy.proxyProtocol.enable is incompatible with HTTP-01 ACME: configure services.tender-stack.proxy.acme.dnsProvider for DNS-01 or disable ACME.";
      }
      {
        assertion = !cfg.proxyProtocol.enable || !cfg.httpRedirect || !allBindsUseProxyProtocol;
        message = "services.tender-stack.proxy.httpRedirect cannot be enabled when every address in services.tender-stack.proxy.bindAddresses uses proxyProtocol: disable httpRedirect or add a direct bindAddress.";
      }
    ]
    ++ concatMap (
      entry:
      let
        backend = backendFor entry;
        backendEnableOption =
          if entry.kind == "vss" then
            "services.tender-stack.vss-server.${entry.net}.enable"
          else
            "services.tender-stack.${entry.kind}.${entry.net}.enable";
        isRgsDirect = entry.kind == "rgs" && !backend.http.enable;
        hasCert = entry.v.sslCertificate != null;
        hasKey = entry.v.sslCertificateKey != null;
      in
      [
        {
          assertion = backend.enable;
          message = "${entry.path} requires its backend service to be enabled: set ${backendEnableOption} = true.";
        }
        {
          assertion =
            isRgsDirect || address.isLoopback backend.bindAddress || entry.v.allowNonLoopbackBackend;
          message = "${entry.path} targets non-loopback backend ${backend.bindAddress}: bind it to loopback or set ${entry.path}.allowNonLoopbackBackend = true.";
        }
        {
          assertion = entry.kind != "vss" || backend.maxRequestBodySize != null;
          message = "${entry.path} requires services.tender-stack.vss-server.${entry.net}.maxRequestBodySize to be set so nginx mirrors a finite client_max_body_size.";
        }
        {
          assertion = hasCert == hasKey;
          message = "${entry.path}.sslCertificate and ${entry.path}.sslCertificateKey must both be set or both be null.";
        }
        {
          assertion = !cfg.acme.enable || (!hasCert && !hasKey);
          message = "${entry.path} sets sslCertificate/sslCertificateKey while services.tender-stack.proxy.acme.enable is true: use ACME or custom certificates, not both.";
        }
        {
          assertion = cfg.acme.enable || (hasCert && hasKey);
          message = "${entry.path} requires both sslCertificate and sslCertificateKey when services.tender-stack.proxy.acme.enable is false.";
        }
      ]
    ) enabledVhosts;
  };
}
