# Spec: specs/architecture.md: pure IPv4/IPv6 address and CIDR parsing, normalization, and host:port formatting.
lib:
let
  inherit (lib)
    all
    concatStringsSep
    elemAt
    foldl'
    genList
    hasInfix
    hasSuffix
    head
    length
    match
    replicate
    splitString
    stringToCharacters
    sublist
    toIntBase10
    toLower
    types
    ;

  octet = "(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])";
  ipv4Re = "^${octet}\\.${octet}\\.${octet}\\.${octet}$";
  prefixRe = "^(0|[1-9][0-9]{0,2})$";
  dnsLabel = "[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?";
  dnsRe = "^${dnsLabel}(\\.${dnsLabel})*$";

  hexDigit = {
    "0" = 0;
    "1" = 1;
    "2" = 2;
    "3" = 3;
    "4" = 4;
    "5" = 5;
    "6" = 6;
    "7" = 7;
    "8" = 8;
    "9" = 9;
    "a" = 10;
    "b" = 11;
    "c" = 12;
    "d" = 13;
    "e" = 14;
    "f" = 15;
    "A" = 10;
    "B" = 11;
    "C" = 12;
    "D" = 13;
    "E" = 14;
    "F" = 15;
  };

  hexChars = [
    "0"
    "1"
    "2"
    "3"
    "4"
    "5"
    "6"
    "7"
    "8"
    "9"
    "a"
    "b"
    "c"
    "d"
    "e"
    "f"
  ];

  parseHex = s: foldl' (acc: c: acc * 16 + hexDigit.${c}) 0 (stringToCharacters s);

  toHexLower =
    n:
    let
      go =
        v:
        if v < 16 then
          [ (elemAt hexChars v) ]
        else
          go (v / 16) ++ [ (elemAt hexChars (v - (v / 16) * 16)) ];
    in
    concatStringsSep "" (go n);

  parseIPv4 =
    s:
    if builtins.isString s && match ipv4Re s != null then map toIntBase10 (splitString "." s) else null;

  parseGroups =
    part:
    if part == "" then
      [ ]
    else
      let
        gs = splitString ":" part;
      in
      if all (g: match "^[0-9a-fA-F]{1,4}$" g != null) gs then map parseHex gs else null;

  parseIPv6 =
    s:
    if
      !builtins.isString s
      || s == ""
      || match "^[0-9a-fA-F:]+$" s == null
      || hasInfix ":::" s
      || (match "^:[^:].*" s != null)
      || (match ".*[^:]:$" s != null)
      || s == ":"
    then
      null
    else
      let
        halves = splitString "::" s;
        groups =
          if length halves == 1 then
            let
              gs = parseGroups (head halves);
            in
            if gs != null && length gs == 8 then gs else null
          else if length halves == 2 then
            let
              left = parseGroups (elemAt halves 0);
              right = parseGroups (elemAt halves 1);
            in
            if left != null && right != null then
              let
                missing = 8 - (length left + length right);
              in
              # RFC 4291 / 5952: `::` must compress at least one zero group.
              if missing >= 1 then left ++ replicate missing 0 ++ right else null
            else
              null
          else
            null;
      in
      # Accepting ::ffff:0:0/96 would collapse IPv4/IPv6 family checks in bitcoind's rpc.bind.
      if
        groups != null
        && elemAt groups 0 == 0
        && elemAt groups 1 == 0
        && elemAt groups 2 == 0
        && elemAt groups 3 == 0
        && elemAt groups 4 == 0
        && elemAt groups 5 == 65535
      then
        null
      else
        groups;

  isIPv4 = s: parseIPv4 s != null;
  isIPv6 = s: parseIPv6 s != null;
  isIP = s: isIPv4 s || isIPv6 s;

  # Unscoped link-local IPv6 (fe80::/10) fails bind with EINVAL on Linux.
  isLinkLocal =
    s:
    let
      v6 = parseIPv6 s;
    in
    v6 != null && (head v6 >= 65152 && head v6 <= 65215);

  isLoopback =
    s:
    let
      v4 = parseIPv4 s;
      v6 = parseIPv6 s;
    in
    if v4 != null then
      head v4 == 127
    else if v6 != null then
      v6 == [
        0
        0
        0
        0
        0
        0
        0
        1
      ]
    else
      false;

  isWildcard =
    s:
    let
      v4 = parseIPv4 s;
      v6 = parseIPv6 s;
    in
    if v4 != null then
      v4 == [
        0
        0
        0
        0
      ]
    else if v6 != null then
      v6 == replicate 8 0
    else
      false;

  # RFC 5952 section 4: lowercase hex, compress the leftmost longest run of >= 2 zero groups.
  normalizeIPv6 =
    s:
    let
      groups = parseIPv6 s;
      best =
        foldl'
          (
            st: i:
            if elemAt groups i == 0 then
              let
                curStart = if st.curLen == 0 then i else st.curStart;
                curLen = st.curLen + 1;
                better = curLen > st.bestLen;
              in
              {
                inherit curStart curLen;
                bestStart = if better then curStart else st.bestStart;
                bestLen = if better then curLen else st.bestLen;
              }
            else
              st
              // {
                curStart = 0;
                curLen = 0;
              }
          )
          {
            curStart = 0;
            curLen = 0;
            bestStart = 0;
            bestLen = 0;
          }
          (genList (i: i) 8);
      hexGroups = map toHexLower groups;
    in
    if groups == null then
      throw "address.normalizeIPv6: invalid IPv6 address `${toString s}`"
    else if best.bestLen < 2 then
      concatStringsSep ":" hexGroups
    else
      let
        left = concatStringsSep ":" (sublist 0 best.bestStart hexGroups);
        right = concatStringsSep ":" (
          sublist (best.bestStart + best.bestLen) (8 - best.bestStart - best.bestLen) hexGroups
        );
      in
      "${left}::${right}";

  # OpenSSL formats IPv6 SANs as 8 uncompressed hex groups without leading zeros (checked 2026-12-25).
  expandIPv6 =
    s:
    let
      groups = parseIPv6 s;
    in
    if groups == null then
      throw "address.expandIPv6: invalid IPv6 address `${toString s}`"
    else
      concatStringsSep ":" (map toHexLower groups);

  # RFC 1123/3696: reject all-numeric final label so mistyped IPv4 like 999.0.0.1 does not match DNS.
  isDnsHostname =
    s:
    builtins.isString s
    && builtins.stringLength s >= 1
    && builtins.stringLength s <= 253
    && match dnsRe s != null
    && match "(^|.*\\.)[0-9]+$" s == null;

  isCIDR =
    s:
    if !builtins.isString s then
      false
    else
      let
        parts = splitString "/" s;
      in
      if length parts == 1 then
        isIP s
      else if length parts == 2 then
        let
          addr = elemAt parts 0;
          prefix = elemAt parts 1;
        in
        if match prefixRe prefix == null then
          false
        else
          let
            p = toIntBase10 prefix;
          in
          (isIPv4 addr && p <= 32) || (isIPv6 addr && p <= 128)
      else
        false;

  formatHostPort =
    addr: port: if isIPv6 addr then "[${addr}]:${toString port}" else "${addr}:${toString port}";

  ipType = types.addCheck types.str (s: isIPv4 s || (isIPv6 s && !isLinkLocal s)) // {
    description = "IPv4 or non-link-local IPv6 address (excluding ::ffff:0:0/96 and fe80::/10)";
  };

  isPortNumber =
    portStr:
    let
      p = toIntBase10 portStr;
    in
    p >= 1 && p <= 65535;
  # Stricter than lightning SocketAddress::from_str (0.3.0-rc5 src/ln/msgs.rs:1285-1309, 1344-1369): rejects _, port 0, and numeric-TLD hostnames.
  isSocketAddress =
    s:
    if !builtins.isString s then
      false
    else
      let
        v6 = match "^\\[([0-9a-fA-F:]+)]:([1-9][0-9]{0,4})$" s;
        plain = match "^([^:]+):([1-9][0-9]{0,4})$" s;
      in
      if v6 != null then
        let
          host = builtins.elemAt v6 0;
          port = builtins.elemAt v6 1;
        in
        isIPv6 host && ipType.check host && isPortNumber port
      else if plain != null then
        let
          host = builtins.elemAt plain 0;
          port = builtins.elemAt plain 1;
        in
        isPortNumber port
        && (
          isIPv4 host
          || (
            if hasSuffix ".onion" (toLower host) then
              match "^[a-z2-7A-Z]{56}\\.onion$" host != null
            else
              isDnsHostname host
          )
        )
      else
        false;

  isPeerUri =
    s:
    let
      parts = if builtins.isString s then match "0[23][0-9a-f]{64}@(.+)" s else null;
    in
    parts != null && isSocketAddress (head parts);
in
{
  inherit
    expandIPv6
    formatHostPort
    isDnsHostname
    isIPv4
    isIPv6
    isLoopback
    isSocketAddress
    isWildcard
    normalizeIPv6
    parseIPv4
    ;

  dnsHostnameType = types.addCheck types.str isDnsHostname // {
    description = "DNS hostname (RFC 1123/3696, non-numeric final label)";
  };

  inherit ipType;

  peerUriType = types.addCheck types.str isPeerUri // {
    description = "Lightning peer (<compressed node id in lowercase hex>@<SocketAddress>)";
  };

  cidrType = types.addCheck types.str isCIDR // {
    description = "IPv4 or IPv6 address or CIDR prefix (excluding IPv4-mapped IPv6)";
  };

  # Where a process on this host reaches a listener on `bindAddress` and `port`.
  localTarget =
    c:
    let
      host =
        if isWildcard c.bindAddress then
          if isIPv6 c.bindAddress then "::1" else "127.0.0.1"
        else
          c.bindAddress;
    in
    formatHostPort host c.port;

  # Fulcrum takes unbracketed IPv6 host:port (Fulcrum 2.1.4 --help).
  formatUnbracketedHostPort = addr: port: "${addr}:${toString port}";
}
