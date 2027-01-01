# Spec: specs/architecture.md: shared WireGuard types, atomic key generation, public-key helpers, and pre-flight route-overlap guard for relay and relay-client.
{ lib, pkgs }:
let
  inherit (lib)
    escapeShellArg
    getExe'
    hasInfix
    match
    types
    ;

  address = import ./address.nix lib;
  hardening = import ./hardening.nix;

  # 32-byte Curve25519 key in standard base64 (252 bits in 42 chars + 4 bits with 2 zero pad bits + '=').
  isWgPublicKey = s: builtins.isString s && match "^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$" s != null;

  # Linux IFNAMSIZ is 16 bytes including NUL; wg prefix prevents naming lo or physical NICs such as eth0.
  isWgInterface = s: builtins.isString s && match "^wg[A-Za-z0-9_-]{1,13}$" s != null;

  isIPv4Unicast =
    s:
    if !address.isIPv4 s then
      false
    else
      let
        firstOctet = lib.toIntBase10 (builtins.head (lib.splitString "." s));
      in
      firstOctet >= 1 && firstOctet <= 223 && firstOctet != 127;
in
{
  wgPublicKeyType = types.addCheck types.str isWgPublicKey // {
    description = "WireGuard base64 public key (44 characters)";
  };

  wgInterfaceType = types.addCheck types.str isWgInterface // {
    description = "WireGuard interface name starting with 'wg' (3 to 15 chars: A-Z, a-z, 0-9, _, -)";
  };

  ipv4UnicastType = types.addCheck types.str isIPv4Unicast // {
    description = "unicast IPv4 address (excluding 0.0.0.0/8, 127.0.0.0/8, 224.0.0.0/4, and 240.0.0.0/4)";
  };

  secretFileType =
    types.addCheck (types.pathWith {
      inStore = false;
      absolute = true;
    }) (p: !hasInfix "%" (toString p))
    // {
      description = "absolute path outside /nix/store without '%'";
    };

  mkKeygenService =
    {
      stateDirName,
      wgUnit,
      description,
    }:
    let
      keygenScript = pkgs.writeShellScript "${stateDirName}-key" ''
        set -euo pipefail
        file="$STATE_DIRECTORY/wireguard.key"
        if [ -e "$file" ] && [ ! -f "$file" ]; then
          echo "$file is not a regular file; remove or replace it before starting ${stateDirName}-key.service" >&2
          exit 1
        fi
        if [ ! -s "$file" ]; then
          ${getExe' pkgs.wireguard-tools "wg"} genkey > "$file.new"
          chmod 0600 "$file.new"
          ${getExe' pkgs.wireguard-tools "wg"} pubkey < "$file.new" > /dev/null
          sync "$file.new"
          mv -fT "$file.new" "$file"
          sync "$STATE_DIRECTORY"
        fi
      '';
    in
    {
      inherit description;
      before = [ "${wgUnit}.service" ];
      requiredBy = [ "${wgUnit}.service" ];
      restartIfChanged = false;
      path = [ pkgs.coreutils ];
      serviceConfig = hardening // {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = keygenScript;
        DynamicUser = true;
        StateDirectory = stateDirName;
        StateDirectoryMode = "0700";
        PrivateUsers = true;
        PrivateNetwork = true;
        IPAddressDeny = "any";
        RestrictAddressFamilies = "none";
        SystemCallFilter = hardening.SystemCallFilter ++ [ "~@resources" ];
      };
    };

  mkPubkeyWrapper =
    {
      name,
      keyFile,
      missingRemedy,
      malformedRemedy,
    }:
    pkgs.writeShellScriptBin name ''
      set -euo pipefail
      key_file=${escapeShellArg (toString keyFile)}
      missing_remedy=${escapeShellArg missingRemedy}
      malformed_remedy=${escapeShellArg malformedRemedy}
      if [ "$(${getExe' pkgs.coreutils "id"} -u)" -ne 0 ] && [ ! -r "$key_file" ]; then
        echo "${name}: cannot read private key ($key_file); run as root" >&2
        exit 1
      fi
      if [ ! -r "$key_file" ] || [ ! -s "$key_file" ]; then
        echo "${name}: private key missing or empty ($key_file); $missing_remedy" >&2
        exit 1
      fi
      if ! pub=$(${getExe' pkgs.wireguard-tools "wg"} pubkey < "$key_file" 2>/dev/null) || [ -z "$pub" ]; then
        echo "${name}: private key at $key_file is not a valid WireGuard key; $malformed_remedy" >&2
        exit 1
      fi
      printf '%s\n' "$pub"
    '';

  # Requires ip_bin, jq_bin, iface, and route_conflicts=0 in the calling script after deleting any owned $iface.
  routeOverlapGuardFn =
    let
      routeMatchFilter = pkgs.writeText "tender-stack-wg-route-match.jq" ''
        def is_default_dst:
          . == "default" or . == "0.0.0.0/1" or . == "128.0.0.0/1";
        def no_gw: (.gateway // .via.host // "") == "";
        def matches_dev:
          ((.dev // "") == $dev and no_gw)
          or any(.nexthops[]?; (.dev // "") == $dev and no_gw);
        def prefix_len:
          if (.dst | contains("/")) then (.dst | split("/")[1] | tonumber? // 0) else 32 end;
        (
          [ .[]
            | select((.dst | type) == "string" and .dst != "" and (.dst | is_default_dst | not))
            | select((.type // "unicast") == "unicast")
            | select(matches_dev)
            | { dst: .dst, plen: prefix_len }
          ]
          | sort_by(-.plen)
          | .[0].dst // ""
        ) as $conflict
        | if $conflict != "" then
            "conflict:" + $conflict
          elif $dev != "" and any(.[]; ((.dst // "") | is_default_dst) and matches_dev) then
            "default"
          else
            "unknown"
          end
      '';
    in
    ''
      check_route_overlap() {
        local unit_name=$1
        local addr_label=$2
        local addr=$3
        local extra_note=$4
        local option_hint=$5
        local route_rc route_out route_json route_len route_type gateway dev table local_dev show_rc show_out match_result conflict_desc inspect_cmd action_target

        route_rc=0
        route_out=$("$ip_bin" -4 -j route get "$addr" 2>&1) || route_rc=$?
        if [ "$route_rc" -ne 0 ]; then
          if [ "$route_rc" -eq 2 ] && [[ $route_out == *"RTNETLINK answers: Network is unreachable"* || $route_out == *"RTNETLINK answers: No route to host"* || $route_out == *"RTNETLINK answers: Invalid argument"* || $route_out == *"RTNETLINK answers: Permission denied"* ]]; then
            return 0
          fi
          echo "$unit_name: refusing to create $iface: ip route get $addr failed (exit $route_rc: $route_out); inspect ip -4 -j route get $addr and run systemctl restart $unit_name.service" >&2
          route_conflicts=$((route_conflicts + 1))
          return 0
        fi
        route_json="$route_out"

        route_len=$(printf '%s\n' "$route_json" | "$jq_bin" -r 'if type == "array" then length else "" end' 2>/dev/null || true)
        if [ -z "$route_len" ]; then
          echo "$unit_name: refusing to create $iface: failed to parse ip route get output for $addr; inspect ip -4 -j route get $addr and run systemctl restart $unit_name.service" >&2
          route_conflicts=$((route_conflicts + 1))
          return 0
        fi
        if [ "$route_len" -eq 0 ]; then
          return 0
        fi

        route_type=$(printf '%s\n' "$route_json" | "$jq_bin" -r '.[0] | if type == "object" then (.type // "unicast") else "" end' 2>/dev/null || true)
        if [ -z "$route_type" ]; then
          echo "$unit_name: refusing to create $iface: failed to parse ip route get output for $addr; inspect ip -4 -j route get $addr and run systemctl restart $unit_name.service" >&2
          route_conflicts=$((route_conflicts + 1))
          return 0
        fi
        gateway=$(printf '%s\n' "$route_json" | "$jq_bin" -r '.[0].gateway // .[0].via.host // ""' 2>/dev/null || true)
        dev=$(printf '%s\n' "$route_json" | "$jq_bin" -r '.[0].dev // ""' 2>/dev/null || true)
        table=$(printf '%s\n' "$route_json" | "$jq_bin" -r '.[0].table // "main"' 2>/dev/null || true)

        conflict_desc=""
        inspect_cmd="ip route get $addr"
        action_target="route"

        case "$route_type" in
          local)
            # Linux route get reports dev=lo for local addresses on any NIC (specs/upstream-evidence.md); resolve the owning link.
            local_dev=$("$ip_bin" -4 -j route show table local match "$addr" 2>/dev/null | "$jq_bin" -r '[.[] | select((.type // "") == "local" and (.dev // "") != "")][0].dev // ""' 2>/dev/null || true)
            if [ -n "$local_dev" ]; then
              dev="$local_dev"
            fi
            conflict_desc="is already assigned locally on ''${dev:-this host}"
            inspect_cmd="ip -4 addr show to $addr"
            action_target="address"
            ;;
          unicast)
            if [ "$gateway" = "$addr" ]; then
              conflict_desc="matches gateway $gateway on ''${dev:-another interface}"
            elif [ -n "$gateway" ]; then
              return 0
            else
              show_rc=0
              show_out=$("$ip_bin" -4 -j route show table "$table" match "$addr" 2>&1) || show_rc=$?
              if [ "$show_rc" -ne 0 ]; then
                echo "$unit_name: refusing to create $iface: failed to classify route for $addr in table $table on ''${dev:-another interface} (exit $show_rc: $show_out); inspect ip -4 -j route show table $table match $addr and run systemctl restart $unit_name.service" >&2
                route_conflicts=$((route_conflicts + 1))
                return 0
              fi
              match_result=$(printf '%s\n' "$show_out" | "$jq_bin" -r --arg dev "$dev" -f ${escapeShellArg routeMatchFilter} 2>/dev/null || true)
              case "$match_result" in
                default)
                  return 0
                  ;;
                conflict:*)
                  conflict_desc="overlaps existing on-link route ''${match_result#conflict:} on ''${dev:-another interface}"
                  ;;
                *)
                  conflict_desc="overlaps an existing on-link route on ''${dev:-another interface}"
                  ;;
              esac
            fi
            ;;
          *)
            conflict_desc="collides with $route_type route on ''${dev:-this host}"
            action_target="address or route"
            ;;
        esac

        printf '%s\n  Inspect: %s\n  Fix: set a non-overlapping IPv4 address in %s and rebuild the relay and every affected origin.\n  Note: removing a live LAN/VPC %s can cut off this host; only if that %s is stale, remove it from your network configuration before restarting %s.service.\n' \
          "$unit_name: refusing to create $iface: $addr_label $addr $conflict_desc$extra_note." \
          "$inspect_cmd" \
          "$option_hint" \
          "$action_target" \
          "$action_target" \
          "$unit_name" >&2
        route_conflicts=$((route_conflicts + 1))
      }
    '';
}
