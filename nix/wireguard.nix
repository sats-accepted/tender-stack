# Spec: specs/architecture.md: shared WireGuard types, IPv4 prefix-overlap helpers, atomic key generation, and public-key helpers for relay and relay-client.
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

  pow2 = n: lib.foldl' (acc: _: acc * 2) 1 (lib.genList (_: null) n);

  ipv4ToInt =
    s:
    let
      octets = address.parseIPv4 s;
    in
    if octets == null then null else lib.foldl' (acc: o: acc * 256 + o) 0 octets;

  ipv4InPrefix =
    target: netAddr: prefixLength:
    let
      t = ipv4ToInt target;
      n = ipv4ToInt netAddr;
    in
    if
      t == null || n == null || !builtins.isInt prefixLength || prefixLength < 0 || prefixLength > 32
    then
      false
    else
      let
        block = pow2 (32 - prefixLength);
      in
      (t / block) == (n / block);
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

  declaredIPv4PrefixOverlaps =
    {
      interfaces,
      excludeInterface,
      target,
    }:
    lib.concatLists (
      lib.mapAttrsToList (
        attrName: ifaceCfg:
        let
          ifaceName = ifaceCfg.name or attrName;
        in
        if attrName == excludeInterface || ifaceName == excludeInterface then
          [ ]
        else
          lib.concatMap (
            entry:
            lib.optional (ipv4InPrefix target entry.address entry.prefixLength) {
              interface = ifaceName;
              prefix = "${entry.address}/${toString entry.prefixLength}";
            }
          ) (ifaceCfg.ipv4.addresses or [ ])
      ) interfaces
    );
}
